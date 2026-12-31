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
    @ObservationIgnored let core = LocalPermissionDecisionCore()
    @ObservationIgnored private let runtimeID = UUID()
    @ObservationIgnored let directoryScanCompleted: (LocalPermissionTarget) -> Void
    @ObservationIgnored var endpoints: [UUID: LocalPermissionEndpoint] = [:]
    @ObservationIgnored private var endpointFiles: [UUID: URL] = [:]
    @ObservationIgnored private var eventFiles: [UUID: URL] = [:]
    @ObservationIgnored private var installedAt: [UUID: Date] = [:]
    @ObservationIgnored var clients: [Int32: Client] = [:]
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored var directory: BridgeListenerDirectory?
    @ObservationIgnored var listener: Int32 = -1
    @ObservationIgnored var fileRequests: Set<UUID> = []
    @ObservationIgnored private var displayedAt: [UUID: Date] = [:]
    @ObservationIgnored var directoryWatches: [UUID: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored var dirtyDirectories: Set<UUID> = []
    @ObservationIgnored var scanTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastBackstop = Date.distantPast
    @ObservationIgnored var publishedDecisions: [UUID: LocalPermissionState] = [:]
    struct PublicationAttempt {
        let state: LocalPermissionState
        let count: Int
        let last: Date
    }

    @ObservationIgnored var publicationAttempts: [UUID: PublicationAttempt] = [:]
    @ObservationIgnored let announcement: (String) -> Void
    @ObservationIgnored var presentationContexts: [UUID: (LocalPermissionTarget) -> LocalPermissionPresentation.Context?] = [:]
    @ObservationIgnored var invocationNumbers: [UUID: Int] = [:]
    @ObservationIgnored private var nextInvocationNumber = 1
    @ObservationIgnored private var announcedStates: [UUID: LocalPermissionState] = [:]

    struct Client {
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

    func verified(_ request: LocalPermissionRequest) -> Bool {
        endpoints[request.target.paneID]?.target == request.target
            && core.admit(request, now: Date(), helperAlive: LocalPermissionFiles.helperAlive(request))
    }

    func pump() {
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
        serviceRequests()
        for socketDescriptor in Array(clients.keys) { deliver(socketDescriptor) }
        publish()
    }
}

extension LocalPermissionCoordinator {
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
