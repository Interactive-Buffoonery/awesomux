import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Dispatch
import Foundation

extension BridgeConnectionActor {
    func readReadyConnection(_ id: ConnectionID) async {
        guard let state = connections[id] else { return }
        let capacity = readBuffer.count
        while connections[id] != nil {
            let byteCount = Darwin.read(state.socketDescriptor, &readBuffer, capacity)
            if byteCount < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                await closeUnexpectedConnection(id)
                return
            }
            guard byteCount > 0 else {
                await closeUnexpectedConnection(id)
                return
            }

            await consume(Data(readBuffer.prefix(byteCount)), for: id)
            if byteCount < capacity { return }
        }
    }

    private func consume(_ data: Data, for id: ConnectionID) async {
        guard var state = connections[id] else { return }
        let result = BridgeFrameReader.consume(
            data,
            pendingTail: state.tail,
            now: MonotonicClock.now(),
            expectedToken: expectedToken,
            expectedSession: expectedSession
        )
        state.tail = result.tail
        schedulePartialDeadline(for: id, state: &state)

        for frame in result.frames {
            guard process(frame, id: id, state: &state) else {
                await closeUnexpectedConnection(id)
                return
            }
        }
        connections[id] = state

        if case .close = result.action { await closeUnexpectedConnection(id) }
    }

    private func process(_ frame: BridgeFrameReader.Frame, id: ConnectionID, state: inout ConnectionState) -> Bool {
        switch frame {
        case .handshake(.hello):
            guard !state.hasHello else { return false }
            state.hasHello = true
        case .handshake:
            return false
        case .envelope(let envelope):
            guard state.hasHello else { return false }
            guard let lane = state.lane, activeConnections[lane] == id, Self.isAllowedInbound(envelope.message, lane: lane) else {
                return true
            }
            if lane == .browser {
                guard !state.browserRequestDelivered else { return false }
                state.browserRequestDelivered = true
                if case .browserOpenRequest(let request) = envelope.message {
                    let remaining = max(0, min(120, request.expiresAt - Date().timeIntervalSince1970))
                    state.browserRequest = BrowserRequestContext(
                        generation: state.generation,
                        id: envelope.id,
                        token: envelope.token,
                        session: envelope.session,
                        deadline: MonotonicClock.now().addingTimeInterval(remaining)
                    )
                    state.browserDeadlineSource?.schedule(deadline: .now() + remaining)
                }
            }
        }
        return deliver(frame, id: id, generation: state.generation)
    }
    /// Yields one validated frame to the delivery stream, treating a bounded-
    /// buffer drop as the flood signal: a helper
    /// that outruns `BridgeTunables.frameQueueCap` queued frames is broken or
    /// hostile, and the connection is closed — the same posture as the
    /// reader's unterminated-line close. Returns false when the connection
    /// was closed so the caller stops processing this batch.
    private func deliver(
        _ frame: BridgeFrameReader.Frame,
        id: ConnectionID,
        generation: Generation
    ) -> Bool {
        let result = frameContinuation.yield(
            FrameDelivery(connection: id, generation: generation, frame: frame)
        )
        if case .dropped = result {
            return false
        }
        return true
    }

    private func schedulePartialDeadline(for id: ConnectionID, state: inout ConnectionState) {
        state.partialDeadlineTask?.cancel()
        state.partialDeadlineTask = nil
        guard state.tail.startedAt != nil else { return }
        let remaining =
            BridgeFrameReader.partialLineDeadline
            - MonotonicClock.now().timeIntervalSince(state.tail.startedAt!)
        state.partialDeadlineTask = Task { [weak self] in
            try? await ContinuousClock().sleep(for: .seconds(max(0, remaining) + 0.001))
            guard !Task.isCancelled else { return }
            await self?.checkPartialDeadline(for: id)
        }
    }

    private func checkPartialDeadline(for id: ConnectionID) async {
        guard connections[id]?.tail.startedAt != nil else { return }
        await consume(Data(), for: id)
    }

    func expireHello(for id: ConnectionID) {
        guard connections[id]?.lane == nil else { return }
        _ = closeConnection(id)
    }

    func expireBrowserConnection(_ id: ConnectionID) async {
        guard var state = connections[id],
            state.lane == .browser,
            activeConnections[.browser] == id
        else { return }
        guard let request = state.browserRequest else {
            await closeUnexpectedConnection(id)
            return
        }
        guard request.generation == state.generation, !state.browserReplyClaimed else { return }
        let remaining = request.deadline.timeIntervalSince(MonotonicClock.now())
        if remaining > 0 {
            state.browserDeadlineSource?.schedule(deadline: .now() + remaining)
            return
        }

        let envelope = BridgeEnvelope(
            token: request.token,
            session: request.session,
            id: UUID().uuidString,
            ts: Date().timeIntervalSince1970,
            message: .browserOpenResult(
                BrowserOpenResult(inReplyTo: request.id, outcome: .expired)
            )
        )
        guard let line = try? envelope.encodedLine() else {
            await closeUnexpectedConnection(id)
            return
        }
        state.browserReplyClaimed = true
        connections[id] = state
        _ = await write(line, to: id)
        await closeUnexpectedConnection(id)
    }
}

extension BridgeConnectionActor {
    func activeState(matching generation: Generation) -> (ConnectionID, ConnectionState)? {
        for lane in [Lane.legacy, .browser] {
            if let state = activeState(matching: generation, lane: lane) { return state }
        }
        return nil
    }

    func activeState(matching generation: Generation, lane: Lane) -> (ConnectionID, ConnectionState)? {
        guard let activeConnection = activeConnections[lane],
            let state = connections[activeConnection],
            state.generation == generation
        else {
            return nil
        }
        return (activeConnection, state)
    }

    func write(_ line: String, to id: ConnectionID) async -> Bool {
        let deadline = ContinuousClock.now.advanced(
            by: .seconds(BridgeTunables.outboundWriteDeadline)
        )
        while connections[id]?.isWriting == true {
            try? await ContinuousClock().sleep(for: .milliseconds(1))
            guard !Task.isCancelled, connections[id] != nil else { return false }
            if ContinuousClock.now >= deadline {
                await closeUnexpectedConnection(id)
                return false
            }
        }
        guard var state = connections[id] else { return false }
        state.isWriting = true
        connections[id] = state
        defer {
            if var current = connections[id], current.socketDescriptor == state.socketDescriptor {
                current.isWriting = false
                connections[id] = current
            }
        }

        return await writeLine(line, to: id, socketDescriptor: state.socketDescriptor, deadline: deadline)
    }

    func writeLine(_ line: String, to id: ConnectionID, socketDescriptor: Int32, deadline: ContinuousClock.Instant) async -> Bool {
        var bytes = Array(line.utf8)
        bytes.append(0x0A)
        var offset = 0
        var retryDelay: Duration = .milliseconds(1)
        while offset < bytes.count {
            guard !Task.isCancelled,
                let current = connections[id],
                current.socketDescriptor == socketDescriptor
            else {
                return false
            }

            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(socketDescriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                // Yield actor isolation so deadlines, replacement, and shutdown
                // stay live while a peer applies socket backpressure.
                try? await ContinuousClock().sleep(for: retryDelay)
                if ContinuousClock.now >= deadline {
                    await closeUnexpectedConnection(id)
                    return false
                }
                retryDelay = min(retryDelay * 2, .milliseconds(50))
                continue
            }
            guard count > 0 else {
                await closeUnexpectedConnection(id)
                return false
            }
            offset += count
            retryDelay = .milliseconds(1)
        }
        return true
    }

    @discardableResult
    func closeConnection(_ id: ConnectionID) -> (Generation, Lane?)? {
        guard let state = connections.removeValue(forKey: id) else { return nil }
        let activeLane = state.lane.flatMap { activeConnections[$0] == id ? $0 : nil }
        if let activeLane { activeConnections[activeLane] = nil }
        state.helloDeadlineTask?.cancel()
        state.partialDeadlineTask?.cancel()
        state.browserDeadlineSource?.cancel()
        state.readSource.cancel()
        return (state.generation, activeLane)
    }

    func closeUnexpectedConnection(_ id: ConnectionID) async {
        guard let (generation, lane) = closeConnection(id), let lane else { return }
        switch lane {
        case .legacy:
            await connectionLostHandler?(id, generation)
        case .browser:
            await browserConnectionLostHandler?(generation)
        }
    }

    private static func isAllowedInbound(_ message: BridgeMessage, lane: Lane) -> Bool {
        switch (lane, message) {
        case (.legacy, .agentStatus), (.legacy, .paneRename), (.legacy, .handoffNotify),
            (.legacy, .permissionRequest), (.legacy, .permissionResolved):
            // The helper sends `permission-resolved` when it can no longer
            // deliver a decision. The app must then retract the prompt.
            true
        case (.browser, .browserOpenRequest):
            true
        case (.legacy, .permissionDecision), (.legacy, .browserOpenRequest),
            (.legacy, .browserOpenResult), (.browser, .agentStatus),
            (.browser, .paneRename), (.browser, .handoffNotify),
            (.browser, .permissionRequest), (.browser, .permissionDecision),
            (.browser, .permissionResolved), (.browser, .browserOpenResult):
            // `permission-decision` is app→helper only; an inbound one is a
            // misdirected/forged frame and is dropped, never surfaced.
            false
        }
    }

    static func configureCloseOnExecAndNonblocking(_ socketDescriptor: Int32) throws {
        guard fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw ConnectionError.socketConfigurationFailed
        }
        let flags = fcntl(socketDescriptor, F_GETFL)
        guard flags >= 0, fcntl(socketDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw ConnectionError.socketConfigurationFailed
        }
    }

    static func configureConnection(_ socketDescriptor: Int32) throws {
        try configureCloseOnExecAndNonblocking(socketDescriptor)
        var noSignal: Int32 = 1
        guard
            setsockopt(
                socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                socklen_t(MemoryLayout.size(ofValue: noSignal))
            ) == 0
        else {
            throw ConnectionError.socketConfigurationFailed
        }
    }

    static func bind(_ socketDescriptor: Int32, to path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < capacity else {
            throw BridgeListenerDirectory.DirectoryError.socketPathTooLong
        }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            bytes.initializeMemory(as: UInt8.self, repeating: 0)
            bytes.copyBytes(from: pathBytes)
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(socketDescriptor, socketAddress, length)
            }
        }
        guard result == 0 else { throw ConnectionError.bindFailed }
    }

    static func isOwnerOnlySocket(at path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0
            && status.st_uid == geteuid()
            && status.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
            && status.st_mode & 0o077 == 0
    }

    static func remove(_ directory: BridgeListenerDirectory) {
        _ = Darwin.unlink(directory.socketPath)
        _ = Darwin.rmdir(directory.directoryPath)
    }

    struct ConnectionState: Sendable {
        let socketDescriptor: Int32
        var generation: Generation
        var lane: Lane?
        let readSource: DispatchSourceRead
        var tail = BridgeFrameReader.PendingTail.empty
        var hasHello = false
        var browserRequestDelivered = false
        var browserRequest: BrowserRequestContext?
        var browserReplyClaimed = false
        var browserDeadlineSource: DispatchSourceTimer?
        var isWriting = false
        var helloDeadlineTask: Task<Void, Never>?
        var partialDeadlineTask: Task<Void, Never>?

        init(socketDescriptor: Int32, generation: Generation, lane: Lane? = nil, readSource: DispatchSourceRead) {
            self.socketDescriptor = socketDescriptor
            self.generation = generation
            self.lane = lane
            self.readSource = readSource
        }
    }

    struct BrowserRequestContext: Sendable {
        let generation: Generation
        let id: String
        let token: String
        let session: String
        let deadline: Date
    }
}
