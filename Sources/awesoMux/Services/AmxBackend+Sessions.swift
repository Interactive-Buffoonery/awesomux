import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
    /// OSC 7 belongs to the remote shell. The local foreground job's cwd
    /// can instead be the directory where the SSH client started.
    static func reportedCwd(_ sessionID: TerminalSessionID) async -> String? {
        guard TerminalSessionID.isValid(sessionID.rawValue),
            let executableURL = bundledExecutableURL()
        else { return nil }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(2),
            maxOutputBytes: 4 * 1024,
            environment: bridgeProcessEnvironment()
        )
        guard
            let data = await runner.runDetailed(
                arguments: ["reported-cwd", sessionID.rawValue],
                inDirectory: FileManager.default.currentDirectoryPath
            ).completeData, !data.isEmpty
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Queries the current working directory of the running daemon by running
    /// `amx cwd <sessionID>`. Returns the first nonempty trimmed line of stdout,
    /// or nil on empty output, nonzero exit, timeout, or missing binary.
    static func queryCwd(_ sessionID: TerminalSessionID) async -> String? {
        guard TerminalSessionID.isValid(sessionID.rawValue),
            let executableURL = bundledExecutableURL()
        else {
            return nil
        }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(1),
            maxOutputBytes: 4 * 1024,
            environment: bridgeProcessEnvironment()
        )
        guard
            let data = await runner.runDetailed(
                arguments: ["cwd", sessionID.rawValue],
                inDirectory: FileManager.default.currentDirectoryPath
            ).completeData, let output = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return Self.parseCwdOutput(output)
    }

    /// Extracts the cwd from raw `amx cwd` stdout.
    ///
    /// Returns the first nonempty line after trimming whitespace, or nil when
    /// the output is empty or whitespace-only. Extracted as a pure helper so it
    /// can be unit-tested without spawning the binary.
    ///
    /// The result flows to `updatePane` and a Finder reveal, so validate it as a
    /// plausible absolute path: an absolute prefix (relative paths are
    /// meaningless without the daemon's cwd), a sane length bound, no embedded
    /// NUL (which would truncate a C path downstream), and no bidi/zero-width
    /// codepoints (a click-to-open resolver now consumes this as a trusted
    /// base). A malformed line — daemon error text, a partial write — yields
    /// nil rather than a bogus cwd.
    static func parseCwdOutput(_ raw: String) -> String? {
        guard
            let candidate = raw.split(whereSeparator: \.isNewline)
                .lazy
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty })
        else {
            return nil
        }
        guard candidate.hasPrefix("/"),
            candidate.utf8.count <= 1024,
            !candidate.contains("\0")
        else {
            return nil
        }
        // A cwd carrying bidi/zero-width codepoints is either corrupt or
        // hostile; reject so this function's "plausible path" contract holds
        // for every caller, not just ones that re-fence.
        guard !MarkdownLinkIntercept.containsUnsafePathScalars(candidate) else {
            return nil
        }
        return candidate
    }

    static func sessionExists(_ sessionID: TerminalSessionID) async -> Bool {
        guard let executableURL = bundledExecutableURL() else {
            return false
        }

        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(1),
            // `list --short` output scales with the live-session count (~47 bytes
            // per ID line). Match `listSessions`'s 1 MB headroom so a large
            // session set can't truncate the list and make a live session read
            // as absent — which the legacy fallback would treat as a dead daemon
            // and respawn unnecessarily.
            maxOutputBytes: 1024 * 1024,
            environment: bridgeProcessEnvironment()
        )
        // Fail-closed on truncation: a capped short-list could omit a live
        // session id and look like a dead daemon, triggering an unnecessary
        // respawn in the legacy fallback.
        guard
            let data = await runner.runDetailed(
                arguments: ["list", "--short"],
                inDirectory: FileManager.default.currentDirectoryPath
            ).completeData,
            let output = String(data: data, encoding: .utf8)
        else {
            return false
        }

        return output.split(whereSeparator: \.isNewline)
            .contains { $0 == sessionID.rawValue }
    }

    /// Verbose `amx list`, parsed into `LiveDaemon`s. Empty on any failure —
    /// GC is best-effort cleanup, never launch-critical.
    static func listSessions() async -> [LiveDaemon] {
        await listSessionsResult() ?? []
    }

    static func setRecoveryMetadata(
        _ metadata: DaemonRecoveryMetadata,
        for sessionID: TerminalSessionID
    ) async -> Bool {
        guard TerminalSessionID.isValid(sessionID.rawValue), let executableURL = bundledExecutableURL()
        else { return false }
        let assignments = metadata.encodedLabelAssignments.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(2),
            maxOutputBytes: 4 * 1024,
            environment: bridgeProcessEnvironment()
        )
        if case .success = await runner.runDetailed(
            arguments: ["set", sessionID.rawValue] + assignments,
            inDirectory: FileManager.default.currentDirectoryPath
        ) {
            return true
        }
        return false
    }

    /// Diagnostics needs to distinguish an empty daemon list from an unavailable
    /// `amx` query so it can keep app-process data while naming the partial refresh.
    /// Existing GC callers deliberately retain their best-effort empty-array shape.
    static func listSessionsResult() async -> [LiveDaemon]? {
        guard let output = await listSessionsRawOutput() else { return nil }
        return DaemonGCPlan.parseAmxList(output)
    }

    /// Raw `amx list` stdout, or nil when the query itself failed. Exposed so
    /// the status-file sweep can apply `parseAmxListStrict` to the same single
    /// subprocess run the daemon reaper parses tolerantly.
    static func listSessionsRawOutput() async -> String? {
        guard let executableURL = bundledExecutableURL(), sessionNamesFitListFormat() else { return nil }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(2),
            maxOutputBytes: 1024 * 1024,
            environment: bridgeProcessEnvironment()
        )
        guard
            let data = await runner.runDetailed(
                arguments: ["list"],
                inDirectory: FileManager.default.currentDirectoryPath
            ).completeData, let output = String(data: data, encoding: .utf8), sessionNamesFitListFormat()
        else { return nil }
        return output
    }

    /// amx prints names verbatim. A filename can contain two complete list
    /// rows, which no text parser can distinguish from two real sessions.
    /// Check both sides of the query because it can remove stale sockets.
    private static func sessionNamesFitListFormat() -> Bool {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: sessionSocketDirectory())
            return !names.contains { $0.contains(where: \.isNewline) }
        } catch CocoaError.fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }

    /// Resource-bearing process snapshot for the local Diagnostics pane. `comm`
    /// is the executable path only; command arguments are intentionally absent.
    /// Uses `-xo` (current user only): diagnostics only groups this user's app,
    /// daemon, shell, and agent processes — not other UIDs' full process tables.
    static func currentDiagnosticsProcessSnapshot() async -> [DiagnosticsRawProcess]? {
        guard
            let data = await diagnosticsProcessRunner.runDetailed(
                arguments: ["-xo", "pid=,ppid=,%cpu=,rss=,comm="],
                inDirectory: "/"
            ).completeData, let output = String(data: data, encoding: .utf8)
        else { return nil }
        let snapshot = DiagnosticsProcessParser.parse(output)
        return snapshot.isEmpty ? nil : snapshot
    }

    /// `ps` snapshot of every process (`pid ppid comm`). Rooted at `/` with an
    /// empty environment so it can't inherit anything surprising.
    ///
    /// Returns `nil` (not `[]`) when `ps` fails, times out, or yields nothing
    /// parseable — the caller MUST distinguish "no process info" from "no
    /// children", because an empty snapshot would make every daemon look idle
    /// and reap live work. A successful `ps` always has many rows.
    static func currentProcessSnapshot() async -> [ProcEntry]? {
        guard
            let data = await runProcessQuery(
                arguments: ["-axo", "pid=,ppid=,comm="],
                maxOutputBytes: 4 * 1024 * 1024
            ).completeData, let output = String(data: data, encoding: .utf8)
        else { return nil }
        let snapshot = DaemonGCPlan.parseProcessSnapshot(output)
        return snapshot.isEmpty ? nil : snapshot
    }

    /// Process rows for a bounded PID shortlist. A non-zero `ps -p` exit means
    /// every requested process disappeared between discovery and confirmation,
    /// while query or parse failures remain `nil` so reap callers fail closed.
    static func processSnapshot(forPIDs pids: [Int32]) async -> [ProcEntry]? {
        guard !pids.isEmpty else { return [] }
        let pidList = pids.map(String.init).joined(separator: ",")
        let result = await runProcessQuery(
            arguments: ["-p", pidList, "-o", "pid=,ppid=,comm="],
            maxOutputBytes: 1024 * 1024
        )
        switch result {
        case .success(let data):
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            let snapshot = DaemonGCPlan.parseProcessSnapshot(output)
            return snapshot.isEmpty ? nil : snapshot
        case .nonZeroExit:
            return []
        case .executableNotFound, .spawnFailure, .timedOut, .outputTruncated, .outputNotDrained:
            return nil
        }
    }

    /// `daemon.pid` is the forkpty SHELL CHILD, not the daemon, so it must be
    /// resolved before classification: passing the shell pid inspects the
    /// SHELL's children instead of the daemon's, and a shell that exec'd an
    /// agent keeps its pid — so a detached session running live agent work
    /// reads as childless-and-idle and the reap path kills it.
    ///
    /// Unresolvable → BUSY. Idle is the reap-ward answer, so ambiguity must
    /// never land there.
    static func isIdle(_ daemon: LiveDaemon, snapshot: [ProcEntry]) -> Bool {
        guard let daemonPID = DaemonGCPlan.resolvedDaemonPID(daemon, in: snapshot) else { return false }
        return DaemonGCPlan.isIdle(daemonPID: daemonPID, in: snapshot)
    }

    /// Targeted confirm-pass query for orphan attach client GC
    /// (Interactive-Buffoonery/awesomux#183): `ps -p <pids>` restricted to a
    /// small candidate set, `args=` last so BSD `ps` doesn't truncate it to a
    /// computed column width (`etime=` is a safe fixed-width field to keep
    /// ahead of it). Unlike `currentProcessSnapshot()`, an empty result here
    /// is a real outcome — every candidate already exited between passes —
    /// not a signal `ps` failed. Switches on `BoundedCommandResult` directly
    /// (not `.completeData`) so that real outcome doesn't get logged as a
    /// failure by the caller: `ps -p` exits non-zero (`.nonZeroExit`,
    /// verified live) precisely when NONE of the requested pids are still
    /// alive, which maps to `[]`, not `nil` — `nil` is reserved for genuine
    /// query failure (timeout, spawn failure, undrained/truncated output).
    static func attachProcessSamples(forPIDs pids: [Int32]) async -> [DaemonGCPlan.AttachProcessSample]? {
        guard !pids.isEmpty else { return [] }
        let pidList = pids.map(String.init).joined(separator: ",")
        let result = await runProcessQuery(
            arguments: ["-p", pidList, "-o", "pid=,ppid=,etime=,args="],
            maxOutputBytes: 1024 * 1024
        )
        switch result {
        case .success(let data):
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            return DaemonGCPlan.parseAttachProcessSamples(output)
        case .nonZeroExit:
            return []
        case .executableNotFound, .spawnFailure, .timedOut, .outputTruncated, .outputNotDrained:
            return nil
        }
    }
}
