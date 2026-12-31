import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
    /// Where a macOS destination keeps `amx` when awesoMux is installed but
    /// nothing put the backend on `PATH` — the overwhelmingly common case, since
    /// the app ships `amx` inside its bundle and installs no shim.
    private static let remoteBundledBackendPaths = [
        "$HOME/Applications/awesoMux.app/Contents/MacOS/amx",
        "/Applications/awesoMux.app/Contents/MacOS/amx",
    ]

    /// The remote-side script that finds the backend and execs it, replacing the
    /// hand-entered executable path this used to require (#235).
    ///
    /// Two reasons a path had to be asked for, both handled here. `ssh host cmd`
    /// runs a NON-login shell, so a `PATH` exported from `~/.zprofile` or
    /// `~/.profile` — where a user-installed `amx`/`zmx` almost always lives —
    /// is not in scope; re-execing through `"$SHELL" -lc` puts it back. And a
    /// macOS destination running awesoMux has `amx` only inside the app bundle,
    /// which is on no `PATH` at all; those are checked after the login `PATH`,
    /// so an explicitly installed backend still wins.
    ///
    /// Written as a flat `&&`-chain rather than a `for` loop so it also parses
    /// under fish, which shares none of POSIX's loop syntax, and kept to ASCII
    /// because the remote locale that renders it is not ours to assume. It
    /// carries no single quotes, so the remote-shell quoting layer stays a
    /// plain wrap; the session name is `[A-Za-z0-9._-]` by construction and
    /// needs no quoting anywhere it is interpolated.
    ///
    /// A POSIX-family login shell is assumed. csh/tcsh accept neither `-lc`
    /// (csh takes `-l` only as its sole argument) nor `2>`-style redirection,
    /// so such a destination fails before any probe runs — as does one whose
    /// `$SHELL` is unset or a `nologin` stub. Both are documented limits of
    /// remote-owned panes rather than cases this string tries to cover.
    ///
    /// Internal rather than private so the tests can read the script itself:
    /// asserted through both quoting layers it is an unreviewable blob.
    static func remoteBackendDiscoveryCommand(sessionName: RemoteSessionName) -> String {
        remoteBackendDiscoveryCommand(action: .attach(sessionName))
    }

    enum RemoteBackendAction {
        case attach(RemoteSessionName)
        case list
        case kill(SSHSessionInventory.Session)
    }

    static func remoteBackendDiscoveryCommand(action: RemoteBackendAction) -> String {
        let arguments =
            switch action {
            case .attach(let name): "attach \(name.rawValue)"
            case .list: "list"
            case .kill(let session): "kill \(session.name.rawValue)"
            }
        // `| grep -q "^/"` is load-bearing, not belt-and-braces. `command -v`
        // reports shell FUNCTIONS and aliases as readily as files, and `exec`
        // resolves neither — it execve's a file found on PATH. A failed `exec`
        // then TERMINATES a non-interactive shell, so a name matching only a
        // function would take the whole `;`-chain with it: no zmx fallback, no
        // bundle fallback, not even the diagnostic below. An absolute path is
        // the one thing `command -v` prints for a real executable and not for a
        // function or alias, so requiring one keeps a wrapper in the user's
        // profile from swallowing every fallback — and the login shell sourced
        // here is exactly where such a wrapper lives.
        var clauses: [String] = []
        if case .list = action {
            // A child shell sees only an exported prefix, just as the backend does.
            clauses.append(
                "/bin/sh -c \"printf %s \\\"\(SSHSessionInventory.marker)\\$ZMX_SESSION_PREFIX\\\"; echo\""
            )
        }
        let backends =
            ["amx", "zmx"].map { (check: "command -v \($0) 2>/dev/null | grep -q \"^/\"", run: $0) }
            + remoteBundledBackendPaths.map { (check: "[ -x \"\($0)\" ]", run: "\"\($0)\"") }
        for backend in backends {
            if case .kill(let session) = action {
                // Stock zmx and older amx read these flags as more session names.
                // A verified kill prints nothing, so acknowledge it as the plain one does.
                let verifiedKill =
                    "\(backend.run) \(arguments) --expect-pid \(session.pid) --expect-created \(session.created)"
                    + " && echo \"killed session \(session.name.rawValue)\""
                clauses.append(
                    "\(backend.check) && \(backend.run) help 2>/dev/null | grep -e --expect-created >/dev/null"
                        + " && exec /bin/sh -c \(shellQuote(verifiedKill))"
                )
            }
            clauses.append("\(backend.check) && exec \(backend.run) \(arguments)")
        }
        clauses.append(
            "echo \"awesoMux: no amx or zmx found on this host."
                + " Install one, or reconnect without a remote session name.\" >&2"
        )
        // Use the shell's not-found status; every nonzero exit shows the reconnect overlay.
        clauses.append("exit 127")
        return "exec \"$SHELL\" -lc " + shellQuote(clauses.joined(separator: "; "))
    }

    /// `-O forward` gives the shared ControlMaster unambiguous ownership
    /// of the reverse forward. Cancel it on teardown with the same
    /// remote and local socket paths.
    static func bridgeReverseForwardCommand(
        controlPath: String,
        remote: RemoteTarget,
        channel: BridgeChannel
    ) -> String {
        reverseForwardControlCommand(
            controlPath: controlPath,
            remote: remote,
            operation: "forward",
            remoteSocketPath: channel.remoteSocketPath,
            localSocketPath: channel.localSocketPath
        )
    }

    /// Cancel the exact `remote:local` socket pair. A missing master or a
    /// rejected cancellation is harmless during teardown.
    static func bridgeReverseForwardCancelCommand(
        controlPath: String,
        remote: RemoteTarget,
        remoteSocketPath: String,
        localSocketPath: String
    ) -> String {
        reverseForwardControlCommand(
            controlPath: controlPath,
            remote: remote,
            operation: "cancel",
            remoteSocketPath: remoteSocketPath,
            localSocketPath: localSocketPath
        )
    }

    private static func reverseForwardControlCommand(
        controlPath: String,
        remote: RemoteTarget,
        operation: String,
        remoteSocketPath: String,
        localSocketPath: String
    ) -> String {
        // `-O <op>` is a control command to the master named by `-S`; `-R` adds
        // (or, with cancel, removes) the StreamLocal reverse forward. The
        // `remote:local` pair is a single ssh argument.
        let spec = shellQuote(remoteSocketPath + ":" + localSocketPath)
        let tokens = [
            "ssh",
            "-S", shellQuote(controlPath),
            "-O", operation,
            "-R", spec,
            // See bridgeExecCommand: `--` stops a `-`-prefixed
            // destination from being read as an ssh option (ADR-0021).
            "--",
            shellQuote(remote.sshDestination),
        ]
        return tokens.joined(separator: " ")
    }

    /// Remove only the exact minted path. A glob over the shared `/tmp`
    /// prefix could unlink a sibling pane's live socket.
    static func bridgeRemoteSocketRemoveCommand(
        controlPath: String,
        remote: RemoteTarget,
        remoteSocketPath: String
    ) -> String {
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: ["rm", "-f", shellQuote(remoteSocketPath)]
        )
    }

    /// Removes one remote bridge state file by its exact path, never a glob.
    /// The path is shared with successor attaches, so deletion is guarded by
    /// generation identity: teardown SSH round trips can suspend long enough
    /// for a close-then-reopen successor to publish at the same path. An
    /// unconditional removal would delete that successor's live file and
    /// silently kill its bridge until the next attach. `grep -qsF` for this
    /// generation's unique socket BASENAME (never the full path: JSONEncoder
    /// escapes `/` as `\/` inside the file, and the basename is slash-free
    /// and per-mint unique) makes the delete a no-op once a successor owns
    /// the file. The check and delete share the writer's bounded lock, closing
    /// the check-then-remove race with a successor's atomic publication. The
    /// basename is already argv-visible in the cancel/rm commands, so the guard
    /// leaks nothing new.
    static func bridgeStateFileRemoveCommand(
        controlPath: String,
        remote: RemoteTarget,
        stateFilePath: String,
        remoteSocketPath: String
    ) -> String {
        let script = bridgeStateFileRemoveRemoteScript(
            stateFilePath: stateFilePath,
            remoteSocketPath: remoteSocketPath
        )
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(script)]
        )
    }

    static func bridgeStateFileRemoveRemoteScript(
        stateFilePath: String,
        remoteSocketPath: String,
    ) -> String {
        let socketBasename = (remoteSocketPath as NSString).lastPathComponent
        let quotedState = shellQuote(stateFilePath)
        return "[ ! -e \(quotedState) ] || "
            + bridgeStateFileLockedRemoteScript(
                stateFilePath: stateFilePath,
                criticalSection: "grep -qsF -- \(shellQuote(socketBasename)) \(quotedState)"
                    + " && rm -f -- \(quotedState)"
            )
    }

    /// `[ -O ]` checks ownership without the app knowing the remote UID.
    /// Try GNU and BSD `stat` in turn for the octal mode that
    /// `bridgeAdmissionPassed` checks for owner-only permissions.
    static func bridgeRemoteSocketAdmissionCommand(
        controlPath: String,
        remote: RemoteTarget,
        remoteSocketPath: String
    ) -> String {
        let quoted = shellQuote(remoteSocketPath)
        let script =
            "if [ -S \(quoted) ] && [ -O \(quoted) ]; then "
            + "stat -c %a \(quoted) 2>/dev/null || stat -f %Lp \(quoted) 2>/dev/null; fi"
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(script)]
        )
    }

    /// Parses `bridgeRemoteSocketAdmissionCommand`'s stdout: admission passes
    /// only when the socket exists, is owned by the session user (the command
    /// emits nothing otherwise), AND its mode carries no group/world bits.
    /// Empty/garbled output fails closed — the standing fail-open-to-no-bridge
    /// posture means a rejected admission just degrades this attach.
    static func bridgeAdmissionPassed(statOutput: String) -> Bool {
        guard
            let line =
                statOutput
                .split(whereSeparator: \.isNewline)
                .lazy
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty }),
            let mode = Int(line, radix: 8)
        else {
            return false
        }
        return mode & 0o077 == 0
    }

    /// Runs the installed remote helper's `--version` over the shared master so
    /// the app can intersect its advertised proto set against its own.
    /// `--version` needs no bridge env — it only prints the protocols this
    /// helper build understands.
    static func bridgeHelperVersionCommand(
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String
    ) -> String {
        let remoteScript = shellQuote(helperPath) + " --version"
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(remoteScript)]
        )
    }

    static func browserHelperCheckCommand(
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String
    ) -> String {
        let wrapperPath = RemoteHelperInstaller.browserWrapperPath(helperPath: helperPath)
        let remoteScript = "test -x " + shellQuote(wrapperPath)
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(remoteScript)]
        )
    }

    /// Samples remote foreground-process liveness over the pane's existing SSH
    /// ControlMaster. The helper and session are each quoted as one remote-shell
    /// word; stdout is consumed by `RemoteLivenessProbe` under a 512-byte bound.
    static func bridgeHelperForegroundLivenessCommand(
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String,
        session: TerminalSessionID
    ) -> String {
        let remoteScript =
            shellQuote(helperPath) + " foreground-liveness --session "
            + shellQuote(session.rawValue)
        return bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(remoteScript)]
        )
    }
}
