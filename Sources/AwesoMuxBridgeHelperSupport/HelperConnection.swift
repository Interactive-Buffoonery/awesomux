import AwesoMuxBridgeProtocol
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif
import Foundation

public final class HelperConnection {
    public enum ConnectionError: Error, Equatable {
        case invalidSocketPath
        case connectFailed
        case writeFailed
        case closed
        case timedOut
        case protocolViolation
        case busy
    }

    private let socketDescriptor: Int32
    private let token: String
    private let session: String
    private var tail = BridgeFrameReader.PendingTail.empty
    /// Fully extracted frames awaiting `readFrame`. A single ≤8 KiB `read()`
    /// can land many newline-delimited frames — smallest valid envelopes are
    /// ~tens of bytes, so K can reach low hundreds under a bursty peer write —
    /// and `readFrame` hands them out one call at a time. Depth does not
    /// accumulate across reads (the next socket read only runs once this queue
    /// is empty), but one-shot burst depth is still enough to reject
    /// `Array.removeFirst()` draining: that shifts every remaining element and
    /// makes a K-frame drain O(K²). Consumed through `queuedFramesCursor`,
    /// matching `ProcessCodexAppServerTransport.takeBufferedLine()`.
    private var queuedFrames: [BridgeFrameReader.Frame] = []
    /// Read position in `queuedFrames`; appends only ever land past it. When
    /// it catches up to the end, the backing array resets so storage does not
    /// grow with total traffic.
    private var queuedFramesCursor = 0
    private var closeAfterQueuedFrames = false
    /// Injected monotonic clock. Deadline arguments to `readPermissionDecision`
    /// must be built from this same closure; a separate `MonotonicClock.now()`
    /// lives on a different timeline when tests inject a fake clock.
    let monotonicNow: () -> Date
    /// Reused across every `readFrame` poll instead of reallocating on each
    /// readiness event. Safe because nothing calls a connection concurrently:
    /// `BridgeHelperCommand` is the only caller and drives it from one
    /// synchronous CLI call chain. That is a call-site fact, not a type-level
    /// guarantee — `tail`, `queuedFrames`, `queuedFramesCursor`, and
    /// `closeAfterQueuedFrames` rely on the same assumption. Driving a
    /// connection from an async or concurrent context needs an actor or a lock
    /// around the whole read protocol, not just this buffer.
    private var readBuffer = [UInt8](repeating: 0, count: 8 * 1024)

    public init(
        fileDescriptor: Int32,
        token: String,
        session: String,
        monotonicNow: @escaping () -> Date = MonotonicClock.now
    ) {
        socketDescriptor = fileDescriptor
        self.token = token
        self.session = session
        self.monotonicNow = monotonicNow
        _ = fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
            var noSignal: Int32 = 1
            _ = setsockopt(socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        #endif
    }

    deinit {
        close(socketDescriptor)
    }

    public static func connect(
        state: BridgeStateFile,
        session: String,
        monotonicNow: @escaping () -> Date = MonotonicClock.now
    ) throws -> HelperConnection {
        // Glibc's overlay imports SOCK_STREAM as the enum __socket_type, not
        // Int32; musl's imports it as a plain Int32. Normalize per-platform.
        #if canImport(Darwin)
            let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #elseif canImport(Glibc)
            let socketDescriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #elseif canImport(Musl)
            let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard socketDescriptor >= 0 else { throw ConnectionError.connectFailed }

        do {
            #if canImport(Darwin)
                var noSignal: Int32 = 1
                guard
                    setsockopt(
                        socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                        socklen_t(MemoryLayout.size(ofValue: noSignal))
                    ) == 0
                else {
                    throw ConnectionError.connectFailed
                }
            #endif
            try connect(socketDescriptor: socketDescriptor, path: state.socket)
            return HelperConnection(fileDescriptor: socketDescriptor, token: state.token, session: session, monotonicNow: monotonicNow)
        } catch {
            close(socketDescriptor)
            throw error
        }
    }

    @discardableResult
    public func handshake(proto: String, helper: String, wallNow: Date = Date()) throws -> Date {
        try write(
            BridgeHandshake.hello(
                proto: proto,
                token: token,
                session: session,
                timestamp: wallNow.timeIntervalSince1970,
                helper: helper
            ).encodedLine()
        )

        let deadline = monotonicNow().addingTimeInterval(BridgeTunables.helloDeadline)
        while monotonicNow() < deadline {
            let frame = try readFrame(deadline: deadline)
            guard case .handshake(let handshake) = frame else { continue }
            switch handshake {
            case .helloAck(let ackSession, let ackProto, let timestamp)
            where ackSession == session && ackProto == proto:
                return Date(timeIntervalSince1970: timestamp)
            case .helloBusy(let busyProto) where busyProto == proto:
                throw ConnectionError.busy
            case .helloAck, .helloNack, .helloBusy, .hello:
                throw ConnectionError.protocolViolation
            }
        }
        throw ConnectionError.timedOut
    }

    public func send(_ envelope: BridgeEnvelope) throws {
        try write(envelope.encodedLine())
    }

    /// Returns only app→helper envelope types. The v1 app command surface is
    /// permission decisions; every other envelope is deliberately discarded.
    public func readPermissionDecision(deadline: Date) throws -> BridgeEnvelope? {
        while monotonicNow() < deadline {
            let frame = try readFrame(deadline: deadline)
            if case .envelope(let envelope) = frame,
                case .permissionDecision = envelope.message
            {
                return envelope
            }
        }
        // An already-passed deadline must surface the SAME way as one that
        // expires mid-read: the caller's timeout arm owns the expiry sweep
        // and the fail-closed deny. Returning nil here exits the wait loop
        // without sweeping — the pending entry never resolves, the outer
        // loop recomputes the same past deadline, and the process spins at
        // 100% CPU forever instead of denying and exiting.
        throw ConnectionError.timedOut
    }

    public func readBrowserResult(requestID: String, deadline: Date) throws -> BridgeEnvelope {
        while monotonicNow() < deadline {
            let frame = try readFrame(deadline: deadline)
            if case .envelope(let envelope) = frame,
                case .browserOpenResult(let result) = envelope.message,
                result.inReplyTo == requestID
            {
                return envelope
            }
        }
        throw ConnectionError.timedOut
    }

}

extension HelperConnection {
    private func readFrame(deadline: Date) throws -> BridgeFrameReader.Frame {
        while true {
            if let frame = takeQueuedFrame() {
                return frame
            }
            if closeAfterQueuedFrames {
                throw ConnectionError.protocolViolation
            }

            let pollResult = try pollForFrame(deadline: deadline)
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw ConnectionError.closed
            }
            if pollResult == 0 {
                let result = BridgeFrameReader.consume(
                    Data(), pendingTail: tail, now: monotonicNow(),
                    expectedToken: token, expectedSession: session
                )
                tail = result.tail
                if case .close = result.action { throw ConnectionError.protocolViolation }
                continue
            }

            let byteCount = read(socketDescriptor, &readBuffer, readBuffer.count)
            if byteCount < 0 {
                if errno == EINTR { continue }
                throw ConnectionError.closed
            }
            guard byteCount > 0 else { throw ConnectionError.closed }

            try enqueueFrames(byteCount: byteCount)
        }
    }

    private func pollForFrame(deadline: Date) throws -> Int32 {
        let remaining = deadline.timeIntervalSince(monotonicNow())
        guard remaining > 0 else { throw ConnectionError.timedOut }
        var descriptor = pollfd(fd: socketDescriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let pollInterval: TimeInterval
        if let tailStartedAt = tail.startedAt {
            // An idle connection can sleep until its real request deadline;
            // only a partial line needs an earlier wake for the reader's
            // resource-hostage deadline.
            let partialRemaining =
                BridgeFrameReader.partialLineDeadline
                - monotonicNow().timeIntervalSince(tailStartedAt)
            pollInterval = min(remaining, max(0.001, partialRemaining + 0.001))
        } else {
            pollInterval = remaining
        }
        let timeoutMilliseconds = Int32(min(pollInterval * 1_000, Double(Int32.max)).rounded(.up))
        #if canImport(Darwin)
            let pollResult = Darwin.poll(&descriptor, 1, timeoutMilliseconds)
        #elseif canImport(Glibc)
            let pollResult = Glibc.poll(&descriptor, 1, timeoutMilliseconds)
        #elseif canImport(Musl)
            let pollResult = Musl.poll(&descriptor, 1, timeoutMilliseconds)
        #endif
        return pollResult
    }

    private func enqueueFrames(byteCount: Int) throws {
        let result = BridgeFrameReader.consume(
            Data(readBuffer.prefix(byteCount)),
            pendingTail: tail,
            now: monotonicNow(),
            expectedToken: token,
            expectedSession: session
        )
        tail = result.tail
        queuedFrames.append(contentsOf: result.frames)
        if case .close = result.action {
            closeAfterQueuedFrames = true
            if queuedFramesCursor >= queuedFrames.count {
                throw ConnectionError.protocolViolation
            }
        }
    }

    func takeQueuedFrame() -> BridgeFrameReader.Frame? {
        guard queuedFramesCursor < queuedFrames.count else { return nil }
        let frame = queuedFrames[queuedFramesCursor]
        queuedFramesCursor += 1
        if queuedFramesCursor == queuedFrames.count {
            queuedFrames.removeAll()
            queuedFramesCursor = 0
        }
        return frame
    }

    private func write(_ line: String) throws {
        var data = Data(line.utf8)
        data.append(0x0A)
        try data.withUnsafeBytes { rawBuffer in
            var offset = 0
            while offset < rawBuffer.count {
                #if canImport(Darwin)
                    let count = Darwin.write(socketDescriptor, rawBuffer.baseAddress!.advanced(by: offset), rawBuffer.count - offset)
                #elseif canImport(Glibc)
                    let count = Glibc.send(
                        socketDescriptor, rawBuffer.baseAddress!.advanced(by: offset), rawBuffer.count - offset, Int32(MSG_NOSIGNAL))
                #elseif canImport(Musl)
                    let count = Musl.send(
                        socketDescriptor, rawBuffer.baseAddress!.advanced(by: offset), rawBuffer.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ConnectionError.writeFailed
                }
                guard count > 0 else { throw ConnectionError.writeFailed }
                offset += count
            }
        }
    }

    private static func connect(socketDescriptor: Int32, path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < capacity else {
            throw ConnectionError.invalidSocketPath
        }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            bytes.initializeMemory(as: UInt8.self, repeating: 0)
            bytes.copyBytes(from: pathBytes)
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                while true {
                    #if canImport(Darwin)
                        let result = Darwin.connect(socketDescriptor, socketAddress, length)
                    #elseif canImport(Glibc)
                        let result = Glibc.connect(socketDescriptor, socketAddress, length)
                    #elseif canImport(Musl)
                        let result = Musl.connect(socketDescriptor, socketAddress, length)
                    #endif
                    if result == 0 || errno != EINTR { return result }
                }
            }
        }
        guard result == 0 else { throw ConnectionError.connectFailed }
    }
}
