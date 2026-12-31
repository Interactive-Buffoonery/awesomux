import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
    /// Helpers never expand `~`, so capture the absolute home for
    /// `AWESOMUX_BRIDGE_STATE` and reuse successful results per destination.
    /// Keep this probe read-only. Opening a pane must not create a bridge
    /// directory on a host without a compatible helper.
    static func bridgeHomeResolutionCommand(controlPath: String, remote: RemoteTarget) -> String {
        let remoteScript = #"printf '%s' "$HOME""#
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(remoteScript)]
        )
    }

    /// The bridge environment carries only the state path, session and
    /// helper path. The token and socket change per attach and reach the
    /// host via stdin in `bridgeStateFileWriteCommand`.
    ///
    /// `remoteCommand` is deliberately NOT shell-quoted: it is an
    /// already-composed multi-token command line (`zmx attach <id>`, not one
    /// argv element), and quoting it would make `env` exec a single program
    /// literally named "zmx attach <id>". Callers own escaping any variable
    /// text inside it.
    static func bridgeEnvironmentPrefixedRemoteCommand(
        stateFilePath: String,
        session: TerminalSessionID,
        helperPath: String,
        remoteCommand: String,
        browserHelperPath: String? = nil
    ) -> String {
        var tokens = [
            shellQuote(envExecutablePath),
            // Belt-and-braces remote scrub of the LOCAL status pair. The outer
            // ssh attach command (`attachCommand`) already `-u`-scrubs these on
            // the crossing, but this prefix composes the remote-session command
            // independently, and a user `SendEnv AMX_STATUS_*` + server
            // `AcceptEnv AMX_STATUS_*` could still inject the local file/token
            // into the far session's environment. `env -u` strips them from
            // whatever this command inherits regardless of how they arrived, so
            // a remote agent can never read the local status channel's path or
            // forge its token. Exact names only — `env -u` cannot glob.
            "-u AMX_STATUS_FILE",
            "-u AMX_STATUS_TOKEN",
            "-u AWESOMUX_SSH_MOUSE_RECOVERY",
            shellQuote("AWESOMUX_BRIDGE_STATE=" + stateFilePath),
            shellQuote("AWESOMUX_BRIDGE_SESSION=" + session.rawValue),
            shellQuote("AWESOMUX_BRIDGE_HELPER=" + helperPath),
        ]
        if let browserHelperPath, !browserHelperPath.isEmpty {
            let wrapper = browserHelperPath as NSString
            let directory = wrapper.deletingLastPathComponent
            let executable = wrapper.lastPathComponent
            if browserHelperPath.hasPrefix("/"), !directory.isEmpty, !executable.isEmpty {
                // BROWSER is commonly parsed as a command line rather than an
                // executable path. A basename stays reliable when the remote
                // home contains spaces; the owner-only wrapper directory is
                // prepended to PATH as one shell word.
                tokens.append(shellQuote("PATH=" + directory) + ":\"$PATH\"")
                tokens.append(shellQuote("BROWSER=" + executable))
            }
        }
        return (tokens + [remoteCommand]).joined(separator: " ")
    }

    /// Builds the full local `amx attach ... ssh ...` command for a bridge-ready
    /// managed pane. Unlike `bridgeEnvironmentPrefixedRemoteCommand` alone,
    /// this places the env wrapper *after* the SSH destination so it executes
    /// on the managed target. Prefixing the local `amx` process only sets the
    /// variables on the SSH client; OpenSSH does not forward arbitrary client
    /// environment variables to the server.
    static func bridgeAttachCommand(
        executablePath: String,
        sessionID: TerminalSessionID,
        socketDirectory: String,
        status: AmxStatusChannel?,
        remote: RemoteTarget,
        stateFilePath: String,
        helperPath: String,
        browserHelperPath: String? = nil,
        watchKeyFile: URL? = nil,
        existingOnly: Bool = false
    ) -> String? {
        guard TerminalSessionID.isValid(sessionID.rawValue) else {
            return nil
        }

        var tokens =
            [shellQuote(envExecutablePath)]
            + environmentScrubTokens(remote: remote)
            + [
                shellQuote("ZMX_DIR=" + socketDirectory),
                shellQuote("ZMX_DIR_MODE=" + socketDirectoryMode),
            ]
        if let status {
            tokens += [
                shellQuote("AMX_STATUS_FILE=" + status.fileURL.path),
                shellQuote("AMX_STATUS_TOKEN=" + status.token),
            ]
        }
        tokens += [shellQuote(executablePath), "attach"]
        if existingOnly {
            tokens += ["--existing"]
        } else if let watchKeyFile {
            tokens += managedWatchKeyArguments(watchKeyFile)
        }
        tokens += [shellQuote(sessionID.rawValue)]

        let remoteShell = bridgeEnvironmentPrefixedRemoteCommand(
            stateFilePath: stateFilePath,
            session: sessionID,
            helperPath: helperPath,
            // `env` execs the expanded shell path directly. `exec` itself is a
            // shell builtin, not an executable, and would make env exit 127.
            remoteCommand: "\"$SHELL\" -l",
            browserHelperPath: browserHelperPath
        )
        tokens += sshTailTokens(for: remote, remoteCommand: remoteShell).map(shellQuote)
        return tokens.joined(separator: " ")
    }

    static func bridgeAttachCommand(
        for sessionID: TerminalSessionID,
        status: AmxStatusChannel?,
        remote: RemoteTarget,
        stateFilePath: String,
        helperPath: String,
        browserHelperPath: String? = nil,
        existingOnly: Bool
    ) -> String? {
        guard let executableURL = bundledExecutableURL() else {
            return nil
        }
        let watchKeyFile = existingOnly ? nil : AmxWatchKey.prepareFile()
        return bridgeAttachCommand(
            executablePath: executableURL.path,
            sessionID: sessionID,
            socketDirectory: sessionSocketDirectory(),
            status: status,
            remote: remote,
            stateFilePath: stateFilePath,
            helperPath: helperPath,
            browserHelperPath: browserHelperPath,
            watchKeyFile: watchKeyFile,
            existingOnly: existingOnly || watchKeyFile == nil
        )
    }

    static func managedWatchKeyArguments(_ file: URL) -> [String] {
        ["--managed-watch-key-file", shellQuote(file.path)]
    }

    /// Pure assembly of the ssh command for a pane whose persistence the REMOTE
    /// host owns. Used only as the direct-SSH fallback without bundled amx;
    /// normally attachCommand carries this SSH connection in a local daemon.
    ///
    /// That is why none of the local-daemon apparatus appears here. `ZMX_DIR` /
    /// `ZMX_DIR_MODE` pin the LOCAL socket directory and are meaningless to a
    /// zmx running on another machine; the `AMX_STATUS_*` channel reports into a
    /// local file no remote process can write; the shell-integration env points
    /// at a bundled ghostty resources dir that does not exist on the far host.
    /// The outer `env -u` prefix stays: it strips the pane-scoped agent keys and the status pair
    /// from the ssh CLIENT, so a promiscuous `SendEnv`/`AcceptEnv` pair can
    /// never carry this instance's side channel across (ADR-0022).
    ///
    /// The ssh client runs under a local `/bin/sh` rather than as the surface's
    /// own child so that its exit status can be written to `exitStatusFile`
    /// after it returns. `nil` attaches without a status file (minting failed);
    /// the pane still works, but every exit reads as a failure.
    static func remoteOwnedAttachCommand(
        remote: RemoteTarget,
        sessionName: RemoteSessionName,
        exitStatusFile: URL?
    ) -> String {
        let ssh = sshTailTokens(
            for: remote,
            remoteCommand: remoteBackendDiscoveryCommand(sessionName: sessionName)
        )
        .map(shellQuote)
        .joined(separator: " ")
        guard let exitStatusFile else {
            let tokens =
                [shellQuote(envExecutablePath)]
                + environmentScrubTokens(remote: remote)
                + [ssh]
            return tokens.joined(separator: " ")
        }
        let tokens =
            [shellQuote(envExecutablePath)]
            + environmentScrubTokens(remote: remote)
            + [
                shellQuote(shellExecutablePath),
                shellQuote("-c"),
                shellQuote(ssh + "; " + exitStatusReport(to: exitStatusFile)),
            ]
        return tokens.joined(separator: " ")
    }

    /// Writes the preceding command's exit status to `url`.
    ///
    /// A file, deliberately, and not an in-band terminal report. The pane's exit
    /// status has no other source — libghostty spawns through `/usr/bin/login`,
    /// which swallows the child's status (verified: `login -flpq $USER /bin/sh
    /// -c 'exit 7'` returns 0), and a direct-SSH pane has no `amx` status
    /// channel — but an OSC 133 report cannot be read back safely:
    ///
    /// - **Ordering.** A `write` completes before the writer exits, so the file
    ///   is guaranteed present when the child-exited action arrives. Terminal
    ///   bytes are only *sent* before exit; libghostty parses them on its own
    ///   reader thread, so the parsed result can land arbitrarily later than the
    ///   exit — unboundedly so after a large output burst.
    /// - **Correlation.** This path is unique per attach and only this wrapper
    ///   writes it. A far shell running ghostty/iTerm2 shell integration,
    ///   starship, or bash-preexec emits OSC 133 pairs of its own, and nothing
    ///   downstream could tell those from ours.
    /// - **Side effects.** An OSC 133 report rides libghostty's
    ///   `command_finished` action into the generic shell/agent completion
    ///   pipeline — clearing a live `.error`, latching shell idle, and speaking
    ///   accessibility announcements — none of which a transport teardown wants.
    private static func exitStatusReport(to url: URL) -> String {
        "printf %s \"$?\" > " + shellQuote(url.path)
    }

    /// Mints the file `remoteOwnedAttachCommand`'s wrapper writes its exit status
    /// to, pre-created 0600 in the user-only socket directory by the same helper
    /// that guards the `amx` status channel against squatting.
    ///
    /// One path per pane, removed and re-created rather than reused: a re-attach
    /// must never be able to read the previous incarnation's status, and a pane
    /// that is closed without ever exiting (app quit) would otherwise leave a
    /// file per attach behind. `O_EXCL` inside `prepare` means the re-create
    /// still refuses to adopt a file somebody else owns.
    static func makeRemoteOwnedExitStatusFile(for sessionID: TerminalSessionID) -> URL? {
        let fileURL = remoteOwnedExitStatusURL(for: sessionID)
        try? FileManager.default.removeItem(at: fileURL)
        guard AgentRuntimeEventFile.prepare(at: fileURL) else {
            return nil
        }
        return fileURL
    }

    static func remoteOwnedExitStatusURL(for sessionID: TerminalSessionID) -> URL {
        URL(fileURLWithPath: sessionSocketDirectory())
            .appendingPathComponent("\(sessionID.rawValue).exit")
    }

    /// Reads and removes a status file minted by `makeRemoteOwnedExitStatusFile`.
    /// Returns nil when the wrapper never wrote one — it was killed by a signal,
    /// or minting failed at attach time — which reads as a failed exit, the
    /// safe direction: the user gets the reconnect overlay rather than a pane
    /// that vanishes.
    ///
    /// Validates the descriptor rather than the path (`O_NOFOLLOW` plus an owner
    /// check on `fstat`) for the same reason `AgentRuntimeEventFile.truncate`
    /// does: a same-UID process can swap the file for a symlink in the window
    /// between mint and read.
    static func consumeRemoteOwnedExitStatus(at url: URL) -> Int16? {
        defer { try? FileManager.default.removeItem(at: url) }
        let fileDescriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileDescriptor >= 0 else { return nil }
        defer { close(fileDescriptor) }

        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0,
            (fileStatus.st_mode & S_IFMT) == S_IFREG,
            fileStatus.st_uid == geteuid()
        else {
            return nil
        }

        // A shell status is at most three digits; anything longer is not ours.
        var buffer = [UInt8](repeating: 0, count: 8)
        let count = buffer.withUnsafeMutableBytes { read(fileDescriptor, $0.baseAddress, 8) }
        guard count > 0,
            let text = String(bytes: buffer.prefix(count), encoding: .utf8)
        else {
            return nil
        }
        return Int16(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
