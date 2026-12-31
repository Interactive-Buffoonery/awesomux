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

    let directory: BridgeListenerDirectory
    let expectedToken: String
    let expectedSession: String
    private let helloDeadline: TimeInterval
    let frameContinuation: AsyncStream<FrameDelivery>.Continuation
    private var listenerFD: Int32
    private var listenerSource: DispatchSourceRead?
    var connections: [ConnectionID: ConnectionState] = [:]
    var activeConnections: [Lane: ConnectionID] = [:]
    var connectionLostHandler: ConnectionLostHandler?
    var browserConnectionLostHandler: BrowserConnectionLostHandler?

    /// Reused across every `readReadyConnection` call. Actor isolation
    /// serializes reads, so one shared 8 KiB scratch buffer is safe and
    /// avoids reallocating it on each read-ready event.
    var readBuffer = [UInt8](repeating: 0, count: 8 * 1024)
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

}
