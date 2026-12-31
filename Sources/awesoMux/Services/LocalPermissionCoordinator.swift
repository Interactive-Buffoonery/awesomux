import AwesoMuxCore
import Darwin
import Foundation
import Observation
import UnicodeHygiene

@MainActor
enum LocalPermissionPresentation {
    struct Context {
        let workspaceName: String
        let panePosition: Int?
        let tabTitle: String?

        init?(workspaceName: String, panePosition: Int?, tabTitle: String? = nil) {
            let name = UnicodeHygiene.sanitize(workspaceName, maxLength: 80, stripInvisibleRoutingScalars: true)
            let title = tabTitle.map { UnicodeHygiene.sanitize($0, maxLength: 80, stripInvisibleRoutingScalars: true) }
            guard !name.isEmpty, (panePosition ?? 0) > 0 || title?.isEmpty == false else { return nil }
            self.workspaceName = name
            self.panePosition = panePosition
            self.tabTitle = title
        }
    }

    static func isEligible(executionPlan: PaneExecutionPlan, compactTerminalKind: CompactTerminalKind?) -> Bool {
        executionPlan.remoteTarget == nil && compactTerminalKind == nil
    }

    static func context(for target: LocalPermissionTarget, in store: SessionStore) -> Context? {
        guard let session = store.session(id: target.workspaceID),
            let pane = session.layout.pane(id: target.paneID),
            isEligible(executionPlan: pane.executionPlan, compactTerminalKind: store.compactTerminalKind),
            let name = store.sidebarResolvedTitle(for: session.id)
        else { return nil }
        if let number = session.layout.visiblePaneNumber(for: target.paneID) {
            return Context(workspaceName: name, panePosition: number)
        }
        return Context(
            workspaceName: name, panePosition: nil,
            tabTitle: PaneTitleBarView.displayTitle(title: pane.title, workingDirectory: pane.workingDirectory)
        )
    }
}

/// ADR-0028 local routing lane. It borrows the command bridge's secure socket
/// directory, but never enters its remote legacy connection/policy lane.
@MainActor @Observable
final class LocalPermissionCoordinator {
    struct Card: Equatable {
        let request: LocalPermissionRequest
        let outcome: LocalPermissionOutcome
    }
    private(set) var queuedCounts: [UUID: Int] = [:]
    private(set) var cards: [UUID: Card] = [:]
    private(set) var focusRequest: (paneID: UUID, token: UUID)?
    @ObservationIgnored private let core = LocalPermissionDecisionCore()
    @ObservationIgnored private let runtimeID = UUID()
    @ObservationIgnored private let directoryScanCompleted: (LocalPermissionTarget) -> Void
    @ObservationIgnored private var endpoints: [UUID: LocalPermissionEndpoint] = [:]
    @ObservationIgnored private var endpointFiles: [UUID: URL] = [:]
    @ObservationIgnored private var eventFiles: [UUID: URL] = [:]
    @ObservationIgnored private var installedAt: [UUID: Date] = [:]
    @ObservationIgnored private var clients: [Int32: Client] = [:]
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var directory: BridgeListenerDirectory?
    @ObservationIgnored private var listener: Int32 = -1
    @ObservationIgnored private var fileRequests: Set<UUID> = []
    @ObservationIgnored private var displayedAt: [UUID: Date] = [:]
    @ObservationIgnored private var directoryWatches: [UUID: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored private var dirtyDirectories: Set<UUID> = []
    @ObservationIgnored private var scanTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastBackstop = Date.distantPast
    @ObservationIgnored private var publishedDecisions: [UUID: LocalPermissionState] = [:]
    private struct PublicationAttempt {
        let state: LocalPermissionState
        let count: Int
        let last: Date
    }

    @ObservationIgnored private var publicationAttempts: [UUID: PublicationAttempt] = [:]
    @ObservationIgnored private let announcement: (String) -> Void
    @ObservationIgnored private var presentationContexts: [UUID: (LocalPermissionTarget) -> LocalPermissionPresentation.Context?] = [:]
    @ObservationIgnored private var invocationNumbers: [UUID: Int] = [:]
    @ObservationIgnored private var nextInvocationNumber = 1
    @ObservationIgnored private var announcedStates: [UUID: LocalPermissionState] = [:]

    private struct Client {
        var bytes = Data()
        var request: LocalPermissionRequest?
        var sent = false
        let connectedAt = Date()
    }

    init(
        directoryScanCompleted: @escaping (LocalPermissionTarget) -> Void = { _ in },
        announcement: @escaping (String) -> Void = { TerminalAccessibilityAnnouncer.announce($0) }
    ) {
        self.directoryScanCompleted = directoryScanCompleted
        self.announcement = announcement
        if let directory = try? BridgeListenerDirectory.create(socketName: "local-permission.sock"),
            var address = LocalPermissionFiles.address(directory.socketPath)
        {
            let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            if socketDescriptor >= 0 {
                let result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if result == 0, chmod(directory.socketPath, 0o600) == 0,
                    Darwin.listen(socketDescriptor, 16) == 0, fcntl(socketDescriptor, F_SETFL, O_NONBLOCK) == 0,
                    fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC) == 0
                {
                    self.directory = directory
                    listener = socketDescriptor
                } else {
                    close(socketDescriptor)
                }
            }
            if self.directory == nil {
                unlink(directory.socketPath)
                rmdir(directory.directoryPath)
            }
        }
    }

    isolated deinit {
        timer?.cancel()
        for source in directoryWatches.values { source.cancel() }
        for task in scanTasks.values { task.cancel() }
        for socketDescriptor in clients.keys { close(socketDescriptor) }
        if listener >= 0 { close(listener) }
        if let directory { unlink(directory.socketPath); rmdir(directory.directoryPath) }
        for file in endpointFiles.values { unlink(file.path) }
        for endpoint in endpoints.values { try? FileManager.default.removeItem(atPath: endpoint.directory) }
    }

    func install(
        workspaceID: UUID, paneID: UUID, eventFile: URL,
        presentationContext: @escaping (LocalPermissionTarget) -> LocalPermissionPresentation.Context? = { _ in nil }
    ) -> LocalPermissionEndpoint? {
        retire(paneID: paneID)
        let target = LocalPermissionTarget(runtimeID: runtimeID, workspaceID: workspaceID, paneID: paneID, version: UUID())
        let path = eventFile.deletingLastPathComponent().appendingPathComponent("permissions-\(target.version.uuidString)").path
        guard mkdir(path, 0o700) == 0 else { return nil }
        let endpoint = LocalPermissionEndpoint(target: target, directory: path, socket: directory?.socketPath)
        // The stable descriptor path reaches already-running daemon shells.
        // Each fresh helper reads the current target; an in-flight helper keeps
        // its original snapshot and cannot migrate authority across restarts.
        let descriptor = LocalPermissionEndpoint.environmentFile(for: eventFile)
        unlink(descriptor.path)
        guard LocalPermissionFiles.write(endpoint, at: descriptor) else {
            try? FileManager.default.removeItem(atPath: path)
            return nil
        }
        endpointFiles[paneID] = descriptor
        eventFiles[paneID] = eventFile
        endpoints[paneID] = endpoint
        presentationContexts[paneID] = presentationContext
        installedAt[paneID] = Date()
        core.install(target)
        watchDirectory(endpoint)
        dirtyDirectories.insert(paneID)
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.pump() }
            }
            timer = source
            source.resume()
        }
        return endpoint
    }

    /// A surviving shell reads this same descriptor for each new invocation.
    /// Its event stream stays installed; only permission authority is renewed.
    func move(paneID: UUID, to workspaceID: UUID) {
        guard let endpoint = endpoints[paneID], endpoint.target.workspaceID != workspaceID,
            let eventFile = eventFiles[paneID], let presentationContext = presentationContexts[paneID]
        else { return }
        _ = install(workspaceID: workspaceID, paneID: paneID, eventFile: eventFile, presentationContext: presentationContext)
    }

    func retire(paneID: UUID) {
        guard let endpoint = endpoints.removeValue(forKey: paneID) else { return }
        directoryWatches.removeValue(forKey: paneID)?.cancel()
        scanTasks.removeValue(forKey: paneID)?.cancel()
        dirtyDirectories.remove(paneID)
        core.retire(endpoint.target)
        presentationContexts.removeValue(forKey: paneID)
        if let file = endpointFiles.removeValue(forKey: paneID) { unlink(file.path) }
        installedAt.removeValue(forKey: paneID)
        eventFiles.removeValue(forKey: paneID)
        for (socketDescriptor, client) in clients where client.request?.target == endpoint.target { disconnect(socketDescriptor) }
        try? FileManager.default.removeItem(atPath: endpoint.directory)
        cards.removeValue(forKey: paneID)
        queuedCounts.removeValue(forKey: paneID)
        if endpoints.isEmpty { timer?.cancel(); timer = nil }
    }

    func retireAll() { for pane in Array(endpoints.keys) { retire(paneID: pane) } }

    func observe(_ event: AgentRuntimeEvent, paneID: UUID) {
        guard event.source == .claudeCode, let endpoint = endpoints[paneID],
            let timestamp = event.timestamp, timestamp >= (installedAt[paneID] ?? .distantFuture),
            timestamp <= Date().addingTimeInterval(5),
            let session = event.providerSessionID
        else { return }
        if event.phase == .sessionStart {
            core.observeSession(session, target: endpoint.target, at: timestamp)
            // Session evidence can make an unchanged rejected fallback eligible.
            // Re-admission still checks the original identity, expiry and fences.
            dirtyDirectories.insert(paneID)
        }
        // Session lifecycle/progress is conservative invalidation, never proof of
        // provider completion. Tool progress additionally needs an exact native
        // ID; Claude PermissionRequest normally omits tool_use_id. Attention
        // heuristics, terminal text and silence never cancel or create authority.
        if event.phase == .sessionEnd || event.phase == .promptSubmit || event.phase == .stop {
            core.observeProgress(session: session, target: endpoint.target, at: timestamp)
        } else if event.phase == .toolEnd, let toolID = event.eventID {
            core.observeProgress(session: session, target: endpoint.target, at: timestamp, toolUseID: toolID)
        }
        publish()
    }

    func requestFocus(paneID: UUID) {
        guard cards[paneID]?.outcome.state == .pending else { return }
        focusRequest = (paneID, UUID())
    }

    func decide(_ identity: LocalPermissionIdentity, choice: LocalPermissionChoice) {
        guard let card = cards[identity.target.paneID], card.request.identity == identity,
            Date().timeIntervalSince(displayedAt[identity.invocationID] ?? .distantFuture) >= 0.35
        else { return }
        _ = core.commit(identity, choice: choice, now: Date(), helperAlive: LocalPermissionFiles.helperAlive(card.request))
        publish()  // Preserve the recorded transition before delivery can coalesce it.
        pump()
    }

    private func verified(_ request: LocalPermissionRequest) -> Bool {
        endpoints[request.target.paneID]?.target == request.target
            && core.admit(request, now: Date(), helperAlive: LocalPermissionFiles.helperAlive(request))
    }

    private func pump() {
        core.sweep(now: Date())
        acceptClients()
        for socketDescriptor in Array(clients.keys) { readClient(socketDescriptor) }
        if Date().timeIntervalSince(lastBackstop) >= 5 {
            lastBackstop = Date()
            for paneID in endpoints.keys where directoryWatches[paneID] == nil {
                dirtyDirectories.insert(paneID)
            }
        }
        for paneID in Array(dirtyDirectories) where scanTasks.count < 4 && scanTasks[paneID] == nil {
            if let endpoint = endpoints[paneID] { scheduleScan(endpoint) }
        }
        for request in core.requests {
            let identity = request.identity
            guard let endpoint = endpoints[request.target.paneID], endpoint.target == request.target else { continue }
            guard let state = core.outcome(identity)?.state else { continue }
            let active = state == .pending || state == .recorded || state == .delivering
            let usesFiles = fileRequests.contains(request.invocationID)
            if active {
                if usesFiles {
                    // A helper may exit immediately after its successful stdout/ACK.
                    // Consume that receipt before considering exit or removed req.
                    if let ack = LocalPermissionFiles.read(
                        LocalPermissionIdentity.self, at: endpoint.file("ack", id: request.invocationID)),
                        ack == identity
                    {
                        core.acknowledge(identity)
                    }
                    // A receipt closes active servicing immediately.
                    if core.outcome(identity)?.state != .delivered {
                        let alive = LocalPermissionFiles.helperAlive(request)
                        let reqURL = endpoint.file("req", id: request.invocationID)
                        if !alive || LocalPermissionFiles.read(LocalPermissionRequest.self, at: reqURL) == nil {
                            core.cancel(identity)
                        }
                        if core.outcome(identity)?.state == .recorded {
                            _ = core.claimDelivery(identity, now: Date(), helperAlive: alive)
                        }
                    }
                } else if !LocalPermissionFiles.helperAlive(request) {
                    core.cancel(identity)
                }
            }
            // Retained outcomes do not service receipts or liveness. Publication
            // has its own bounded retry budget even after a terminal transition.
            if usesFiles, let outcome = core.outcome(identity), outcome.state != .pending && outcome.state != .recorded {
                publishDecision(outcome, endpoint: endpoint)
            }
        }
        for socketDescriptor in Array(clients.keys) { deliver(socketDescriptor) }
        publish()
    }
}

extension LocalPermissionCoordinator {
    private func acceptClients() {
        guard listener >= 0 else { return }
        for _ in 0..<16 {
            let socketDescriptor = accept(listener, nil, nil)
            guard socketDescriptor >= 0 else { break }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard clients.count < 32, getpeereid(socketDescriptor, &uid, &gid) == 0, uid == geteuid(),
                fcntl(socketDescriptor, F_SETFL, O_NONBLOCK) == 0,
                fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC) == 0
            else { close(socketDescriptor); continue }
            var noSignal: Int32 = 1
            _ = setsockopt(socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            clients[socketDescriptor] = Client()
        }
    }

    private func readClient(_ socketDescriptor: Int32) {
        guard var client = clients[socketDescriptor] else { return }
        if Date().timeIntervalSince(client.connectedAt) > (client.request == nil ? 2 : 125) { disconnect(socketDescriptor); return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = recv(socketDescriptor, &bytes, bytes.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
        guard count > 0 else { disconnect(socketDescriptor); return }
        client.bytes.append(contentsOf: bytes.prefix(count))
        guard client.bytes.count <= LocalPermissionFiles.maximumBytes else { disconnect(socketDescriptor); return }
        if let newline = client.bytes.firstIndex(of: 10) {
            let line = Data(client.bytes[..<newline])
            client.bytes.removeSubrange(...newline)
            if let request = client.request {
                guard client.sent,
                    let ack = try? JSONDecoder().decode(LocalPermissionIdentity.self, from: line), ack == request.identity
                else {
                    disconnect(socketDescriptor); return
                }
                core.acknowledge(ack)
                clients[socketDescriptor] = client
                disconnect(socketDescriptor)
                return
            }
            guard let request = try? JSONDecoder().decode(LocalPermissionRequest.self, from: line), verified(request) else {
                disconnect(socketDescriptor); return
            }
            client.request = request
        }
        clients[socketDescriptor] = client
    }

    private func deliver(_ socketDescriptor: Int32) {
        guard var client = clients[socketDescriptor], !client.sent, let request = client.request else { return }
        let identity = request.identity
        if core.outcome(identity)?.state == .recorded {
            _ = core.claimDelivery(identity, now: Date(), helperAlive: LocalPermissionFiles.helperAlive(request))
        }
        guard let outcome = core.outcome(identity), outcome.state != .pending else { return }
        // A second connection or fallback cannot retrieve an answer after the
        // first transport claimed it. Only the claiming fd may write it below.
        if outcome.state == .delivering {
            guard !clients.contains(where: { $0.key != socketDescriptor && $0.value.request?.identity == identity && $0.value.sent }),
                !fileRequests.contains(request.invocationID)
            else { return }
        }
        guard let wire = deliveryOutcome(outcome), var data = try? JSONEncoder().encode(wire) else { return }
        data.append(10)
        let count = data.withUnsafeBytes { Darwin.send(socketDescriptor, $0.baseAddress, $0.count, 0) }
        guard count == data.count else { core.deliveryLost(identity); disconnect(socketDescriptor); return }
        client.sent = true
        clients[socketDescriptor] = client
    }

    private func disconnect(_ socketDescriptor: Int32) {
        if let client = clients.removeValue(forKey: socketDescriptor), client.sent, let request = client.request {
            core.deliveryLost(request.identity)
        }
        close(socketDescriptor)
    }

    private func watchDirectory(_ endpoint: LocalPermissionEndpoint) {
        let directoryDescriptor = open(endpoint.directory, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { return }
        guard BridgeListenerDirectory.isSecureDirectory(at: endpoint.directory) else { close(directoryDescriptor); return }
        let paneID = endpoint.target.paneID
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: directoryDescriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setCancelHandler { close(directoryDescriptor) }
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source, self.endpoints[paneID]?.target == endpoint.target,
                    self.directoryWatches[paneID] === source
                else { return }
                self.dirtyDirectories.insert(paneID)
                if source.data.contains(.delete) || source.data.contains(.rename) {
                    self.directoryWatches.removeValue(forKey: paneID)?.cancel()
                }
            }
        }
        directoryWatches[paneID] = source
        source.resume()
    }

    private func scheduleScan(_ endpoint: LocalPermissionEndpoint) {
        let paneID = endpoint.target.paneID
        dirtyDirectories.remove(paneID)
        scanTasks[paneID] = Task { [weak self] in
            let files = await Task.detached(priority: .utility) {
                (try? FileManager.default.contentsOfDirectory(atPath: endpoint.directory)) ?? []
            }.value
            guard !Task.isCancelled, let self, self.endpoints[paneID]?.target == endpoint.target else { return }
            self.scanTasks.removeValue(forKey: paneID)
            let retainedIDs = Set(self.core.requests.map(\.invocationID))
            for name in files.filter({ $0.hasPrefix("dec-") || $0.hasPrefix("ack-") }).prefix(512) {
                let rawID = String(name.dropFirst(4).dropLast(5))
                if let id = UUID(uuidString: rawID), !retainedIDs.contains(id) {
                    unlink(URL(fileURLWithPath: endpoint.directory).appendingPathComponent(name).path)
                }
            }
            for name in files.filter({ $0.hasPrefix("req-") && $0.hasSuffix(".json") }).prefix(128) {
                let url = URL(fileURLWithPath: endpoint.directory).appendingPathComponent(name)
                guard let request = LocalPermissionFiles.read(LocalPermissionRequest.self, at: url),
                    name == "req-\(request.invocationID.uuidString).json", request.target == endpoint.target,
                    self.verified(request)
                else { continue }
                self.fileRequests.insert(request.invocationID)
            }
            self.directoryScanCompleted(endpoint.target)
            self.pump()
        }
    }

    private func publishDecision(_ outcome: LocalPermissionOutcome, endpoint: LocalPermissionEndpoint) {
        let id = outcome.identity.invocationID
        guard publishedDecisions[id] != outcome.state else { return }
        let prior = publicationAttempts[id]
        let attempt = prior?.state == outcome.state ? prior : nil
        guard (attempt?.count ?? 0) < 5, Date().timeIntervalSince(attempt?.last ?? .distantPast) >= 1 else { return }
        let file = endpoint.file("dec", id: id)
        if let existing = LocalPermissionFiles.read(LocalPermissionOutcome.self, at: file), existing.identity == outcome.identity,
            existing.state == outcome.state, existing.choice == (outcome.state == .delivering ? outcome.choice : nil)
        {
            publishedDecisions[id] = outcome.state
            return
        }
        // A terminal transition gets its own bounded publication attempts and
        // replaces an earlier escaped choice with the current choice-free state.
        publicationAttempts[id] = PublicationAttempt(state: outcome.state, count: (attempt?.count ?? 0) + 1, last: Date())
        guard let wire = deliveryOutcome(outcome) else { return }
        if LocalPermissionFiles.write(wire, at: file)
            || (wire.state != .delivering && LocalPermissionFiles.replaceWithTerminalOutcome(wire, at: file))
        {
            publishedDecisions[id] = wire.state
        } else if publicationAttempts[id]?.count == 5 {
            core.deliveryLost(outcome.identity)
        }
    }

    private func deliveryOutcome(_ outcome: LocalPermissionOutcome) -> LocalPermissionOutcome? {
        let target = outcome.identity.target
        guard endpoints[target.paneID]?.target == target, outcome.state != .pending, outcome.state != .recorded else {
            core.cancel(outcome.identity)
            return nil
        }
        if outcome.state == .delivering { return outcome }
        // A terminal outcome wakes the hook without delivering a choice.
        var terminal = outcome
        terminal.choice = nil
        return terminal
    }

    static func recordedMessage(_ outcome: LocalPermissionOutcome) -> String {
        return outcome.choice == .allow
            ? String(
                localized: "Allow once recorded on Mac",
                comment: "The Mac recorded a one-time allow; delivery to the hook is not yet confirmed.")
            : String(
                localized: "Deny once recorded on Mac",
                comment: "The Mac recorded a one-time deny; delivery to the hook is not yet confirmed.")
    }

    private func announce(_ outcome: LocalPermissionOutcome) {
        guard let context = presentationContexts[outcome.identity.target.paneID]?(outcome.identity.target),
            let invocationNumber = invocationNumbers[outcome.identity.invocationID]
        else { return }
        let message: String
        switch outcome.state {
        case .pending:
            message = String(
                localized: "Claude permission needed", comment: "A local Claude hook is waiting for a one-time permission decision.")
        case .recorded:
            message = Self.recordedMessage(outcome)
        case .delivered:
            message = String(
                localized: "Answer delivered to Claude hook. Tool execution is unconfirmed.",
                comment: "Permission announcement after hook acknowledgement; delivery does not confirm tool execution.")
        case .unknown:
            message = String(
                localized: "Permission delivery unknown",
                comment: "Delivery of the recorded decision is uncertain; do not retry or imply tool execution.")
        case .expired:
            message = String(
                localized: "Permission request expired",
                comment: "The local permission request expired; the hook falls through to the native prompt.")
        case .cancelled:
            message = String(
                localized: "Permission request cancelled",
                comment: "The local permission request was cancelled and cannot receive another decision.")
        case .delivering: return
        }
        if let number = context.panePosition {
            announcement(
                String(
                    localized: "\(context.workspaceName), pane \(number), request \(invocationNumber). \(message)",
                    comment: "Permission announcement: workspace, visible pane number, request number, decision or delivery state."
                ))
        } else if let title = context.tabTitle {
            announcement(
                String(
                    localized: "\(context.workspaceName), tab \(title), request \(invocationNumber). \(message)",
                    comment: "Permission announcement: workspace, hidden tab title, request number, decision or delivery state."
                ))
        }
    }

    private func publish() {
        var next: [UUID: Card] = [:]
        for request in core.requests.sorted(by: { $0.expiresAt > $1.expiresAt }) {
            guard endpoints[request.target.paneID]?.target == request.target,
                let outcome = core.outcome(request.identity)
            else { continue }
            // Keep the label stable even if another invocation arrives later.
            if invocationNumbers[request.invocationID] == nil {
                invocationNumbers[request.invocationID] = nextInvocationNumber
                nextInvocationNumber += 1
            }
            if announcedStates[request.invocationID] != outcome.state {
                announce(outcome)
                announcedStates[request.invocationID] = outcome.state
            }
            if outcome.state != .pending, next[request.target.paneID] == nil {
                next[request.target.paneID] = Card(request: request, outcome: outcome)
            }
        }
        var counts: [UUID: Int] = [:]
        // The oldest pending hook owns the card. An arrival never displaces it.
        for request in core.pendingRequests {
            let pane = request.target.paneID
            counts[pane, default: 0] += 1
            if next[pane]?.outcome.state != .pending, let outcome = core.outcome(request.identity) {
                next[pane] = Card(request: request, outcome: outcome)
            }
        }
        let queued = counts.mapValues { max(0, $0 - 1) }
        if queuedCounts != queued { queuedCounts = queued }
        for (pane, card) in next where cards[pane]?.request.identity != card.request.identity {
            displayedAt[card.request.invocationID] = Date()
        }
        if cards != next { cards = next }
        let retained = Set(core.requests.map(\.invocationID))
        fileRequests.formIntersection(retained)
        publishedDecisions = publishedDecisions.filter { retained.contains($0.key) }
        publicationAttempts = publicationAttempts.filter { retained.contains($0.key) }
        announcedStates = announcedStates.filter { retained.contains($0.key) }
        invocationNumbers = invocationNumbers.filter { retained.contains($0.key) }
        displayedAt = displayedAt.filter { retained.contains($0.key) }
    }
}
