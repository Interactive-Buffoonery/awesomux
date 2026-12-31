import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import OSLog
import UnicodeHygiene

/// Owns command-bridge lifecycle state and maps bridge observations to app
/// effects: attach, local-shell fallback, remount, error latch, reconnect, and
/// normal exit. The pure per-decision policies (`BridgeSurfaceCommandPolicy`,
/// `BridgeSessionEndPolicy`, `CommandBridgeRespawnLedger`) live in `AwesoMuxCore`;
/// this type sequences them and enacts the results against the host view, store,
/// and runtime.
///
/// `GhosttySurfaceNSView` (the ``CommandBridgeEnactorHost``) stays the unsafe
/// AppKit/libghostty adapter and forwards its two ingress paths — the libghostty
/// process-exit callback and the `amx` status feed — into this enactor.
@MainActor
final class CommandBridgeEnactor {
    static let maxRespawnAttempts = CommandBridgeRespawnLedger.defaultMaxRespawnAttempts
    /// How long a fresh daemon incarnation must survive before its attach
    /// refills the respawn budget. Below this, an attach-then-die counts as a
    /// failed respawn and keeps the budget draining toward `.error`. Tuned long
    /// enough to clear a crash-on-spawn loop, short enough that a genuinely
    /// recovered session refills promptly.
    ///
    /// Ceiling: this bounds only crash loops whose period is shorter than this
    /// grace window. A daemon that survives `budgetRefillGrace` each cycle
    /// refills its budget via `CommandBridgeRespawnLedger.refillBudget` and
    /// respawns indefinitely — by design: sustained uptime reads as "mostly
    /// working" and the non-destructive respawn is preferable to latching error.
    static let budgetRefillGrace: TimeInterval = 5

    /// `unowned` is safe only because the host strongly owns this enactor (via a
    /// `lazy var`), so the enactor can never outlive the host — every deferred
    /// closure captures the enactor `[weak self]`, and a live enactor implies a
    /// live host. Never retain the enactor beyond the host's lifetime (e.g. in a
    /// runtime registry or a longer-lived closure) or this becomes a dangling access.
    unowned let host: CommandBridgeEnactorHost

    var sessionID: TerminalSessionID? {
        didSet {
            guard sessionID != oldValue else {
                return
            }
            recoveryRecord = sessionID.map {
                host.runtime.commandBridgeRecoveryRecord(for: $0)
            }
        }
    }
    var errorLatched = false
    var exitResolutionPending = false
    var exitProbeInFlight = false
    var legacyExitProbeGeneration = 0
    /// True while the async bridge attach preflight is resolving for
    /// this pane. Blocks `createSurfaceIfNeeded` re-entry the same way
    /// `exitProbeInFlight` does: the surface stays nil during the preflight's
    /// off-main ssh round trips, so cold-start/resize layout passes re-enter — and
    /// without this guard each would mint a second status channel and kick a second
    /// preflight. The preflight actor's own single-flight is the second line of
    /// defense; this is the first.
    var bridgePreflightInFlight = false
    /// Per-attach status side-channel (lifecycle JSONL file + forgery token).
    /// Non-nil exactly when the patched amx status protocol is in use; its
    /// presence is what selects the policy-driven exit path over the legacy
    /// exit-code + `amx list` probe fallback.
    var statusChannel: AmxStatusChannel?
    /// kqueue watcher feeding `handleStatusEvents`. Stopped (and niled) on
    /// surface disposal and on a session re-point.
    var statusWatcher: AmxStatusFileWatcher? {
        didSet {
            if oldValue !== statusWatcher { finishDaemonAttachWaits() }
        }
    }
    typealias AttachTargetChange = (before: LocalAPIPane, after: LocalAPIPane)
    var daemonAttachWaiters: [UUID: AsyncStream<AttachTargetChange>.Continuation] = [:]
    var localAPIWatches: Set<UUID> = []
    var cleanExitWatchDrain: DispatchWorkItem?

    /// The attach status is published after the ordinary surface joins zmx.
    func waitForDaemonAttach() async -> AttachTargetChange? {
        guard !errorLatched, respawnLedger.lastIncarnation == nil, statusWatcher?.isArmed == true else { return nil }
        let id = UUID()
        let (stream, continuation) = AsyncStream<AttachTargetChange>.makeStream()
        daemonAttachWaiters[id] = continuation
        defer { daemonAttachWaiters[id] = nil }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    func finishDaemonAttachWaits(targetChange: AttachTargetChange? = nil) {
        for waiter in daemonAttachWaiters.values {
            if let targetChange { waiter.yield(targetChange) }
            waiter.finish()
        }
        daemonAttachWaiters.removeAll()
    }

    func localAPIPane() -> LocalAPIPane? {
        guard let pane = sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID) else { return nil }
        return try? sessionStore.localAPIPane(pane, workspaceID: hostSessionID)
    }

    func setLocalAPIWatch(_ id: UUID, active: Bool) {
        if active {
            localAPIWatches.insert(id)
        } else if localAPIWatches.remove(id) != nil, localAPIWatches.isEmpty {
            finishCleanExitWatchDrain()
        }
    }

    func finishCleanExitWatchDrain() {
        guard let drain = cleanExitWatchDrain else { return }
        cleanExitWatchDrain = nil
        drain.cancel()
        guard let sessionID, let pane = sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID),
            pane.terminalSessionID == sessionID, pane.executionPlan == .local
        else {
            exitProbeInFlight = false
            return
        }
        completeExitSupervision(sessionID: sessionID, exitCode: nil, statusFeedWasArmed: true)
    }

    func cancelCleanExitWatchDrain() {
        localAPIWatches.removeAll()
        guard let drain = cleanExitWatchDrain else { return }
        cleanExitWatchDrain = nil
        drain.cancel()
        exitProbeInFlight = false
    }

    /// True after the host view has been evicted from `GhosttyRuntime.surfaceViews`
    /// as the stale half of an in-place command-bridge heal. Late libghostty close
    /// callbacks can still target the retained userdata for the old native surface;
    /// once evicted, the view must never route those callbacks through normal pane
    /// close/recycle logic.
    var ignoresProcessExitAfterHeal = false
    /// Runtime-owned recovery state for the current command-bridge session.
    /// Borrowed so heals that discard/recreate the view keep the bounded-respawn
    /// budget and daemon-incarnation history.
    var recoveryRecord: CommandBridgeRecoveryRecord?
    var respawnLedger: CommandBridgeRespawnLedger {
        get {
            recoveryRecord?.respawnLedger ?? CommandBridgeRespawnLedger()
        }
        set {
            if let recoveryRecord {
                recoveryRecord.respawnLedger = newValue
            } else if let sessionID {
                let record = host.runtime.commandBridgeRecoveryRecord(for: sessionID)
                record.respawnLedger = newValue
                recoveryRecord = record
            }
        }
    }
    /// Latest `session-end` reason the watcher decoded, awaiting consumption by
    /// the process-exit path. The attach client writes session-end just before
    /// it exits, so this is set before libghostty fires the process-exit
    /// callback; cleared after the exit decision consumes it.
    var latestSessionEndReason: SessionEndReason?
    /// Exit code paired with `latestSessionEndReason` from the status feed's
    /// `session-end` event. Lets the end policy tell a remote clean `exit`
    /// (ssh code 0 → close the pane) from a dropped connection (→ error).
    /// Set and cleared in lockstep with `latestSessionEndReason`.
    var latestSessionEndCode: Int?
    /// Pending budget-refill work scheduled when a fresh daemon attaches. Fires
    /// after the grace window to refill the respawn budget. This deliberately
    /// uses cancel-on-invalidate instead of capturing session/pane identity:
    /// session end, native-surface disposal, session repoint, and replacement by
    /// a newer incarnation all cancel the exact pending item before stale work
    /// can refill the shared recovery record. See
    /// `CommandBridgeRespawnLedger.refillBudget`.
    var budgetRefillWorkItem: DispatchWorkItem?
    var sessionExistsProvider: @MainActor (TerminalSessionID) async -> Bool = {
        await AmxBackend.sessionExists($0)
    }
    var attachCommandProvider:
        (
            TerminalSessionID,
            AmxStatusChannel?,
            RemoteTarget?,
            AmxAttachMode
        ) -> String? = { sessionID, status, remote, mode in
            AmxBackend.attachCommand(for: sessionID, status: status, remote: remote, mode: mode)
        }
    var statusChannelProvider: (TerminalSessionID) -> AmxStatusChannel? = { AmxBackend.makeStatusChannel(for: $0) }
    var remoteOwnedCarrierCommandProvider: (TerminalSessionID, AmxStatusChannel?, SSHExecution, AmxAttachMode) -> String? = {
        id, status, execution, mode in
        AmxBackend.attachCommand(
            for: id, status: status, remote: execution.target,
            remoteSessionName: execution.sessionName, mode: mode
        )
    }
    var remoteOwnedAttachCommandProvider:
        (
            RemoteTarget,
            RemoteSessionName,
            URL?
        ) -> String = { target, sessionName, exitStatusFile in
            AmxBackend.remoteOwnedAttachCommand(
                remote: target,
                sessionName: sessionName,
                exitStatusFile: exitStatusFile
            )
        }
    var remoteOwnedExitStatusFileProvider: (TerminalSessionID) -> URL? = {
        AmxBackend.makeRemoteOwnedExitStatusFile(for: $0)
    }
    var remoteOwnedExitStatusConsumer: (URL) -> Int16? = {
        AmxBackend.consumeRemoteOwnedExitStatus(at: $0)
    }
    /// Where the current remote-owned attach's `/bin/sh` wrapper will write the
    /// ssh client's exit status. Per attach, so a re-attach never reads the
    /// previous incarnation's result; consumed (and deleted) by the exit
    /// decision, and dropped on teardown/repoint.
    var remoteOwnedExitStatusFile: URL?
    var announceSessionRespawnedFresh: (String, String?) -> Void = {
        TerminalAccessibilityAnnouncer.announceSessionRespawnedFresh(workspace: $0, paneDescriptor: $1)
    }
    var announceErrorEntered: () -> Void = {
        TerminalAccessibilityAnnouncer.announceErrorEntered()
    }
    /// Confirmed reconnect — only the `attached` status event may reach this.
    var announceRemoteReconnected: (_ host: String?, _ paneDescriptor: String?) -> Void = {
        host, paneDescriptor in
        TerminalAccessibilityAnnouncer.announceRemoteReconnected(
            host: host,
            paneDescriptor: paneDescriptor
        )
    }
    /// Reconnect dialed but unconfirmed — the remote-owned path, which has no
    /// evidence stronger than "a local ssh child spawned".
    var announceRemoteReconnectStarted: (_ host: String?, _ paneDescriptor: String?) -> Void = {
        host, paneDescriptor in
        TerminalAccessibilityAnnouncer.announceRemoteReconnectStarted(
            host: host,
            paneDescriptor: paneDescriptor
        )
    }

    init(host: CommandBridgeEnactorHost) {
        self.host = host
    }

    var runtime: GhosttyRuntime { host.runtime }
    var sessionStore: SessionStore { host.sessionStore }
    var hostSessionID: TerminalSession.ID { host.sessionID }
    var paneID: TerminalPane.ID { host.paneID }

}
