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
    private(set) var endStatus: String?
    @ObservationIgnored private var endStatusID: TerminalSessionID?
    @ObservationIgnored private var endStatusPIDs: [Int32?] = []
    private(set) var pinsReadable = true
    private(set) var inventoryUnavailable = false
    var hasRecoveryWarning = false
    @ObservationIgnored private var refreshGeneration = 0

    @ObservationIgnored let store: SessionStore
    @ObservationIgnored private let settings: AppSettingsStore
    @ObservationIgnored private let policy: DaemonPolicyStore
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let pollIntervalNanos: UInt64
    @ObservationIgnored private let endConfirmClock: any Clock<Duration>
    /// Posts a spoken string to VoiceOver — injected so it's testable / panel-scoped.
    @ObservationIgnored var announce: (String) -> Void = { _ in }

    init(
        store: SessionStore, settings: AppSettingsStore,
        policy: DaemonPolicyStore = DaemonPolicyStore(),
        pollIntervalNanos: UInt64 = 4_000_000_000,
        endConfirmClock: any Clock<Duration> = ContinuousClock()
    ) {
        self.store = store
        self.settings = settings
        self.policy = policy
        self.pollIntervalNanos = pollIntervalNanos
        self.endConfirmClock = endConfirmClock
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
        _ = await refreshInventory()
    }

    private func refreshInventory() async -> [LiveDaemon]? {
        // An unavailable inventory or process snapshot keeps the last good rows;
        // neither failure proves that every daemon vanished or became idle.
        refreshGeneration += 1
        let generation = refreshGeneration
        guard let output = await AmxBackend.listSessionsRawOutput(),
            let snapshot = await AmxBackend.currentProcessSnapshot(),
            generation == refreshGeneration, !Task.isCancelled
        else {
            if generation == refreshGeneration, !Task.isCancelled { inventoryUnavailable = true }
            return nil
        }
        let inventory = DaemonGCPlan.parseAmxListStrict(output)
        let live = inventory ?? DaemonGCPlan.parseAmxList(output)

        // A skipped row cannot prove that its pin is stale.
        let pins = inventory == nil ? policy.pinnedIDs : policy.prunePins(keepingOnly: Set(live.map(\.id)))
        updatePinAvailability(pins != nil)

        if inventory == nil && live.isEmpty {
            // A failed list can look empty. Drop a prior row only when its
            // socket is gone, including when only unsupported names remain.
            inventoryUnavailable = true
            updateRows(rows.filter { !AmxBackend.sessionSocketIsMissing($0.id) })
            return nil
        }
        let reach = DaemonGCPlan.reachability(
            groups: store.groups,
            recentlyClosed: store.recentlyClosed,
            lastClosedTransient: store.lastClosedTransient
        )
        var idleByID: [TerminalSessionID: Bool] = [:]
        for daemon in live { idleByID[daemon.id] = AmxBackend.isIdle(daemon, snapshot: snapshot) }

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

        let unreadable = inventory == nil ? unreadableRows(excluding: live, pins: pins) : []
        let sorted = (resolved + unreadable).sorted { lhs, rhs in
            groupOrder(lhs.lifecycle) < groupOrder(rhs.lifecycle)
        }
        inventoryUnavailable = false
        updateRows(sorted)
        return live
    }

    private func updatePinAvailability(_ canReadPins: Bool) {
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
    }

    private func unreadableRows(excluding live: [LiveDaemon], pins: Set<TerminalSessionID>?) -> [DaemonRow] {
        // An unreadable line (a socket that didn't answer the probe) hides a
        // session without proving it ended, so keep its last row while the
        // socket remains.
        rows.filter { row in
            !live.contains { $0.id == row.id } && !AmxBackend.sessionSocketIsMissing(row.id)
        }.map { (row: DaemonRow) -> DaemonRow in
            var row = row
            row.pinned = pins?.contains(row.id) ?? row.pinned
            return row
        }
    }

    private func updateRows(_ updated: [DaemonRow]) {
        for change in SessionManagerSnapshotDiffer.changes(from: rows, to: updated) {
            announce(change.spoken)
        }
        rows = updated
        // A session whose socket was removed leaves the list even while its
        // processes run, so keep the warning until they are gone.
        if let endStatusID, !updated.contains(where: { $0.id == endStatusID }),
            !AmxBackend.anyProcessAlive(endStatusPIDs)
        {
            endStatus = nil
            self.endStatusID = nil
        }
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

    var canEndSessions: Bool { !inventoryUnavailable && activatingID == nil }

    var refreshFailureMessage: String? {
        guard inventoryUnavailable else { return nil }
        if rows.isEmpty {
            return String(
                localized: "Couldn’t refresh sessions. awesoMux will try again automatically.",
                comment: "Session Manager could not get a list and has no previous sessions to display."
            )
        }
        return String(
            localized: "Couldn’t refresh sessions. End Session is paused until the next successful check.",
            comment: "Session Manager shows the previous list until it can check sessions again."
        )
    }
}

extension SessionManagerModel {
    /// Refresh ownership, activity, attachment and pin state as part of the
    /// final check. A successful kill command is not proof the shell exited.
    func reap(_ row: DaemonRow) async -> Bool {
        endStatus = nil
        endStatusID = nil
        endStatusPIDs = []
        // Local, so a second End started during this one's wait can't swap them.
        let pids = [row.pid, row.daemonPID]
        let changed = String(
            localized: "Couldn’t end the session because it changed after you confirmed. Check it and try again.",
            comment: "Session Manager error when End Session was refused because the session changed after confirmation."
        )
        if let blocked = endBlockedMessage { return failEnd(row.id, blocked) }
        guard rows.contains(where: row.matchesEndConfirmation) else { return failEnd(row.id, changed) }
        var inventory = await refreshInventory()
        // A poll that started meanwhile supersedes this check without failing it.
        if inventory == nil, !inventoryUnavailable { inventory = await refreshInventory() }
        if let blocked = endBlockedMessage { return failEnd(row.id, blocked) }
        guard let inventory else { return failEnd(row.id, Self.uncheckedMessage) }
        let target = DaemonReapGuard.Target(
            id: row.id, pid: row.pid, daemonPID: row.daemonPID, createdEpoch: row.createdEpoch, lifecycle: row.lifecycle
        )
        let current = inventory.first { $0.id == row.id }
        // A row kept for an unreadable line is unknown, not changed.
        if current == nil, !AmxBackend.sessionSocketIsMissing(row.id) {
            return failEnd(row.id, Self.uncheckedMessage)
        }
        guard rows.contains(where: row.matchesEndConfirmation),
            DaemonReapGuard.mayReap(target: target, current: current)
        else { return failEnd(row.id, changed) }
        // A replacement daemon under this id refuses the kill. Otherwise judge
        // by what remains, not by the exit code.
        if await AmxBackend.killSession(row.id, expecting: target.killExpectation) == .identityChanged {
            _ = await refreshInventory()
            return failEnd(row.id, changed)
        }
        _ = await refreshInventory()
        if await AmxBackend.confirmSessionEnded(row.id, pids: pids, clock: endConfirmClock) { return true }
        let after = await refreshInventory()
        if after?.contains(where: { $0.id == row.id && $0.pid == row.pid }) == true {
            return failEnd(
                row.id,
                String(
                    localized: "Couldn’t end the session. It’s still running.",
                    comment: "Session Manager error when End Session ran but the session still answers."
                ), pids: pids)
        }
        return failEnd(
            row.id,
            String(
                localized: "Couldn’t confirm the session ended. It may still be running.",
                comment: "Session Manager error when End Session ran but the session's state could not be checked."
            ), pids: pids)
    }

    private static let uncheckedMessage = String(
        localized: "Couldn’t check the session, so it wasn’t ended. Try again.",
        comment: "Session Manager error when End Session stopped because the session list could not be read."
    )

    private var endBlockedMessage: String? {
        if inventoryUnavailable { return Self.uncheckedMessage }
        guard activatingID != nil else { return nil }
        return String(
            localized: "Couldn’t end the session while a session is opening. Try again.",
            comment: "Session Manager error when End Session was refused because a session was being opened."
        )
    }

    /// Sets the whole status in one step, so an overlapping End can't leave
    /// this message paired with another session's processes.
    private func failEnd(_ id: TerminalSessionID, _ message: String, pids: [Int32?] = []) -> Bool {
        endStatus = message
        endStatusID = id
        endStatusPIDs = pids
        announce(message)
        return false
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
        case .owned: return 0
        case .detachedRestorable: return 1
        case .abandoned: return 2
        case .expired: return 3
        case .inUseElsewhere: return 4
        }
    }
}
