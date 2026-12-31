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
        let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else { throw LocalAPIError.transportFailure }
        do {
            try LocalAPIIO.configure(socketDescriptor)
            var address = try endpoint.address()
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw LocalAPIError.transportFailure }
            // The enclosing directory is private before the socket becomes visible.
            try endpoint.recordSocket()
            guard listen(socketDescriptor, Int32(LocalAPIContract.maximumClients)) == 0 else { throw LocalAPIError.transportFailure }
        } catch {
            close(socketDescriptor)
            throw error
        }
        listener = socketDescriptor
        let queue = DispatchQueue(label: "awesomux.local-api.accept", qos: .utility)
        acceptSource = DispatchSource.makeReadSource(fileDescriptor: socketDescriptor, queue: queue)
        acceptSource.setEventHandler { [weak self] in self?.acceptClients() }
        let group = workers
        acceptSource.setCancelHandler {
            group.wait()
            close(socketDescriptor)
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
            for socketDescriptor in clients.keys { shutdown(socketDescriptor, SHUT_RDWR) }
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
            for (socketDescriptor, state) in clients where connectionID == nil || state.connectionID == connectionID {
                shutdown(socketDescriptor, SHUT_RDWR)
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptClients() {
        // Yield the queue under continuous admission pressure so cancellation
        // and other work are not starved by a flood of immediately-ready peers.
        for _ in 0..<16 {
            guard !isStopped else { return }
            let socketDescriptor = accept(listener, nil, nil)
            guard socketDescriptor >= 0 else { return }
            do {
                try LocalAPIIO.configure(socketDescriptor)
                try LocalAPIIO.validatePeer(socketDescriptor)
            } catch {
                close(socketDescriptor)
                continue
            }
            let admitted = lock.withLock {
                guard !stopped, clients.values.count(where: { !$0.watching }) < LocalAPIContract.maximumClients else { return false }
                clients[socketDescriptor] = ClientState()
                return true
            }
            guard admitted else {
                close(socketDescriptor)
                continue
            }
            workers.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                defer {
                    lock.withLock {
                        clients.removeValue(forKey: socketDescriptor)
                        close(socketDescriptor)
                    }
                    workers.leave()
                }
                serve(socketDescriptor)
            }
        }
    }

    private func serve(_ socketDescriptor: Int32) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(LocalAPIContract.timeout))
        let transport = LocalAPIIO(deadline: deadline, cancelled: { [self] in isStopped })
        var requestID: UUID?
        var responseStarted = false
        do {
            let data = try transport.readFrame(socketDescriptor, maximum: LocalAPIContract.maximumRequestBytes, oversized: .requestTooLarge)
            let (request, operation) = try LocalAPIRequestDecoder(profile: endpoint.profile).decode(data, requestID: &requestID)
            let lease = try authorization.authorize(request).get()
            lock.withLock { clients[socketDescriptor]?.connectionID = lease.connectionID }
            _ = try authorization.authorize(request, matching: lease).get()
            if operation == .watch {
                try serveWatch(socketDescriptor, request: request, lease: lease, deadline: deadline, responseStarted: &responseStarted)
                return
            }
            let response = try captureOnMain(socketDescriptor, deadline: deadline) {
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
                try transport.wait(socketDescriptor, events: Int16(POLLOUT))
            } commit: { frame, offset in
                try authorization.commit(request, lease: lease) {
                    try LocalAPIIO.writeNonblockingChunk(socketDescriptor, frame: frame, offset: offset)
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
            try? replyIO.writeFrame(socketDescriptor, data: data)
        }
    }

    private func serveWatch(
        _ socketDescriptor: Int32, request: LocalAPIRequest, lease: LocalAPIAuthorizationLease,
        deadline: ContinuousClock.Instant, responseStarted: inout Bool
    ) throws {
        guard let prepareWatch else { throw LocalAPIError.unsupportedOperation }
        let reserved = lock.withLock {
            guard !stopped, clients.values.count(where: { $0.watching }) < LocalAPIContract.maximumWatches else { return false }
            clients[socketDescriptor]?.watching = true
            return true
        }
        guard reserved else { throw LocalAPIError.endpointBusy }
        let target = try captureOnMain(socketDescriptor, deadline: deadline, watch: true) {
            _ = try self.authorization.authorize(request, matching: lease).get()
            return try await prepareWatch(request, lease, deadline)
        }
        let relay = LocalAPIWatchRelay(client: socketDescriptor, target: target) { [authorization] in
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
                try relay.wait(socketDescriptor, events: Int16(POLLOUT), deadline: deadline)
            } commit: { frame, offset in
                // Target mutations and the nonblocking write share one main-actor turn.
                try DispatchQueue.main.sync {
                    try MainActor.assumeIsolated {
                        guard ContinuousClock.now < deadline else { throw LocalAPIError.timeout }
                        try target.validate()
                        return try self.authorization.commit(request, lease: lease) {
                            try LocalAPIIO.writeNonblockingChunk(socketDescriptor, frame: frame, offset: offset)
                        }
                    }
                }
            }
        }
    }

}

extension LocalAPIServer {
    private func reserveCapture(watch: Bool) -> Bool {
        lock.withLock {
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
    }

    private func captureOnMain<Value: Sendable>(
        _ socketDescriptor: Int32, deadline: ContinuousClock.Instant, watch: Bool = false,
        capture: @escaping @MainActor @Sendable () async throws -> Value
    ) throws -> Value {
        let peerFD = dup(socketDescriptor)
        guard peerFD >= 0 else { throw LocalAPIError.transportFailure }
        guard fcntl(peerFD, F_SETFD, FD_CLOEXEC) == 0 else {
            close(peerFD)
            throw LocalAPIError.transportFailure
        }
        guard reserveCapture(watch: watch) else {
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
