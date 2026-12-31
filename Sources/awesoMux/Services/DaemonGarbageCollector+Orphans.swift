import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import os

extension DaemonGarbageCollector {
    /// Terminates leaked `amx attach` clients reparented to launchd
    /// (Interactive-Buffoonery/awesomux#183): each one pins its daemon's
    /// `clients` count >= 1 forever, permanently defeating `reapable` above.
    /// Own-profile leaks only: the confirm pass requires the session's socket
    /// to live in THIS profile's directory, so a sister profile's orphaned
    /// `amx` processes are never this sweep's to kill (Interactive-Buffoonery/awesomux#277).
    /// `snapshot` is the one already fetched for busy/idle classification —
    /// the shortlist pass costs nothing extra; the confirm pass below only
    /// runs when that shortlist is non-empty (rare — real orphans are
    /// hours-to-days old per the issue's own observed data).
    /// Internal with injectable side effects so the stale-to-fresh snapshot
    /// handoff stays covered without running subprocesses or sending signals.
    nonisolated static func reapOrphanAttachClients(
        live: [LiveDaemon],
        snapshot: [ProcEntry],
        listSessionsRawOutput: @escaping @Sendable () async -> String? = {
            await AmxBackend.listSessionsRawOutput()
        },
        processSnapshot: @escaping @Sendable ([Int32]) async -> [ProcEntry]? = {
            await AmxBackend.processSnapshot(forPIDs: $0)
        },
        attachProcessSamples: @escaping @Sendable ([Int32]) async -> [DaemonGCPlan.AttachProcessSample]? = {
            await AmxBackend.attachProcessSamples(forPIDs: $0)
        },
        sessionSocketExists: @escaping @Sendable (String) -> Bool = {
            DaemonGarbageCollector.sessionSocketExists(
                named: $0, in: AmxBackend.sessionSocketDirectory())
        },
        signalConfirmed: @escaping @Sendable ([DaemonGCPlan.AttachProcessSample]) async -> Int = {
            await DaemonGarbageCollector.signalConfirmedOrphanAttachClients($0)
        }
    ) async {
        // A daemon whose own pid we cannot resolve is indistinguishable from a
        // leaked attach client here, and it is missing from the very set that
        // would spare it — so skip, exactly as the guards below do on
        // unreadable input. Reachable in production: `currentProcessSnapshot()`
        // caps `ps` at 4 MB and a truncated snapshot silently drops rows.
        guard let daemonPIDs = DaemonGCPlan.liveDaemonPIDs(live: live, snapshot: snapshot) else {
            log.error("orphan attach GC skipped: a live daemon's own pid is unresolvable")
            return
        }
        let candidates = DaemonGCPlan.candidateOrphanAttachPIDs(
            snapshot: snapshot, daemonPIDs: daemonPIDs, executableName: AmxBackend.executableName
        )
        guard !candidates.isEmpty else { return }

        // Revalidate against fresh daemon + process state right before
        // signaling: closes the pid-reuse race between the snapshot above and
        // the kill below (mirrors the daemon-reap revalidation earlier in
        // this function). Strict parse (`parseAmxListStrict`), not the
        // tolerant `parseAmxList` `listSessionsResult()` uses elsewhere —
        // this is a fail-DANGEROUS spot exactly like the status-file sweep
        // above: a tolerant parser silently dropping one live daemon's row
        // would remove that daemon's pid from `freshDaemonPIDs` without any
        // signal something went wrong, and this pass's whole job is telling
        // a live daemon apart from an orphaned client sharing its binary.
        // Format drift must abort the sweep, not fail open into a kill.
        guard let freshListOutput = await listSessionsRawOutput(),
            let freshDaemons = DaemonGCPlan.parseAmxListStrict(freshListOutput)
        else {
            log.error("orphan attach GC aborted: fresh daemon list unavailable or unparseable")
            return
        }
        // Resolve only the freshly listed shell-child pids. Their parent rows
        // are the fallback daemon identities `liveDaemonPIDs` needs; querying
        // the rest of the machine adds no evidence to this confirm pass.
        // Same fail-dangerous stance as the strict re-parse above: an
        // unavailable snapshot means we cannot tell a daemon from a leaked
        // client, so abort instead of falling open into a kill.
        guard
            let freshSnapshot = await processSnapshot(freshDaemons.map(\.pid))
        else {
            log.error("orphan attach GC aborted: fresh process snapshot unavailable")
            return
        }
        // Resolved before the confirm query so an unresolvable daemon aborts
        // without spawning it.
        guard let freshDaemonPIDs = DaemonGCPlan.liveDaemonPIDs(live: freshDaemons, snapshot: freshSnapshot)
        else {
            log.error("orphan attach GC aborted: a fresh live daemon's own pid is unresolvable")
            return
        }
        guard let samples = await attachProcessSamples(candidates) else {
            log.error("orphan attach GC aborted: process confirm query unavailable")
            return
        }
        // Profile fence (INT-914): every fence above is process-local, so a
        // SISTER profile's daemon matches them all (same binary name, same
        // `attach <uuid>` argv, ppid == 1 after its app relaunched and its
        // old clients died). What cannot cross profiles is where the session's
        // socket lives: only sessions with a live socket in THIS profile's
        // directory are this sweep's to reap. Computed fresh like the
        // list/snapshot above; a stat failure reads as foreign — spared.
        let localSessionSockets = Set(
            samples.compactMap(\.sessionArgument).filter {
                DaemonGCPlan.isUUIDShaped($0)
                    && sessionSocketExists($0)
            }
        )
        logForeignCandidates(samples, localSessionSockets: localSessionSockets)
        let confirmed = DaemonGCPlan.confirmedOrphanAttachSamples(
            samples: samples, daemonPIDs: freshDaemonPIDs, executableName: AmxBackend.executableName,
            localSessionSockets: localSessionSockets
        )
        guard !confirmed.isEmpty else { return }

        let signaled = await signalConfirmed(confirmed)
        log.notice("daemon GC: signaled \(signaled)/\(confirmed.count) orphan attach client(s)")
    }

    /// Revalidates both liveness and the complete sampled process identity at
    /// the last responsible moment before each signal. Keeping the original
    /// sample closes the pid-reuse gaps after discovery and during the TERM
    /// grace without weakening the existing fail-closed process query.
    nonisolated static func signalConfirmedOrphanAttachClients(
        _ confirmed: [DaemonGCPlan.AttachProcessSample],
        sampleProcesses: @escaping @Sendable ([Int32]) async -> [DaemonGCPlan.AttachProcessSample]? = {
            await AmxBackend.attachProcessSamples(forPIDs: $0)
        },
        processExists: @escaping @Sendable (Int32) -> Bool = { Darwin.kill($0, 0) == 0 },
        signalProcess: @escaping @Sendable (Int32, Int32) async -> Int32 = { Darwin.kill($0, $1) },
        waitForGrace: @escaping @Sendable (Duration) async throws -> Void = {
            try await ContinuousClock().sleep(for: $0)
        }
    ) async -> Int {
        var terminated: [DaemonGCPlan.AttachProcessSample] = []
        for expected in confirmed {
            guard processExists(expected.pid),
                let samples = await sampleProcesses([expected.pid]),
                let current = samples.first(where: { $0.pid == expected.pid }),
                DaemonGCPlan.isSameAttachProcess(current, as: expected)
            else { continue }
            guard await signalProcess(expected.pid, SIGTERM) == 0 else {
                let errnoValue = errno
                log.error("orphan attach signal failed for pid=\(expected.pid): errno=\(errnoValue)")
                continue
            }
            log.notice(
                "orphan attach GC: sent SIGTERM pid=\(expected.pid) session=\(expected.sessionArgument ?? "unknown", privacy: .public) reason=leaked attach client"
            )
            terminated.append(expected)
        }

        guard !terminated.isEmpty else { return 0 }
        do {
            try await waitForGrace(.seconds(1))
        } catch {
            return terminated.count
        }
        for expected in terminated {
            guard processExists(expected.pid),
                let samples = await sampleProcesses([expected.pid]),
                let current = samples.first(where: { $0.pid == expected.pid }),
                DaemonGCPlan.isSameAttachProcess(current, as: expected)
            else { continue }
            guard await signalProcess(expected.pid, SIGKILL) == 0 else {
                let errnoValue = errno
                log.error("orphan attach SIGKILL failed for pid=\(expected.pid): errno=\(errnoValue)")
                continue
            }
            log.notice(
                "orphan attach GC: sent SIGKILL pid=\(expected.pid) session=\(expected.sessionArgument ?? "unknown", privacy: .public) reason=survived TERM grace"
            )
        }
        return terminated.count
    }
    nonisolated private static func logForeignCandidates(_ samples: [DaemonGCPlan.AttachProcessSample], localSessionSockets: Set<String>) {
        let foreignCandidates = samples.filter {
            $0.sessionArgument.map { DaemonGCPlan.isUUIDShaped($0) && !localSessionSockets.contains($0) }
                ?? false
        }.count
        if foreignCandidates > 0 {
            log.info(
                "orphan attach GC: sparing \(foreignCandidates) candidate(s) with no session socket in this profile's directory"
            )
        }
    }
}
