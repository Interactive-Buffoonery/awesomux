import Darwin
import Foundation

public final class LocalAPIServer: @unchecked Sendable {
    public typealias Capture =
        @MainActor @Sendable (
            LocalAPIRequest,
            UUID,
            LocalAPIAuthorizationLease
        ) async -> LocalAPIResponse
    package typealias PrepareWatch =
        @MainActor @Sendable (LocalAPIRequest, LocalAPIAuthorizationLease, ContinuousClock.Instant) async throws -> LocalAPIWatchTarget

    private let endpoint: LocalAPIEndpoint
    public let instanceID: UUID
    private let authorization: LocalAPIAuthorizationProvider
    private let capture: Capture
    private let prepareWatch: PrepareWatch?
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var started = false
    private var clients: [Int32: ClientState] = [:]
    private var pendingCaptures = 0
    private var pendingWatchPreparations = 0
    private let acceptSource: DispatchSourceRead
    private let workers = DispatchGroup()

    public convenience init(
        profile: String,
        instanceID: UUID = UUID(),
        authorization: LocalAPIAuthorizationProvider = .disabled,
        capture: @escaping Capture
    ) throws {
        try self.init(profile: profile, instanceID: instanceID, authorization: authorization, prepareWatch: nil, capture: capture)
    }

    package init(
        profile: String, instanceID: UUID, authorization: LocalAPIAuthorizationProvider,
        prepareWatch: PrepareWatch?, capture: @escaping Capture
    ) throws {
        let endpoint = try LocalAPIEndpoint(profile: profile, create: true)
        self.instanceID = instanceID
        self.endpoint = endpoint
        self.authorization = authorization
        self.capture = capture
        self.prepareWatch = prepareWatch
        var initialized = false
        defer {
            if !initialized {
                endpoint.cleanup()
                endpoint.releaseOwnership()
            }
        }
        try endpoint.takeOwnership()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalAPIError.transportFailure }
        do {
            try LocalAPIIO.configure(fd)
            var address = try endpoint.address()
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw LocalAPIError.transportFailure }
            // The enclosing directory is private before the socket becomes visible.
            try endpoint.recordSocket()
            guard listen(fd, Int32(LocalAPIContract.maximumClients)) == 0 else { throw LocalAPIError.transportFailure }
        } catch {
            close(fd)
            throw error
        }
        listener = fd
        let queue = DispatchQueue(label: "awesomux.local-api.accept", qos: .utility)
        acceptSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        acceptSource.setEventHandler { [weak self] in self?.acceptClients() }
        let group = workers
        acceptSource.setCancelHandler {
            group.wait()
            close(fd)
        }
        initialized = true
    }

    deinit { stop() }

    public func start() {
        let shouldStart = lock.withLock {
            guard !started, !stopped else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        acceptSource.resume()
    }

    public func stop() {
        let shouldResume = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            endpoint.cleanup()
            endpoint.releaseOwnership()
            for fd in clients.keys { shutdown(fd, SHUT_RDWR) }
            if !started {
                started = true
                return true
            }
            return false
        }
        acceptSource.cancel()
        if shouldResume { acceptSource.resume() }
    }

    public func invalidate(connectionID: UUID? = nil) {
        lock.withLock {
            for (fd, state) in clients where connectionID == nil || state.connectionID == connectionID {
                shutdown(fd, SHUT_RDWR)
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptClients() {
        // Yield the queue under continuous admission pressure so cancellation
        // and other work are not starved by a flood of immediately-ready peers.
        for _ in 0..<16 {
            guard !isStopped else { return }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            do {
                try LocalAPIIO.configure(fd)
                try LocalAPIIO.validatePeer(fd)
            } catch {
                close(fd)
                continue
            }
            let admitted = lock.withLock {
                guard !stopped, clients.values.count(where: { !$0.watching }) < LocalAPIContract.maximumClients else { return false }
                clients[fd] = ClientState()
                return true
            }
            guard admitted else {
                close(fd)
                continue
            }
            workers.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                defer {
                    lock.withLock {
                        clients.removeValue(forKey: fd)
                        close(fd)
                    }
                    workers.leave()
                }
                serve(fd)
            }
        }
    }

    private func serve(_ fd: Int32) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(LocalAPIContract.timeout))
        let io = LocalAPIIO(deadline: deadline, cancelled: { [self] in isStopped })
        var requestID: UUID?
        var responseStarted = false
        do {
            let data = try io.readFrame(fd, maximum: LocalAPIContract.maximumRequestBytes, oversized: .requestTooLarge)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                Set(object.keys).isSubset(of: [
                    "schemaVersion", "requestID", "profile", "operation", "connectionID", "credential", "paneID", "targetVersion", "limit",
                    "source", "cursor", "includeCommandEvents", "targetName", "name", "direction", "text", "key",
                ]),
                let request = try? LocalAPIContract.decoder().decode(LocalAPIRequest.self, from: data)
            else { throw LocalAPIError.invalidRequest }
            requestID = request.requestID
            guard request.schemaVersion == LocalAPIContract.version else { throw LocalAPIError.unsupportedVersion }
            guard request.profile == endpoint.profile else { throw LocalAPIError.profileMismatch }
            guard let operation = LocalAPIOperation(rawValue: request.operation) else { throw LocalAPIError.unsupportedOperation }
            guard operation == .attentionEvents || object["includeCommandEvents"] == nil else {
                throw LocalAPIError.invalidRequest
            }
            if !operation.isPaneIO {
                guard object["text"] == nil, object["key"] == nil else { throw LocalAPIError.invalidRequest }
            }
            if !operation.isLayout && !operation.isPaneIO && operation != .watch {
                guard object["targetName"] == nil, object["name"] == nil, object["direction"] == nil else {
                    throw LocalAPIError.invalidRequest
                }
            }
            switch operation {
            case .agentContext:
                guard request.paneID != nil, request.targetVersion != nil,
                    request.source != nil, request.cursor == nil, let limit = request.limit, limit > 0
                else { throw LocalAPIError.invalidRequest }
            case .attentionEvents:
                guard request.paneID == nil, request.targetVersion == nil, request.source == nil,
                    let limit = request.limit, limit > 0,
                    request.cursor.map({ !$0.isEmpty && $0.utf8.count <= 2048 }) ?? true
                else { throw LocalAPIError.invalidRequest }
            case .connectionStatus, .capabilities, .listAgents:
                guard request.paneID == nil, request.targetVersion == nil,
                    request.source == nil, request.limit == nil, request.cursor == nil
                else { throw LocalAPIError.invalidRequest }
            case .list, .create, .split, .focus, .close, .read, .watch, .paste, .key:
                try request.validatePaneArguments(for: operation)
            }
            let lease = try authorization.authorize(request).get()
            lock.withLock { clients[fd]?.connectionID = lease.connectionID }
            _ = try authorization.authorize(request, matching: lease).get()
            if operation == .watch {
                guard let prepareWatch else { throw LocalAPIError.unsupportedOperation }
                let reserved = lock.withLock {
                    guard !stopped, clients.values.count(where: { $0.watching }) < LocalAPIContract.maximumWatches else { return false }
                    clients[fd]?.watching = true
                    return true
                }
                guard reserved else { throw LocalAPIError.endpointBusy }
                let target = try captureOnMain(fd, deadline: deadline, watch: true) {
                    _ = try self.authorization.authorize(request, matching: lease).get()
                    return try await prepareWatch(request, lease, deadline)
                }
                let relay = LocalAPIWatchRelay(client: fd, target: target) { [authorization] in
                    _ = try authorization.commit(request, lease: lease) { 0 }
                }
                try DispatchQueue.main.sync {
                    try MainActor.assumeIsolated {
                        guard !self.isStopped else { throw LocalAPIError.cancelled }
                        try relay.checkLease()
                        try target.validate()
                        target.setRelayActive(true)
                    }
                }
                defer { DispatchQueue.main.async { target.setRelayActive(false) } }
                let response = LocalAPIResponse(
                    requestID: request.requestID, profile: request.profile, appInstanceID: instanceID, capturedAt: Date(), pane: target.pane
                )
                try relay.relay(handshakeDeadline: deadline, response: response) { data, deadline in
                    try writeAuthorizedFrame(data, started: &responseStarted) {
                        try relay.wait(fd, events: Int16(POLLOUT), deadline: deadline)
                    } commit: { frame, offset in
                        // Target mutations and the nonblocking write share one main-actor turn.
                        try DispatchQueue.main.sync {
                            try MainActor.assumeIsolated {
                                guard ContinuousClock.now < deadline else { throw LocalAPIError.timeout }
                                try target.validate()
                                return try self.authorization.commit(request, lease: lease) {
                                    try LocalAPIIO.writeNonblockingChunk(fd, frame: frame, offset: offset)
                                }
                            }
                        }
                    }
                }
                return
            }
            let response = try captureOnMain(fd, deadline: deadline) {
                switch self.authorization.authorize(request, matching: lease) {
                case .failure(let denied):
                    LocalAPIResponse(requestID: request.requestID, error: denied)
                case .success:
                    await self.capture(request, self.instanceID, lease)
                }
            }
            if isStopped { throw LocalAPIError.cancelled }
            var encoded = try LocalAPIContract.encoder().encode(response)
            if encoded.count > LocalAPIContract.maximumResponseBytes {
                encoded = try LocalAPIContract.encoder().encode(LocalAPIResponse(requestID: requestID, error: .responseTooLarge))
            }
            try writeAuthorizedFrame(encoded, started: &responseStarted) {
                try io.wait(fd, events: Int16(POLLOUT))
            } commit: { frame, offset in
                try authorization.commit(request, lease: lease) {
                    try LocalAPIIO.writeNonblockingChunk(fd, frame: frame, offset: offset)
                }
            }
        } catch {
            guard !isStopped, !responseStarted,
                let data = try? LocalAPIContract.encoder().encode(
                    LocalAPIResponse(requestID: requestID, error: (error as? LocalAPIError) ?? .transportFailure)
                )
            else { return }
            // A fresh short deadline allows a typed timeout reply without extending
            // a stalled client's original admission indefinitely.
            let replyIO = LocalAPIIO(deadline: .now.advanced(by: .milliseconds(100)), cancelled: { [self] in isStopped })
            try? replyIO.writeFrame(fd, data: data)
        }
    }

    private func captureOnMain<Value: Sendable>(
        _ fd: Int32, deadline: ContinuousClock.Instant, watch: Bool = false,
        capture: @escaping @MainActor @Sendable () async throws -> Value
    ) throws -> Value {
        let peerFD = dup(fd)
        guard peerFD >= 0 else { throw LocalAPIError.transportFailure }
        guard fcntl(peerFD, F_SETFD, FD_CLOEXEC) == 0 else {
            close(peerFD)
            throw LocalAPIError.transportFailure
        }
        let reserved = lock.withLock {
            guard !stopped else { return false }
            if watch {
                guard pendingWatchPreparations < LocalAPIContract.maximumWatches else { return false }
                pendingWatchPreparations += 1
            } else {
                guard pendingCaptures < LocalAPIContract.maximumClients else { return false }
                pendingCaptures += 1
            }
            return true
        }
        guard reserved else {
            close(peerFD)
            throw LocalAPIError.endpointBusy
        }
        let box = CaptureBox<Value>()
        let captureTask = Task { @MainActor [self] in
            defer {
                lock.withLock {
                    if watch { pendingWatchPreparations -= 1 } else { pendingCaptures -= 1 }
                }
            }
            guard box.isActive, !isStopped else { return }
            do {
                box.complete(.success(try await capture()))
            } catch {
                box.complete(.failure(error))
            }
        }
        let peer = DispatchSource.makeReadSource(fileDescriptor: peerFD, queue: .global(qos: .utility))
        peer.setEventHandler {
            var byte: UInt8 = 0
            let peek = recv(peerFD, &byte, 1, MSG_PEEK)
            if peek >= 0 {
                box.fail(peek == 0 ? .cancelled : .invalidRequest)
                captureTask.cancel()
            }
        }
        peer.setCancelHandler { close(peerFD) }
        peer.resume()
        defer {
            peer.cancel()
            box.cancel()
            captureTask.cancel()
        }
        let remaining = (deadline - .now).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard seconds > 0, box.ready.wait(timeout: .now() + seconds) == .success else {
            throw LocalAPIError.timeout
        }
        guard let result = box.result else { throw LocalAPIError.cancelled }
        return try result.get()
    }

    private func writeAuthorizedFrame(
        _ data: Data, started: inout Bool,
        wait: () throws -> Void,
        commit: (Data, Int) throws -> Int
    ) throws {
        let frame = LocalAPIIO.frame(data)
        var offset = 0
        while offset < frame.count {
            try wait()
            offset += try commit(frame, offset)
            started = started || offset > 0
        }
    }
}

private struct ClientState {
    var connectionID: UUID?
    var watching = false
}

private final class CaptureBox<Value: Sendable>: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var active = true
    private var value: Result<Value, any Error>?
    var isActive: Bool { lock.withLock { active } }
    var result: Result<Value, any Error>? { lock.withLock { value } }
    func complete(_ result: Result<Value, any Error>) {
        lock.withLock { if active { value = result } }
        ready.signal()
    }
    func fail(_ error: LocalAPIError) {
        lock.withLock {
            active = false
            value = .failure(error)
        }
        ready.signal()
    }
    func cancel() { lock.withLock { active = false } }
}
