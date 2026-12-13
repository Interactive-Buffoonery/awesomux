import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import Observation

extension DaemonRow {
    /// A title or directory can change while the same job is running.
    /// Keep the confirmation only while its target and consequences match.
    func matchesEndConfirmation(_ other: DaemonRow) -> Bool {
        id == other.id && pid == other.pid && daemonPID == other.daemonPID && createdEpoch == other.createdEpoch
            && lifecycle == other.lifecycle && activity == other.activity && clients == other.clients
            && pinned == other.pinned && isRemoteCarrier == other.isRemoteCarrier
    }
}

/// Owns the panel-open daemon poll, snapshot diffing → a11y announcements, and
/// the action surface (pin/unpin, reap, jump). Mirrors `DaemonGarbageCollector`'s
/// role for the launch sweep; all derivation is delegated to the pure
/// `DaemonStateResolver` / `SessionManagerSnapshotDiffer`.
@MainActor
@Observable
final class SessionManagerModel {
    enum ActivationResult: Equatable {
        case opened(sessionID: TerminalSession.ID, paneID: TerminalPane.ID)
        case restored(sessionID: TerminalSession.ID, paneID: TerminalPane.ID)
        case recovered(sessionID: TerminalSession.ID, paneID: TerminalPane.ID)
        case unavailable
        case changed
        case inventoryUnavailable
    }
    private(set) var rows: [DaemonRow] = []
    private(set) var activatingID: TerminalSessionID?
    private(set) var activationStatus: String?
    private(set) var pinStatus: String?
    private(set) var pinsReadable = true
    var hasRecoveryWarning = false
    @ObservationIgnored private var refreshGeneration = 0

    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let settings: AppSettingsStore
    @ObservationIgnored private let policy: DaemonPolicyStore
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let pollIntervalNanos: UInt64
    /// Posts a spoken string to VoiceOver — injected so it's testable / panel-scoped.
    @ObservationIgnored var announce: (String) -> Void = { _ in }

    init(store: SessionStore, settings: AppSettingsStore,
         policy: DaemonPolicyStore = DaemonPolicyStore(),
         pollIntervalNanos: UInt64 = 4_000_000_000) {
        self.store = store
        self.settings = settings
        self.policy = policy
        self.pollIntervalNanos = pollIntervalNanos
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: self?.pollIntervalNanos ?? 4_000_000_000)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        // An unavailable inventory or process snapshot keeps the last good rows;
        // neither failure proves that every daemon vanished or became idle.
        refreshGeneration += 1
        let generation = refreshGeneration
        guard let output = await AmxBackend.listSessionsRawOutput(),
            let snapshot = await AmxBackend.currentProcessSnapshot(),
            generation == refreshGeneration, !Task.isCancelled
        else { return }
        let inventory = DaemonGCPlan.parseAmxListStrict(output)
        let live = inventory ?? DaemonGCPlan.parseAmxList(output)
        if inventory == nil && live.isEmpty {
            // A failed list can look empty. Drop a prior row only when its
            // socket is gone, including when only unsupported names remain.
            updateRows(rows.filter { !AmxBackend.sessionSocketIsMissing($0.id) })
            return
        }
        let reach = DaemonGCPlan.reachability(
            groups: store.groups,
            recentlyClosed: store.recentlyClosed,
            lastClosedTransient: store.lastClosedTransient
        )
        var idleByID: [TerminalSessionID: Bool] = [:]
        for d in live { idleByID[d.id] = AmxBackend.isIdle(d, snapshot: snapshot) }

        // A skipped row cannot prove that its pin is stale.
        let pins = inventory == nil ? policy.pinnedIDs : policy.prunePins(keepingOnly: Set(live.map(\.id)))
        let canReadPins = pins != nil
        if pinsReadable != canReadPins {
            pinsReadable = canReadPins
            pinStatus =
                pinsReadable
                ? nil
                : String(
                    localized: "Couldn’t read session pins. Check daemon-pins.json in Application Support.",
                    comment: "Session Manager warning when saved pins cannot be read."
                )
            if let pinStatus { announce(pinStatus) }
        }

        let resolved = DaemonStateResolver.resolve(
            .init(
                live: live,
                idleByID: idleByID,
                ownedByLivePane: reach.livePane,
                restorable: reach.restorable,
                owners: ownerLabels(),
                pinned: pins ?? [],
                livePresentation: livePresentations(),
                snapshotPresentation: snapshotPresentations(),
                capThresholdSeconds: cleanupAgeSeconds,
                now: Int(Date().timeIntervalSince1970)
            )
        )

        let sorted = resolved.sorted { lhs, rhs in
            groupOrder(lhs.lifecycle) < groupOrder(rhs.lifecycle)
        }
        updateRows(sorted)
    }

    private func updateRows(_ updated: [DaemonRow]) {
        for change in SessionManagerSnapshotDiffer.changes(from: rows, to: updated) {
            announce(change.spoken)
        }
        rows = updated
    }

    private var cleanupAgeSeconds: Int? {
        guard pinsReadable else { return nil }
        return DaemonGarbageCollector.launchSweepConfiguration(
            terminalSettings: settings.terminal.value,
            isRestoreEnabled: settings.general.value.restoreWorkspaces,
            hasUnresolvedRecoveryWarning: hasRecoveryWarning
        ).capThresholdSeconds
    }

    var cleanupAgeMinutes: Int? { cleanupAgeSeconds.map { $0 / 60 } }

    var cleanupPaused: Bool { settings.terminal.value.daemonIdleCapEnabled && cleanupAgeSeconds == nil }

    func setPinned(_ pinned: Bool, for id: TerminalSessionID) {
        guard policy.setPinned(pinned, for: id) else {
            let message = String(
                localized: "Couldn’t save the pin change. Try again.",
                comment: "Session Manager error when a pin or unpin could not be saved."
            )
            pinStatus = message
            announce(message)
            return
        }
        pinStatus = nil
        refreshGeneration += 1
        Task { await refresh() }
    }

    func setActivationState(id: TerminalSessionID?, status: String?) {
        activatingID = id
        activationStatus = status
    }

    /// Reaps a daemon after a fresh pre-kill revalidation. The panel poll is up to
    /// one interval stale and the confirm dialog adds more delay, so an orphan the
    /// user confirmed against may have been reattached (e.g. a restore-attach or a
    /// reopened workspace) and is now live. Mirror the launch sweep: re-list, run
    /// `DaemonReapGuard`, and abort+refresh rather than `--force`-kill a daemon the
    /// dialog promised was safe. Returns whether `amx kill` exited 0 (not a confirmed
    /// reap — see `AmxBackend.killSession` docs); a guard-aborted reap returns false.
    func reap(_ row: DaemonRow) async -> Bool {
        // An unrelated standalone session may not have an app-compatible
        // name. Only the confirmed session needs to be present and unchanged.
        let current = await AmxBackend.listSessions().first { $0.id == row.id }
        let target = DaemonReapGuard.Target(
            id: row.id, pid: row.pid, createdEpoch: row.createdEpoch, lifecycle: row.lifecycle
        )
        guard rows.contains(where: row.matchesEndConfirmation), activatingID == nil, current?.daemonPID == row.daemonPID,
            DaemonReapGuard.mayReap(target: target, current: current), ownershipMatches(row)
        else {
            // The daemon is gone, recycled, or got reattached since the user saw the
            // row — re-render its true current state instead of killing it.
            await refresh()
            return false
        }
        let ok = await AmxBackend.killSession(row.id)
        await refresh()
        return ok
    }

    /// Reopening a workspace can precede attachment. Don't rely on the
    /// client count alone to decide whether the original confirmation applies.
    private func ownershipMatches(_ row: DaemonRow) -> Bool {
        let reach = DaemonGCPlan.reachability(
            groups: store.groups, recentlyClosed: store.recentlyClosed,
            lastClosedTransient: store.lastClosedTransient
        )
        switch row.lifecycle {
        case .owned: return reach.livePane.contains(row.id)
        case .detachedRestorable: return reach.restorable.contains(row.id)
        case .abandoned, .expired: return !reach.livePane.contains(row.id) && !reach.restorable.contains(row.id)
        case .inUseElsewhere: return false
        }
    }

    func activate(_ row: DaemonRow) async -> ActivationResult {
        guard let live = await AmxBackend.listSessionsResult() else {
            return .inventoryUnavailable
        }
        guard let daemon = live.first(where: { $0.id == row.id }) else {
            await refresh()
            return .unavailable
        }
        guard daemon.pid == row.pid, daemon.createdEpoch == row.createdEpoch else {
            await refresh()
            return .changed
        }
        if row.daemonPID != daemon.daemonPID {
            await refresh()
            return .changed
        }
        if let target = jumpTarget(for: row.id) {
            return .opened(sessionID: target.sessionID, paneID: target.paneID)
        }
        guard daemon.recoveryMetadata?.isRemoteCarrier != true else { return .unavailable }
        guard daemon.clients == 0 else {
            await refresh()
            return .changed
        }

        let provisional: DaemonRecoveryHandle
        let kind: ActivationResultKind
        let confirmationTargets: [LiveDaemon]
        if let entry = store.recentlyClosedWorkspace(containing: row.id) {
            guard let restorableDaemons = restorableDaemons(for: entry, in: live) else {
                await refresh()
                return .changed
            }
            for target in restorableDaemons {
                SessionRecoveryConfirmationCenter.shared.begin(
                    target.id, daemonPID: target.daemonPID, createdEpoch: target.createdEpoch
                )
            }
            guard let restored = store.provisionallyRestore(entry, daemonID: row.id) else {
                for target in restorableDaemons {
                    SessionRecoveryConfirmationCenter.shared.cancel(target.id)
                }
                return .unavailable
            }
            provisional = restored
            kind = .restored
            confirmationTargets = restorableDaemons
        } else {
            SessionRecoveryConfirmationCenter.shared.begin(
                daemon.id, daemonPID: daemon.daemonPID, createdEpoch: daemon.createdEpoch
            )
            guard
                let recovered = store.recoverDaemon(
                    id: row.id,
                    metadata: daemon.recoveryMetadata
                        ?? DaemonRecoveryMetadata(
                            workspaceTitle: nil, paneTitle: nil, groupID: nil, groupName: nil,
                            groupRemote: nil, agentKind: nil),
                    cwd: daemon.cwd
                )
            else {
                SessionRecoveryConfirmationCenter.shared.cancel(daemon.id)
                return .unavailable
            }
            provisional = recovered
            kind = .recovered
            confirmationTargets = [daemon]
        }
        let confirmed = await Self.waitForConfirmations(for: confirmationTargets.map(\.id))
        guard confirmed, !Task.isCancelled else {
            for target in confirmationTargets {
                SessionRecoveryConfirmationCenter.shared.cancel(target.id)
            }
            store.rollbackDaemonRecovery(provisional)
            await refresh()
            return Task.isCancelled ? .unavailable : .inventoryUnavailable
        }
        guard store.completeDaemonRecovery(provisional) else {
            await refresh()
            return .unavailable
        }
        store.drainRecentlyClosed(containing: row.id)
        await refresh()
        switch kind {
        case .restored:
            return .restored(sessionID: provisional.sessionID, paneID: provisional.paneID)
        case .recovered:
            return .recovered(sessionID: provisional.sessionID, paneID: provisional.paneID)
        }
    }

    private enum ActivationResultKind { case restored, recovered }

    static func waitForConfirmations(
        for ids: [TerminalSessionID],
        center: SessionRecoveryConfirmationCenter = .shared
    ) async -> Bool {
        await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for id in ids {
                group.addTask { await center.wait(for: id) }
            }
            for await result in group where !result {
                group.cancelAll()
                return false
            }
            return true
        }
    }

    private func restorableDaemons(
        for entry: RecentlyClosedWorkspace,
        in live: [LiveDaemon]
    ) -> [LiveDaemon]? {
        var ids: Set<TerminalSessionID> = []
        entry.layout.forEachPane { ids.insert($0.terminalSessionID) }
        return Self.restorableDaemons(for: ids, in: live)
    }

    static func restorableDaemons(
        for ids: Set<TerminalSessionID>,
        in live: [LiveDaemon]
    ) -> [LiveDaemon]? {
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        let daemons = ids.compactMap { byID[$0] }
        guard daemons.count == ids.count, daemons.allSatisfy({ $0.clients == 0 }) else {
            return nil
        }
        return daemons
    }

    // MARK: - Jump target

    /// Returns the (groupID, sessionID) needed to select a live workspace pane that
    /// owns this daemon. Returns nil when the daemon has no live pane owner.
    func jumpTarget(for id: TerminalSessionID) -> (
        groupID: UUID, sessionID: TerminalSession.ID, paneID: TerminalPane.ID
    )? {
        for group in store.groups {
            for session in group.sessions {
                if let pane = session.panes.first(where: { $0.terminalSessionID == id }) {
                    return (group.id, session.id, pane.id)
                }
            }
        }
        return nil
    }

    // MARK: - Owner labels

    // Walks the live workspace tree to build "workspace · pane" labels keyed by
    // TerminalSessionID. Kept here because it reads @MainActor store state; if
    // the formatting logic grows, extract a pure Core helper and add a unit test.
    private func ownerLabels() -> [TerminalSessionID: String] {
        var labels: [TerminalSessionID: String] = [:]
        for group in store.groups {
            for session in group.sessions {
                session.layout.forEachPane { pane in
                    labels[pane.terminalSessionID] = "\(session.title) · \(pane.title)"
                }
            }
        }
        return labels
    }

    private func livePresentations() -> [TerminalSessionID: DaemonPresentation] {
        DaemonPresentationProjector.live(groups: store.groups)
    }

    private func snapshotPresentations() -> [TerminalSessionID: DaemonPresentation] {
        DaemonPresentationProjector.snapshots(
            recentlyClosed: store.recentlyClosed,
            lastClosedTransient: store.lastClosedTransient
        )
    }

    // MARK: - Ordering

    private func groupOrder(_ life: DaemonLifecycle) -> Int {
        switch life {
        case .owned:               return 0
        case .detachedRestorable:  return 1
        case .abandoned:           return 2
        case .expired:             return 3
        case .inUseElsewhere:      return 4
        }
    }
}
