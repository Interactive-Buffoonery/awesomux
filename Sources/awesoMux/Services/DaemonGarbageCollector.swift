import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import os

/// Launch-time cleanup (ADR-0011). Auto-cleanup governs ordinary sessions.
/// Disposable SSH carriers, orphan attach clients and stale files are separate.
@MainActor
enum DaemonGarbageCollector {
    nonisolated static let log = Logger(subsystem: "awesomux.daemon", category: "gc")

    struct LaunchSweepConfiguration: Equatable {
        let capThresholdSeconds: Int?
        let carriersOnly: Bool
    }

    /// - Parameters:
    ///   - isRestoreEnabled: when workspace restore is off, `store` is empty and
    ///     every daemon would look orphaned — only disposable carriers are reaped.
    ///   - hasUnresolvedRecoveryWarning: a corrupt/sanitized snapshot may have
    ///     dropped panes, so their surviving daemons would be misclassified as
    ///     orphans and reaped (data loss). Restrict GC to carriers until trusted.
    ///   - terminalSettings: supplies the optional idle-cap threshold. Current
    ///     command-bridge enablement is deliberately not a cleanup prerequisite:
    ///     turning the bridge off can leave previously created daemons to reap.
    static func sweepIfEnabled(
        store: SessionStore,
        terminalSettings: TerminalConfig,
        isRestoreEnabled: Bool,
        hasUnresolvedRecoveryWarning: Bool
    ) {
        let configuration = launchSweepConfiguration(
            terminalSettings: terminalSettings,
            isRestoreEnabled: isRestoreEnabled,
            hasUnresolvedRecoveryWarning: hasUnresolvedRecoveryWarning
        )
        // Snapshot the owned set on the main actor from the SAME store state that
        // drives restore, BEFORE any restore attach can create new daemons.
        let reach = DaemonGCPlan.reachability(
            groups: store.groups,
            recentlyClosed: store.recentlyClosed,
            lastClosedTransient: store.lastClosedTransient
        )
        let owned = reach.livePane.union(reach.restorable)
        // Fire-and-forget: bounded internally (BoundedCommandRunner timeouts), safe
        // to abandon on quit — a partial sweep just re-runs next launch, and the
        // pre-kill revalidation keeps it correct. No handle/cancellation needed
        // until sweep grows unbounded work.
        Task.detached(priority: .utility) {
            await sweep(
                owned: owned,
                livePane: reach.livePane,
                store: store,
                capThresholdSeconds: configuration.capThresholdSeconds,
                carriersOnly: configuration.carriersOnly
            )
        }
    }

    nonisolated static func launchSweepConfiguration(
        terminalSettings: TerminalConfig,
        isRestoreEnabled: Bool,
        hasUnresolvedRecoveryWarning: Bool
    ) -> LaunchSweepConfiguration {
        let carriersOnly = !isRestoreEnabled || hasUnresolvedRecoveryWarning
        return LaunchSweepConfiguration(
            capThresholdSeconds: carriersOnly ? nil : terminalSettings.daemonIdleCapSeconds,
            carriersOnly: carriersOnly
        )
    }

    /// `nonisolated` so the orchestration (parsing/planning/kill loop) runs on the
    /// cooperative pool, not back on the main actor between subprocess awaits.
    nonisolated static func sweep(
        owned: Set<TerminalSessionID>,
        livePane: Set<TerminalSessionID>,
        store: SessionStore,
        capThresholdSeconds: Int?,
        carriersOnly: Bool = false
    ) async {
        // Sample gcStart AFTER the owned snapshot (taken in sweepIfEnabled) and
        // before the first list, so any daemon a restore-attach creates has
        // created >= gcStart and is fenced out by reapable().
        let gcStart = Int(Date().timeIntervalSince1970)
        // Failure must stay distinguishable from "no daemons": treating a
        // failed list as empty would mark every session's status file stale.
        guard let listOutput = await AmxBackend.listSessionsRawOutput() else {
            log.error("daemon GC aborted: session list unavailable")
            return
        }
        let live = DaemonGCPlan.parseAmxList(listOutput).filter {
            !carriersOnly || $0.recoveryMetadata?.isRemoteCarrier == true
        }

        // Runs even with zero live daemons — that is exactly the state in
        // which every leaked status file is orphaned. Files for daemons
        // reaped later this sweep wait for the next launch; the leak is the
        // unbounded part, not the one-launch lag. The strict re-parse hands
        // the sweep nil (abort) on any format drift the tolerant parser
        // would silently skip — a dropped live row must not read as
        // "no attached client, delete its file".
        if !carriersOnly {
            let strictLive = DaemonGCPlan.parseAmxListStrict(listOutput)
            sweepStaleStatusFiles(live: strictLive, gcStart: gcStart)
            // Logs (unlike status files) reuse one path per session NAME, so a dead
            // session's log can be reopened by a daemon restore recreates for the
            // SAME id between the list snapshot and unlink. `owned` (captured
            // pre-restore in sweepIfEnabled) is exactly that recreation set, so
            // sparing it closes the resurrection window without a second list.
            sweepSessionLogs(live: strictLive, owned: owned, gcStart: gcStart)
        }

        guard !live.isEmpty else { return }

        // A nil snapshot means `ps` failed — we cannot prove anything is idle, so
        // abort rather than treat every daemon as childless-and-idle (which would
        // reap live work, exactly when the machine is busiest).
        let snapshot: [ProcEntry]
        if carriersOnly {
            snapshot = []
        } else {
            guard let current = await AmxBackend.currentProcessSnapshot() else {
                log.error("daemon GC aborted: process snapshot unavailable")
                return
            }
            snapshot = current
        }

        // Independent of the daemon-reap plan below on purpose: the primary
        // #183 scenario is a daemon PERMANENTLY pinned at clients >= 1 by its
        // orphaned client, so `reapable` never selects it and
        // `plan`/`targets` below can be empty on every sweep. Gating this
        // behind either of those guards' early returns would make the orphan
        // cleanup unreachable in exactly the case it exists to fix — caught
        // in review before shipping, not discovered live.
        if !carriersOnly {
            await reapOrphanAttachClients(live: live, snapshot: snapshot)
        }

        let pins: Set<TerminalSessionID>? = capThresholdSeconds == nil ? [] : DaemonPolicyStore().pinnedIDs
        let cap = pins == nil ? nil : capThresholdSeconds
        if pins == nil {
            log.error("daemon GC: cannot read session pins, skipping ordinary cleanup")
        }
        let idle: Set<TerminalSessionID> = cap == nil ? [] : Set(live.lazy.filter { AmxBackend.isIdle($0, snapshot: snapshot) }.map(\.id))
        let plan = DaemonGCPlan.reapable(
            live: live, sessions: .init(owned: owned, livePane: livePane, idle: idle, pinned: pins ?? []),
            capThresholdSeconds: cap, gcStart: gcStart
        )
        guard !plan.isEmpty else { return }

        await confirmTargets(plan, store: store, cap: cap)
    }
    nonisolated private static func confirmTargets(_ plan: [LiveDaemon], store: SessionStore, cap: Int?) async {
        // Require a fresh, matching row for each target. A standalone session
        // with an unsupported name says nothing about a different shell.
        let hasOrdinaryTargets = plan.contains { $0.recoveryMetadata?.isRemoteCarrier != true }
        let currentProcesses = hasOrdinaryTargets ? await AmxBackend.currentProcessSnapshot() : nil
        guard let confirmed = await AmxBackend.listSessionsResult() else { return }
        let byID = Dictionary(uniqueKeysWithValues: confirmed.map { ($0.id, $0) })
        let reach = await MainActor.run {
            DaemonGCPlan.reachability(
                groups: store.groups, recentlyClosed: store.recentlyClosed,
                lastClosedTransient: store.lastClosedTransient
            )
        }
        let latestPins = cap == nil ? nil : DaemonPolicyStore().pinnedIDs
        let targets = plan.filter { target in
            guard let current = byID[target.id], current.pid == target.pid, current.daemonPID == target.daemonPID,
                current.createdEpoch == target.createdEpoch, current.clients == 0,
                !reach.livePane.contains(target.id)
            else { return false }
            if target.recoveryMetadata?.isRemoteCarrier == true {
                return current.recoveryMetadata?.isRemoteCarrier == true
            }
            guard let currentProcesses, latestPins?.contains(target.id) == false,
                !reach.restorable.contains(target.id)
            else { return false }
            return AmxBackend.isIdle(current, snapshot: currentProcesses)
        }
        guard !targets.isEmpty else { return }

        await reap(targets)
    }
    nonisolated private static func reap(_ targets: [LiveDaemon]) async {
        // Kills are independent — fan them out so one slow/hung `amx kill` (up to
        // its 2s timeout) doesn't serialize the rest.
        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask {
                    log.notice(
                        "daemon GC: dispatching reap session=\(target.id.rawValue, privacy: .public) shell_pid=\(target.pid) created=\(target.createdEpoch) reason=unreachable idle unattached daemon"
                    )
                    let expectation = AmxBackend.KillExpectation(
                        pid: target.pid, createdEpoch: target.createdEpoch, daemonPID: target.daemonPID,
                        requireNoClients: true
                    )
                    switch await AmxBackend.killSession(target.id, expecting: expectation) {
                    case .dispatched:
                        break
                    case .identityChanged:
                        log.notice(
                            "daemon GC: skipped session=\(target.id.rawValue, privacy: .public); daemon changed or reattached since check"
                        )
                    case .failed:
                        log.error("reap dispatch failed for \(target.id.rawValue, privacy: .public) pid=\(target.pid)")
                    }
                }
            }
        }

        // Honest accounting: re-list and count how many targets are actually gone,
        // since `amx kill` exiting 0 does not guarantee the daemon died.
        guard let remainingOutput = await AmxBackend.listSessionsRawOutput(),
            let remainingDaemons = DaemonGCPlan.parseAmxListStrict(remainingOutput)
        else {
            log.error("daemon GC: reap outcome unknown; final session list unavailable or unparseable")
            return
        }
        let remaining = Set(remainingDaemons.map(\.id))
        let reaped = targets.filter { !remaining.contains($0.id) }.count
        log.notice("daemon GC: \(reaped)/\(targets.count) targeted session(s) absent from final list")
    }
}
