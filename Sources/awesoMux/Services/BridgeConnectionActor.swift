import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Dispatch
import Foundation

actor BridgeConnectionActor {
    enum ConnectionError: Error, Equatable {
        case socketCreationFailed
        case socketConfigurationFailed
        case bindFailed
        case insecureSocket
        case listenFailed
        case writeFailed
    }

    struct ConnectionID: Sendable, Hashable {
        fileprivate let rawValue = UUID()
    }

    struct Generation: Sendable, Equatable, Hashable {
        fileprivate let rawValue: UInt64
    }

    enum Lane: Sendable, Equatable, Hashable {
        case legacy
        case browser
    }

    /// Test-only generation minter. Production generations are stamped solely by
    /// this actor's promotion counter (`promoteToActive`/`acceptReadyConnections`),
    /// and the `rawValue` stays `fileprivate` so a peer can never forge one. The
    /// `BridgePermissionCoordinator` tests, however, must feed distinct
    /// generations — decision routing, session-grant keying, and generation-bump
    /// eviction all hinge on generation identity — without standing up a live
    /// socket. This same-file, `internal` seam is the only way to synthesize one;
    /// `@testable import awesoMux` reaches `internal`, the public surface stays
    /// forge-proof. `#if DEBUG` so a generation minter is never compiled into a
    /// release build (swift test runs debug, so tests keep it).
    #if DEBUG
        static func makeGenerationForTesting(_ rawValue: UInt64) -> Generation {
            Generation(rawValue: rawValue)
        }
    #endif

    struct FrameDelivery: Sendable, Equatable {
        let connection: ConnectionID
        let generation: Generation
        let frame: BridgeFrameReader.Frame
    }

    struct Promotion: Sendable, Equatable {
        let generation: Generation
        let replacedConnection: ConnectionID?
    }

    enum LanePromotion: Sendable, Equatable {
        case promoted(Promotion)
        case busy
    }

    typealias ConnectionLostHandler = @Sendable (ConnectionID, Generation) async -> Void
    typealias BrowserConnectionLostHandler = @Sendable (Generation) async -> Void

    nonisolated let socketPath: String
    nonisolated let frames: AsyncStream<FrameDelivery>

    private let directory: BridgeListenerDirectory
    private let expectedToken: String
    private let expectedSession: String
    private let helloDeadline: TimeInterval
    private let frameContinuation: AsyncStream<FrameDelivery>.Continuation
    private var listenerFD: Int32
    private var listenerSource: DispatchSourceRead?
    private var connections: [ConnectionID: ConnectionState] = [:]
    private var activeConnections: [Lane: ConnectionID] = [:]
    private var connectionLostHandler: ConnectionLostHandler?
    private var browserConnectionLostHandler: BrowserConnectionLostHandler?

    /// Reused across every `readReadyConnection` call. Actor isolation
    /// serializes reads, so one shared 8 KiB scratch buffer is safe and
    /// avoids reallocating it on each read-ready event.
    private var readBuffer = [UInt8](repeating: 0, count: 8 * 1024)
    private var nextGeneration: UInt64 = 0
    private var isShutdown = false

    init(
        expectedToken: String,
        expectedSession: String,
        helloDeadline: TimeInterval = BridgeTunables.helloDeadline,
        socketName: String = "bridge.sock"
    ) throws {
        let directory = try BridgeListenerDirectory.create(socketName: socketName)
        // Bound valid-frame delivery too: line caps cannot stop an authenticated
        // helper from flooding the MainActor consumer. Preserve queued order;
        // `deliver` closes the connection when yielding drops a frame.
        let stream = AsyncStream.makeStream(
            of: FrameDelivery.self,
            bufferingPolicy: .bufferingOldest(BridgeTunables.frameQueueCap)
        )
        let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else {
            Self.remove(directory)
            throw ConnectionError.socketCreationFailed
        }

        do {
            try Self.configureCloseOnExecAndNonblocking(socketDescriptor)
            try Self.bind(socketDescriptor, to: directory.socketPath)
            guard BridgeListenerDirectory.isSecureDirectory(at: directory.directoryPath),
                chmod(directory.socketPath, 0o600) == 0,
                Self.isOwnerOnlySocket(at: directory.socketPath)
            else {
                throw ConnectionError.insecureSocket
            }
            guard Darwin.listen(socketDescriptor, 4) == 0 else { throw ConnectionError.listenFailed }
        } catch {
            Darwin.close(socketDescriptor)
            Self.remove(directory)
            throw error
        }

        self.directory = directory
        socketPath = directory.socketPath
        self.expectedToken = expectedToken
        self.expectedSession = expectedSession
        self.helloDeadline = helloDeadline
        frames = stream.stream
        frameContinuation = stream.continuation
        listenerFD = socketDescriptor
    }

    deinit {
        if let listenerSource {
            listenerSource.cancel()
        } else if listenerFD >= 0 {
            Darwin.close(listenerFD)
        }
        for state in connections.values {
            state.readSource.cancel()
            state.helloDeadlineTask?.cancel()
            state.partialDeadlineTask?.cancel()
            state.browserDeadlineSource?.cancel()
        }
        Self.remove(directory)
        frameContinuation.finish()
    }

    func start() {
        guard !isShutdown, listenerSource == nil else { return }
        // Dispatch sources report readiness only; their handlers hop back into
        // this actor, which performs every accept/read/close itself. Keeping the
        // fds nonblocking means a stale readiness notification cannot pin the
        // actor while another connection needs its deadline or replacement.
        let source = DispatchSource.makeReadSource(fileDescriptor: listenerFD, queue: .global())
        source.setEventHandler { [weak self] in
            Task { await self?.acceptReadyConnections() }
        }
        let socketDescriptor = listenerFD
        source.setCancelHandler {
            Darwin.close(socketDescriptor)
        }
        listenerSource = source
        source.activate()
    }

    func setConnectionLostHandler(_ handler: @escaping ConnectionLostHandler) {
        connectionLostHandler = handler
    }

    func setBrowserConnectionLostHandler(_ handler: @escaping BrowserConnectionLostHandler) {
        browserConnectionLostHandler = handler
    }

    func promoteToActive(_ connection: ConnectionID) -> Promotion? {
        guard case .promoted(let promotion) = promoteToActive(connection, lane: .legacy) else {
            return nil
        }
        return promotion
    }

    func promoteToActive(_ connection: ConnectionID, lane: Lane) -> LanePromotion? {
        guard var state = connections[connection] else { return nil }
        if activeConnections[lane] == connection {
            return .promoted(Promotion(generation: state.generation, replacedConnection: nil))
        }
        if lane == .browser, activeConnections[.browser] != nil {
            return .busy
        }

        guard nextGeneration < UInt64.max else {
            _ = closeConnection(connection)
            return nil
        }
        let replaced = activeConnections[lane]
        activeConnections[lane] = connection
        nextGeneration += 1
        state.generation = Generation(rawValue: nextGeneration)
        state.helloDeadlineTask?.cancel()
        state.helloDeadlineTask = nil
        state.lane = lane
        if lane == .browser {
            let timeout = DispatchSource.makeTimerSource(queue: .global())
            timeout.schedule(deadline: .now() + helloDeadline)
            timeout.setEventHandler { [weak self] in
                Task { await self?.expireBrowserConnection(connection) }
            }
            state.browserDeadlineSource = timeout
            timeout.activate()
        }
        connections[connection] = state
        if let replaced, replaced != connection {
            _ = closeConnection(replaced)
        }
        return .promoted(Promotion(generation: state.generation, replacedConnection: replaced))
    }

    /// Handshake nacks may target the still-valid candidate generation;
    /// acknowledgements are emitted only after promotion made that generation active.
    func send(_ handshake: BridgeHandshake, generation: Generation) async -> Bool {
        let destination: ConnectionID?
        switch handshake {
        case .helloNack, .helloBusy:
            destination = connections.first { $0.value.generation == generation }?.key
        case .helloAck:
            destination = activeState(matching: generation)?.0
        case .hello:
            destination = nil
        }
        guard let destination,
            let line = try? handshake.encodedLine()
        else { return false }
        return await write(line, to: destination)
    }

    func send(_ envelope: BridgeEnvelope, generation: Generation) async -> Bool {
        let lane: Lane
        switch envelope.message {
        case .permissionDecision:
            lane = .legacy
        case .browserOpenResult:
            lane = .browser
        default:
            return false
        }
        guard let destination = activeState(matching: generation, lane: lane),
            let line = try? envelope.encodedLine()
        else {
            return false
        }
        if lane == .browser {
            guard !destination.1.browserReplyClaimed else { return false }
            var state = destination.1
            state.browserReplyClaimed = true
            connections[destination.0] = state
        }
        let sent = await write(line, to: destination.0)
        if lane == .browser {
            await closeUnexpectedConnection(destination.0)
        }
        return sent
    }

    func isActive(_ generation: Generation, lane: Lane) -> Bool {
        activeState(matching: generation, lane: lane) != nil
    }

    func close(_ connection: ConnectionID) async {
        await closeUnexpectedConnection(connection)
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        if let listenerSource {
            listenerSource.cancel()
        } else if listenerFD >= 0 {
            Darwin.close(listenerFD)
        }
        listenerSource = nil
        listenerFD = -1
        let connectionIDs = Array(connections.keys)
        for connection in connectionIDs { _ = closeConnection(connection) }
        Self.remove(directory)
        frameContinuation.finish()
    }
}

extension BridgeConnectionActor {
    private func acceptReadyConnections() {
        guard !isShutdown else { return }
        while true {
            let socketDescriptor = Darwin.accept(listenerFD, nil, nil)
            if socketDescriptor < 0 {
                if errno == EINTR { continue }
                return
            }

            if connections.values.count(where: { $0.lane == nil }) >= 2 {
                Darwin.close(socketDescriptor)
                continue
            }

            do {
                try Self.configureConnection(socketDescriptor)
            } catch {
                Darwin.close(socketDescriptor)
                continue
            }

            guard nextGeneration < UInt64.max else {
                Darwin.close(socketDescriptor)
                continue
            }
            nextGeneration += 1
            let id = ConnectionID()
            let source = DispatchSource.makeReadSource(fileDescriptor: socketDescriptor, queue: .global())
            var state = ConnectionState(
                socketDescriptor: socketDescriptor, generation: Generation(rawValue: nextGeneration), readSource: source)
            connections[id] = state
            source.setEventHandler { [weak self] in
                Task { await self?.readReadyConnection(id) }
            }
            source.setCancelHandler {
                Darwin.close(socketDescriptor)
            }
            source.activate()
            state.helloDeadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(self?.helloDeadline ?? 0))
                guard !Task.isCancelled else { return }
                await self?.expireHello(for: id)
            }
            connections[id] = state
        }
    }

    private func readReadyConnection(_ id: ConnectionID) async {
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
            switch frame {
            case .handshake(.hello):
                guard !state.hasHello else {
                    await closeUnexpectedConnection(id)
                    return
                }
                state.hasHello = true
                guard deliver(frame, id: id, generation: state.generation) else {
                    await closeUnexpectedConnection(id)
                    return
                }
            case .handshake:
                await closeUnexpectedConnection(id)
                return
            case .envelope(let envelope):
                guard state.hasHello else {
                    await closeUnexpectedConnection(id)
                    return
                }
                guard let lane = state.lane,
                    activeConnections[lane] == id,
                    Self.isAllowedInbound(envelope.message, lane: lane)
                else { continue }
                if lane == .browser {
                    guard !state.browserRequestDelivered else {
                        await closeUnexpectedConnection(id)
                        return
                    }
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
                guard deliver(frame, id: id, generation: state.generation) else {
                    await closeUnexpectedConnection(id)
                    return
                }
            }
        }
        connections[id] = state

        if case .close = result.action { await closeUnexpectedConnection(id) }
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
            try? await Task.sleep(for: .seconds(max(0, remaining) + 0.001))
            guard !Task.isCancelled else { return }
            await self?.checkPartialDeadline(for: id)
        }
    }

    private func checkPartialDeadline(for id: ConnectionID) async {
        guard connections[id]?.tail.startedAt != nil else { return }
        await consume(Data(), for: id)
    }

    private func expireHello(for id: ConnectionID) {
        guard connections[id]?.lane == nil else { return }
        _ = closeConnection(id)
    }

    private func expireBrowserConnection(_ id: ConnectionID) async {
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
    private func activeState(matching generation: Generation) -> (ConnectionID, ConnectionState)? {
        for lane in [Lane.legacy, .browser] {
            if let state = activeState(matching: generation, lane: lane) { return state }
        }
        return nil
    }

    private func activeState(matching generation: Generation, lane: Lane) -> (ConnectionID, ConnectionState)? {
        guard let activeConnection = activeConnections[lane],
            let state = connections[activeConnection],
            state.generation == generation
        else {
            return nil
        }
        return (activeConnection, state)
    }

    private func write(_ line: String, to id: ConnectionID) async -> Bool {
        let deadline = ContinuousClock.now.advanced(
            by: .seconds(BridgeTunables.outboundWriteDeadline)
        )
        while connections[id]?.isWriting == true {
            try? await Task.sleep(for: .milliseconds(1))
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

        var bytes = Array(line.utf8)
        bytes.append(0x0A)
        var offset = 0
        var retryDelay: Duration = .milliseconds(1)
        while offset < bytes.count {
            guard !Task.isCancelled,
                let current = connections[id],
                current.socketDescriptor == state.socketDescriptor
            else {
                return false
            }

            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(state.socketDescriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                // Yield actor isolation so deadlines, replacement, and shutdown
                // stay live while a peer applies socket backpressure.
                try? await Task.sleep(for: retryDelay)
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
    private func closeConnection(_ id: ConnectionID) -> (Generation, Lane?)? {
        guard let state = connections.removeValue(forKey: id) else { return nil }
        let activeLane = state.lane.flatMap { activeConnections[$0] == id ? $0 : nil }
        if let activeLane { activeConnections[activeLane] = nil }
        state.helloDeadlineTask?.cancel()
        state.partialDeadlineTask?.cancel()
        state.browserDeadlineSource?.cancel()
        state.readSource.cancel()
        return (state.generation, activeLane)
    }

    private func closeUnexpectedConnection(_ id: ConnectionID) async {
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

    private static func configureCloseOnExecAndNonblocking(_ socketDescriptor: Int32) throws {
        guard fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw ConnectionError.socketConfigurationFailed
        }
        let flags = fcntl(socketDescriptor, F_GETFL)
        guard flags >= 0, fcntl(socketDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw ConnectionError.socketConfigurationFailed
        }
    }

    private static func configureConnection(_ socketDescriptor: Int32) throws {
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

    private static func bind(_ socketDescriptor: Int32, to path: String) throws {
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

    private static func isOwnerOnlySocket(at path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0
            && status.st_uid == geteuid()
            && status.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
            && status.st_mode & 0o077 == 0
    }

    private static func remove(_ directory: BridgeListenerDirectory) {
        _ = Darwin.unlink(directory.socketPath)
        _ = Darwin.rmdir(directory.directoryPath)
    }

    private struct ConnectionState: Sendable {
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

    private struct BrowserRequestContext: Sendable {
        let generation: Generation
        let id: String
        let token: String
        let session: String
        let deadline: Date
    }
}
