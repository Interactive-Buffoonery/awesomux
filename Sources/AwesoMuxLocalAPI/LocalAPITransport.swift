import Darwin
import Foundation

package struct LocalAPIIO {
    let deadline: ContinuousClock.Instant?
    let cancelled: @Sendable () -> Bool

    package init(deadline: ContinuousClock.Instant?, cancelled: @escaping @Sendable () -> Bool) {
        self.deadline = deadline
        self.cancelled = cancelled
    }

    package func wait(_ fileDescriptor: Int32, events: Int16) throws {
        try wait(fileDescriptor, events: events, peer: nil, revalidate: nil)
    }

    func wait(_ fileDescriptor: Int32, events: Int16, peer: Int32?, revalidate: (() throws -> Void)?) throws {
        guard fileDescriptor >= 0, (peer ?? 0) >= 0 else {
            throw cancelled() ? LocalAPIError.cancelled : LocalAPIError.transportFailure
        }
        let queue = kqueue()
        guard queue >= 0 else { throw LocalAPIError.transportFailure }
        defer { close(queue) }
        let filter = events == Int16(POLLIN) ? Int16(EVFILT_READ) : Int16(EVFILT_WRITE)
        let flags = UInt16(EV_ADD | EV_ENABLE)
        var changes = [kevent(ident: UInt(fileDescriptor), filter: filter, flags: flags, fflags: 0, data: 0, udata: nil)]
        if let peer {
            changes.append(kevent(ident: UInt(peer), filter: Int16(EVFILT_READ), flags: flags, fflags: 0, data: 0, udata: nil))
        }
        try awaitEvents(queue, changes: &changes, peer: peer, revalidate: revalidate)
    }

    private func awaitEvents(_ queue: Int32, changes: inout [kevent], peer: Int32?, revalidate: (() throws -> Void)?) throws {
        let count = Int32(changes.count)
        var ready = Array(repeating: kevent(), count: Int(count))
        while true {
            if cancelled() { throw LocalAPIError.cancelled }
            let outcome = try pollEvents(queue, changes: &changes, ready: &ready, revalidating: revalidate != nil)
            if outcome < 0 {
                continue
            }
            if cancelled() { throw LocalAPIError.cancelled }
            if outcome == 0 {
                if let deadline, ContinuousClock.now >= deadline { throw LocalAPIError.timeout }
                guard let revalidate else { throw LocalAPIError.timeout }
                try revalidate()
                continue
            }
            let events = ready.prefix(Int(outcome))
            if let peer, events.contains(where: { $0.ident == UInt(peer) && $0.filter == Int16(EVFILT_READ) }) {
                throw LocalAPIError.cancelled
            }
            guard events.allSatisfy({ $0.flags & UInt16(EV_ERROR) == 0 }) else { throw LocalAPIError.transportFailure }
            return
        }
    }

    private func pollEvents(_ queue: Int32, changes: inout [kevent], ready: inout [kevent], revalidating: Bool) throws -> Int32 {
        let count = Int32(changes.count)
        let now = ContinuousClock.now
        if let deadline, now >= deadline { throw LocalAPIError.timeout }
        var until = deadline
        if revalidating {
            let nextCheck = now.advanced(by: .milliseconds(200))
            until = deadline.map { min($0, nextCheck) } ?? nextCheck
        }
        let outcome: Int32
        if let until {
            let remaining = (until - now).components
            var timeout = timespec(tv_sec: Int(remaining.seconds), tv_nsec: Int(remaining.attoseconds / 1_000_000_000))
            outcome = kevent(queue, &changes, count, &ready, count, &timeout)
        } else {
            outcome = kevent(queue, &changes, count, &ready, count, nil)
        }
        if outcome < 0, errno != EINTR { throw LocalAPIError.transportFailure }
        return outcome
    }

    func read(_ fileDescriptor: Int32, count: Int) throws -> Data {
        try Self.read(fileDescriptor, count: count, awaiting: { try wait(fileDescriptor, events: Int16(POLLIN)) }, cancelled: cancelled)
    }

    static func read(
        _ fileDescriptor: Int32, count: Int, awaiting: () throws -> Void, cancelled: () -> Bool = { false },
        endOfFile: LocalAPIError = .transportFailure
    ) throws -> Data {
        var result = Data(count: count)
        var offset = 0
        while offset < count {
            try awaiting()
            let byteCount = result.withUnsafeMutableBytes { bytes in
                Darwin.read(fileDescriptor, bytes.baseAddress!.advanced(by: offset), count - offset)
            }
            if byteCount < 0, errno == EAGAIN || errno == EINTR { continue }
            guard byteCount > 0 else {
                if cancelled() { throw LocalAPIError.cancelled }
                throw byteCount == 0 ? endOfFile : LocalAPIError.transportFailure
            }
            offset += byteCount
        }
        return result
    }

    func readFrame(_ fileDescriptor: Int32, maximum: Int, oversized: LocalAPIError) throws -> Data {
        let header = try read(fileDescriptor, count: 4)
        let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0 else { throw LocalAPIError.invalidRequest }
        guard length <= maximum else { throw oversized }
        return try read(fileDescriptor, count: Int(length))
    }

    func writeFrame(_ fileDescriptor: Int32, data: Data) throws {
        let frame = Self.frame(data)
        var offset = 0
        while offset < frame.count {
            try wait(fileDescriptor, events: Int16(POLLOUT))
            let byteCount = frame.withUnsafeBytes { bytes in
                Darwin.write(fileDescriptor, bytes.baseAddress!.advanced(by: offset), frame.count - offset)
            }
            if byteCount < 0, errno == EAGAIN || errno == EINTR { continue }
            guard byteCount > 0 else { throw LocalAPIError.transportFailure }
            offset += byteCount
        }
    }

    static func frame(_ data: Data) -> Data {
        let length = UInt32(data.count)
        var frame = Data([
            UInt8((length >> 24) & 255),
            UInt8((length >> 16) & 255),
            UInt8((length >> 8) & 255),
            UInt8(length & 255),
        ])
        frame.append(data)
        return frame
    }

    static func writeNonblockingChunk(_ fileDescriptor: Int32, frame: Data, offset: Int) throws -> Int {
        guard offset < frame.count else { return 0 }
        let count = min(16 * 1024, frame.count - offset)
        let written = frame.withUnsafeBytes { bytes in
            send(fileDescriptor, bytes.baseAddress!.advanced(by: offset), count, MSG_DONTWAIT)
        }
        if written < 0, errno == EAGAIN || errno == EINTR { return 0 }
        guard written > 0 else { throw LocalAPIError.transportFailure }
        return written
    }

    static func configure(_ fileDescriptor: Int32) throws {
        guard fileDescriptor >= 0 else { throw LocalAPIError.transportFailure }
        var enabled: Int32 = 1
        guard fcntl(fileDescriptor, F_SETFD, FD_CLOEXEC) == 0,
            fcntl(fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
            setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw LocalAPIError.transportFailure }
    }

    static func connect(_ fileDescriptor: Int32, to address: sockaddr_un, awaiting: () throws -> Void) throws {
        var address = address
        let outcome = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fileDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard outcome != 0 else { return }
        let connectError = errno
        guard connectError == EINPROGRESS else { throw socketAccessError(connectError, fallback: .appUnavailable) }
        try awaiting()
        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fileDescriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
            throw socketAccessError(errno, fallback: .appUnavailable)
        }
        guard socketError == 0 else { throw socketAccessError(socketError, fallback: .appUnavailable) }
    }

    static func socketAccessError(_ code: Int32, fallback: LocalAPIError) -> LocalAPIError {
        code == EACCES || code == EPERM ? .socketAccessDenied : fallback
    }

    static func validatePeer(_ fileDescriptor: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fileDescriptor, &uid, &gid) == 0, uid == geteuid() else { throw LocalAPIError.insecureEndpoint }
    }
}

public enum LocalAPIClient {
    public static func call(_ request: LocalAPIRequest) throws -> LocalAPIResponse {
        try exchange(request) { _, response in response }
    }

    public static func watch(
        _ request: LocalAPIRequest,
        accepted: (LocalAPIResponse) throws -> Void,
        receive: (LocalAPIWatchFrame) throws -> Void
    ) throws -> LocalAPIResponse {
        guard request.operation == LocalAPIOperation.watch.rawValue else { throw LocalAPIError.invalidRequest }
        return try exchange(request) { fileDescriptor, response in
            guard response.error == nil else { return response }
            guard response.pane != nil else { throw LocalAPIError.invalidRequest }
            try accepted(response)
            let transport = LocalAPIIO(deadline: nil, cancelled: { false })
            while true {
                let data = try transport.readFrame(
                    fileDescriptor, maximum: LocalAPIContract.maximumResponseBytes, oversized: .responseTooLarge)
                guard let frame = try? LocalAPIContract.decoder().decode(LocalAPIWatchFrame.self, from: data) else {
                    throw LocalAPIError.invalidRequest
                }
                try receive(frame)
                if frame.type == .end { return response }
            }
        }
    }

    private static func exchange(
        _ request: LocalAPIRequest, receive: (Int32, LocalAPIResponse) throws -> LocalAPIResponse
    ) throws -> LocalAPIResponse {
        let endpoint = try LocalAPIEndpoint(profile: request.profile)
        try endpoint.validateSocket()
        let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fileDescriptor >= 0 else { throw LocalAPIIO.socketAccessError(errno, fallback: .transportFailure) }
        defer { close(fileDescriptor) }
        try LocalAPIIO.configure(fileDescriptor)
        let transport = LocalAPIIO(deadline: .now.advanced(by: .seconds(LocalAPIContract.timeout)), cancelled: { false })
        try LocalAPIIO.connect(fileDescriptor, to: endpoint.address()) { try transport.wait(fileDescriptor, events: Int16(POLLOUT)) }
        try endpoint.validateSocket()
        try LocalAPIIO.validatePeer(fileDescriptor)
        let data = try LocalAPIContract.encoder().encode(request)
        guard data.count <= LocalAPIContract.maximumRequestBytes else { throw LocalAPIError.requestTooLarge }
        try transport.writeFrame(fileDescriptor, data: data)
        let reply = try transport.readFrame(fileDescriptor, maximum: LocalAPIContract.maximumResponseBytes, oversized: .responseTooLarge)
        guard let response = try? LocalAPIContract.decoder().decode(LocalAPIResponse.self, from: reply),
            response.schemaVersion == LocalAPIContract.version,
            response.requestID == request.requestID
        else { throw LocalAPIError.invalidRequest }
        if response.error == nil {
            guard response.profile == request.profile, response.appInstanceID != nil,
                response.capturedAt != nil
            else { throw LocalAPIError.profileMismatch }
        }
        return try receive(fileDescriptor, response)
    }
}
