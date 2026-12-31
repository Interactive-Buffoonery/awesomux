import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import os

extension DaemonGarbageCollector {
    /// Removes leaked per-attach `*.status.jsonl` files — anything not
    /// protected by an attached client, the grace window, or strict name
    /// attribution (Interactive-Buffoonery/awesomux#184). Decision logic
    /// lives in `DaemonGCPlan.staleStatusFiles`; this is the IO.
    /// `live` is nil when the session list failed OR parsed non-strictly —
    /// both abort, deleting nothing. Internal (not private) with an
    /// injectable directory so the abort-on-nil and deletion behavior are
    /// testable against a temp directory.
    /// Blocking FileManager IO on the cooperative pool — launch-once,
    /// .utility, O(directory entries); hop to a DispatchQueue if the launch
    /// scan ever stalls.
    nonisolated static func sweepStaleStatusFiles(
        live: [LiveDaemon]?,
        gcStart: Int,
        directory: String = AmxBackend.sessionSocketDirectory()
    ) {
        guard let live else {
            log.error("status-file GC skipped: session list unavailable or unparseable")
            return
        }
        let attached = Set(live.filter { $0.clients > 0 }.map(\.id))
        guard let candidates = candidateFiles(in: directory, matching: { $0.hasSuffix(".status.jsonl") })
        else {
            // A failed scan must not masquerade as "spared 0": skip the metric.
            log.error("status-file GC skipped: directory scan unavailable")
            return
        }
        // Restore-attach race measurement (issue #184, "measure first"): every
        // sweep, log the upper bound on stale generations the `attached` gate is
        // sparing — emitted INCLUDING zero so a run of zeros is a real
        // observation, not an absent/ambiguous line. No behavior change.
        let spared = DaemonGCPlan.attachGateSparedStatusFiles(
            candidates: candidates, attached: attached, gcStart: gcStart
        )
        log.info(
            "status-file GC: attach gate spared \(spared.files) stale-eligible status file(s) across \(spared.sessions) session(s) — upper bound on restore-attach race leakage"
        )
        let stale = DaemonGCPlan.staleStatusFiles(
            candidates: candidates,
            attached: attached,
            gcStart: gcStart
        )
        unlinkStale(stale, in: directory, kind: "status file")
    }

    /// Removes leaked per-session `<uuid>.log[.old]` files under
    /// `$TMPDIR/amx/logs/` — anything whose session has no live daemon, is past
    /// the grace window, and is attributable to a minted session
    /// (Interactive-Buffoonery/awesomux#184). Decision logic lives in
    /// `DaemonGCPlan.staleSessionLogs`; this is the IO. `live` is nil when the
    /// session list failed OR parsed non-strictly — both abort. Spares on any
    /// LIVE daemon (not just attached, since a detached-but-live daemon still
    /// holds the log fd) and on any `owned` id (restore can recreate that
    /// session's daemon and reopen the same log path mid-sweep). The logs
    /// directory is often absent (no daemon has logged) — a nil scan is that
    /// normal case, so return quietly rather than logging an error.
    nonisolated static func sweepSessionLogs(
        live: [LiveDaemon]?,
        owned: Set<TerminalSessionID>,
        gcStart: Int,
        directory: String = AmxBackend.sessionLogDirectory()
    ) {
        guard let live else {
            log.error("log GC skipped: session list unavailable or unparseable")
            return
        }
        guard
            let candidates = candidateFiles(
                in: directory,
                matching: {
                    $0.hasSuffix(".log") || $0.hasSuffix(".log.old")
                })
        else { return }
        let stale = DaemonGCPlan.staleSessionLogs(
            candidates: candidates,
            liveSessionIDs: Set(live.map(\.id)),
            owned: owned,
            gcStart: gcStart
        )
        unlinkStale(stale, in: directory, kind: "log file")
    }

    /// Whether `directory/name` is a unix-socket filesystem entry — the
    /// INT-914 ownership test for orphan-attach GC. `lstat` (not `stat`) and
    /// a strict S_IFSOCK type check: an absent entry, a squatting regular
    /// file, or a symlink all read as NOT ours, which spares the candidate
    /// rather than authenticating a cross-profile kill.
    ///
    /// Deliberately an EXISTENCE test, never a liveness probe: only this
    /// profile's daemons ever create entries here, so even an entry left by a
    /// SIGKILLed daemon (no unlink on the way out) proves the targeted session
    /// belonged to this profile — and its orphaned attach client is exactly
    /// who this sweep exists to reap. Requiring a connectable listener instead
    /// would spare those crashes' clients forever, and against a same-user
    /// squatter a liveness check buys nothing (`bind()` costs no more than
    /// creating a dead socket). Only ever called with UUID-shaped names (no
    /// path traversal) from `reapOrphanAttachClients`.
    nonisolated static func sessionSocketExists(named name: String, in directory: String) -> Bool {
        var status = stat()
        guard lstat(directory + "/" + name, &status) == 0 else { return false }
        return (status.st_mode & S_IFMT) == S_IFSOCK
    }

    /// Enumerates `directory` and returns regular files whose name matches
    /// `predicate`, paired with mtime. Resource values come from the same
    /// enumeration pass (one stat per entry) and do not follow symlinks;
    /// requiring a regular file keeps a directory or symlink squatting a
    /// matching name out of candidacy. Returns nil when the directory cannot be
    /// enumerated (absent or IO error) — distinct from an empty result — so the
    /// caller can tell "scan failed" from "scanned, found nothing" (the
    /// restore-race metric must not report a false zero on a failed scan).
    /// Blocking FileManager IO on the cooperative pool — launch-once,
    /// .utility, O(directory entries); hop to a DispatchQueue if the launch
    /// scan ever stalls.
    nonisolated private static func candidateFiles(
        in directory: String,
        matching predicate: (String) -> Bool
    ) -> [DaemonGCPlan.FileCandidate]? {
        let directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: []
            )
        else { return nil }
        return entries.compactMap { url -> DaemonGCPlan.FileCandidate? in
            // A per-entry stat failure (file vanished mid-scan, permissions)
            // drops just that entry from both the sweep and the race metric —
            // benign and caught next launch. Deliberately NOT an abort: one
            // disappearing file must not cancel the whole sweep's deletions.
            guard predicate(url.lastPathComponent),
                let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                ),
                values.isRegularFile == true,
                let modified = values.contentModificationDate
            else { return nil }
            return DaemonGCPlan.FileCandidate(
                filename: url.lastPathComponent,
                modifiedEpoch: Int(modified.timeIntervalSince1970)
            )
        }
    }

    /// Unlinks the planned stale files by name under `directory`. `kind` labels
    /// the summary/error logs. Shared by the status and log sweeps.
    nonisolated private static func unlinkStale(
        _ stale: [String],
        in directory: String,
        kind: String
    ) {
        guard !stale.isEmpty else { return }
        var removed = 0
        for name in stale {
            // unlink(2), not FileManager.removeItem: refuses directories at
            // the syscall even if the entry changed type after the check
            // above, and unlinks a symlink itself rather than its target.
            if Darwin.unlink(directory + "/" + name) == 0 {
                removed += 1
            } else if errno != ENOENT {
                // ENOENT is the benign race: the file's own owner removed it
                // first — the desired end state, not an error.
                let errnoValue = errno
                log.error(
                    "\(kind, privacy: .public) GC unlink failed for \(name, privacy: .public): errno=\(errnoValue)"
                )
            }
        }
        log.info("daemon GC: removed \(removed)/\(stale.count) stale \(kind, privacy: .public)(s)")
    }
}
