import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
    static func runProcessQuery(
        arguments: [String],
        maxOutputBytes: Int
    ) async -> BoundedCommandResult {
        let runner = BoundedCommandRunner(
            executableCandidates: ["/bin/ps"],
            timeout: .seconds(2),
            maxOutputBytes: maxOutputBytes,
            environment: [:]
        )
        return await runner.runDetailed(arguments: arguments, inDirectory: "/")
    }

    nonisolated private static let killLog = Logger(subsystem: "awesomux.daemon", category: "kill")

    /// Fire-and-forget fan-out kill for daemon ids an explicit destroy just
    /// made unreachable. Kills are independent (one hung `amx kill` must not
    /// serialize the rest). Launch GC reaps only remote carriers unless the
    /// opt-in idle cap is on, so a surviving ordinary session keeps running
    /// until someone ends it. `amx kill` exits 0 even when a kill fails, so
    /// `onFailure` gets, on the main actor, the ids that could not be
    /// confirmed ended afterward: those may still be running.
    static func killSessionsDetached(
        _ ids: [TerminalSessionID],
        context: StaticString,
        onFailure: (@MainActor @Sendable ([TerminalSessionID]) -> Void)? = nil
    ) {
        guard !ids.isEmpty else { return }
        Task.detached(priority: .utility) {
            let live = await listSessionsResult() ?? []
            let failed = await withTaskGroup(of: TerminalSessionID?.self) { group in
                for id in ids {
                    let daemon = live.first { $0.id == id }
                    group.addTask {
                        _ = await killSession(id)
                        return await confirmSessionEnded(id, pids: [daemon?.pid, daemon?.daemonPID]) ? nil : id
                    }
                }
                return await group.reduce(into: [TerminalSessionID]()) { if let id = $1 { $0.append(id) } }
            }
            for id in failed {
                killLog.info("\(context, privacy: .public) kill unconfirmed sessionID=\(id.rawValue, privacy: .public)")
            }
            // Without the bundled amx no kill ran, so there is nothing to report.
            if let onFailure, !failed.isEmpty, bundledExecutableURL() != nil { await onFailure(failed) }
        }
    }

    /// EPERM means the pid exists but can't be signalled, so it is not confirmed gone.
    static func anyProcessAlive(_ pids: [Int32?]) -> Bool {
        pids.contains { pid in pid.map { kill($0, 0) == 0 || errno == EPERM } ?? false }
    }

    /// The daemon unlinks its socket as it handles Kill, but `--force` also
    /// deletes a live daemon's socket on any connect error, so wait for the
    /// pids too. 1.5 s covers zmx's 500 ms SIGHUP-to-SIGKILL grace.
    static func confirmSessionEnded(
        _ id: TerminalSessionID, pids: [Int32?], clock: any Clock<Duration> = ContinuousClock()
    ) async -> Bool {
        for _ in 0..<30 where !Task.isCancelled {
            if sessionSocketIsMissing(id), !anyProcessAlive(pids) { return true }
            try? await clock.sleep(for: .milliseconds(50))
        }
        return sessionSocketIsMissing(id) && !anyProcessAlive(pids)
    }

    /// `amx kill <id> --force`. Returns whether `amx` exited 0 — NOT a confirmed
    /// reap: zmx exits 0 even when the session was already gone or the underlying
    /// kill failed. The caller re-lists afterward to count daemons actually gone.
    static func killSession(_ id: TerminalSessionID) async -> Bool {
        guard TerminalSessionID.isValid(id.rawValue),
            let executableURL = bundledExecutableURL()
        else { return false }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(2),
            maxOutputBytes: 64 * 1024,
            environment: bridgeProcessEnvironment()
        )
        // Exit status alone matters for kill; ignore stdout, but still require a
        // clean exit (timeout / missing binary / nonzero exit → false).
        switch await runner.runDetailed(
            arguments: ["kill", id.rawValue, "--force"],
            inDirectory: FileManager.default.currentDirectoryPath
        ) {
        case .success, .outputTruncated:
            return true
        default:
            return false
        }
    }

    /// The daemon identity a caller approved before asking for a kill.
    struct KillExpectation: Equatable, Sendable {
        let pid: Int32
        let createdEpoch: Int
        let daemonPID: Int32?
        let requireNoClients: Bool

        var arguments: [String] {
            var arguments = ["--expect-pid", String(pid), "--expect-created", String(createdEpoch)]
            if let daemonPID { arguments += ["--expect-daemon-pid", String(daemonPID)] }
            if requireNoClients { arguments.append("--expect-no-clients") }
            return arguments
        }
    }

    enum KillResult: Equatable, Sendable {
        /// `amx` exited 0. As with `killSession(_:)`, not proof the shell exited.
        case dispatched
        /// The id now names a different daemon, or a client attached since approval.
        case identityChanged
        case failed
    }

    /// amx's exit status when a verified kill refuses a changed daemon.
    static let killIdentityChangedExitStatus: Int32 = 3

    /// `amx kill <id> --force` with the approved identity: amx checks it and
    /// sends the kill on one daemon connection, so a daemon that replaced or
    /// changed since the caller's check is left running.
    static func killSession(_ id: TerminalSessionID, expecting expectation: KillExpectation) async -> KillResult {
        guard TerminalSessionID.isValid(id.rawValue),
            let executableURL = bundledExecutableURL()
        else { return .failed }
        let runner = BoundedCommandRunner(
            executableCandidates: [executableURL.path],
            timeout: .seconds(2),
            maxOutputBytes: 64 * 1024,
            environment: bridgeProcessEnvironment()
        )
        switch await runner.runDetailed(
            arguments: ["kill", id.rawValue, "--force"] + expectation.arguments,
            inDirectory: FileManager.default.currentDirectoryPath
        ) {
        case .success, .outputTruncated:
            return .dispatched
        case .nonZeroExit(killIdentityChangedExitStatus):
            return .identityChanged
        default:
            return .failed
        }
    }

    static var establishedSessionMetadata: TerminalBackendMetadata {
        TerminalBackendMetadata(rawValue: establishedMetadataRawValue)
    }

    /// Environment for spawned `amx list`/`kill`: scrub inherited zmx control
    /// vars and pin `ZMX_DIR` to awesoMux's own socket dir so these commands are
    /// scoped to our daemons only (the ownership boundary GC relies on).
    static func bridgeProcessEnvironment() -> [String: String] {
        cachedBridgeProcessEnvironment
    }

    /// Built once: `ProcessInfo.environment` rebuilds the whole dict on every
    /// access (documented hot-path trap, mirrored by `toolAugmentedEnvironment`
    /// elsewhere), and the bridge spawns subprocesses frequently. The inherited
    /// environment is process-stable, so snapshot the scrubbed/pinned result.
    private static let cachedBridgeProcessEnvironment: [String: String] = {
        var environment = ProcessInfo.processInfo.environment
        for key in scrubbedEnvironmentKeys {
            environment.removeValue(forKey: key)
        }
        environment["ZMX_DIR"] = cachedSocketDirectory
        environment["ZMX_DIR_MODE"] = socketDirectoryMode
        return environment
    }()

    static func shellQuote(_ value: String) -> String {
        guard !value.isEmpty else {
            return "''"
        }

        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
extension DaemonReapGuard.Target {
    var killExpectation: AmxBackend.KillExpectation {
        AmxBackend.KillExpectation(
            pid: pid, createdEpoch: createdEpoch, daemonPID: daemonPID, requireNoClients: requiresNoClients
        )
    }
}

enum AmxAttachMode: Hashable, Sendable {
    case createOrAttach(metadata: DaemonRecoveryMetadata)
    case existingOnly
}
