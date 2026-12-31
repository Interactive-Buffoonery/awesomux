import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
    /// `env -u` tokens shared by both attach-command overloads. The ZMX
    /// control vars and the `AMX_STATUS_*` pair are scrubbed on every attach:
    /// an awesoMux launched from inside another awesoMux pane inherits the
    /// parent instance's status file *and* its matching forgery token, and
    /// without the scrub a status-less attach would hand the daemon a stale
    /// pair that validates against the wrong instance. (In the status
    /// overload the scrub is followed by fresh assignments — `env` applies
    /// `-u` flags before `NAME=VALUE` arguments, so the assignment wins.)
    ///
    /// Scrub pane-scoped keys on SSH attaches so a permissive `SendEnv`
    /// can't transmit the local event channel. Local attaches must inherit
    /// these keys for agent hooks and health checks. `env -u` takes exact
    /// names, so enumerate the same `AgentRuntimeEnvironmentKey.paneScopedKeys`
    /// used for injection.
    ///
    /// Unsetting the Claude child session here supplements startup sanitation
    /// at the daemon boundary.
    static func environmentScrubTokens(remote: RemoteTarget?) -> [String] {
        var tokens = [
            "-u CLAUDE_CODE_CHILD_SESSION",
            "-u ZMX_SESSION",
            "-u ZMX_SESSION_PREFIX",
            "-u ZMX_LOG_MODE",
            "-u AMX_STATUS_FILE",
            "-u AMX_STATUS_TOKEN",
            "-u TERMINAL_BROWSER_TERMINAL_SOCKET",
            "-u AWESOMUX_SSH_MOUSE_RECOVERY",
        ]
        if remote != nil {
            tokens += AgentRuntimeEnvironmentKey.paneScopedKeys.map { "-u \($0)" }
        }
        return tokens
    }

    /// Shell-integration env tokens for the daemon-spawned shell (INT close-risk
    /// fix): libghostty's own shell injection never fires for the bridge because
    /// the surface child is `env … amx attach`, not a recognized shell, so the
    /// daemon's shell starts without ghostty integration and never emits OSC-133
    /// prompt marks — leaving `needs_confirm_quit` conservatively true forever.
    /// Mirrors ghostty's own per-shell mechanisms
    /// (vendor/ghostty/src/termio/shell_integration.zig):
    /// - zsh (`setupZsh`): point ZDOTDIR at the bundled integration dir and
    ///   preserve any pre-existing ZDOTDIR via GHOSTTY_ZSH_ZDOTDIR so the
    ///   integration .zshenv can chain back.
    /// - fish (`setupXdgDataDirs`): prepend the bundled integration dir to
    ///   XDG_DATA_DIRS; fish auto-loads `vendor_conf.d/*.fish` files found on
    ///   that path on startup, and the bundled script self-cleans both
    ///   XDG_DATA_DIRS and GHOSTTY_SHELL_INTEGRATION_XDG_DIR once loaded
    ///   (verified in vendor/ghostty/src/shell-integration/fish/vendor_conf.d/ghostty-shell-integration.fish),
    ///   so this carries the same no-leak-into-a-differently-typed-nested-shell
    ///   property the zsh gate below relies on.
    /// Every attach carries these, not just the first: a reattach that finds a
    /// stale socket forks a REPLACEMENT daemon from its own environment (zmx
    /// ensureSession recovery path), so the attach env is load-bearing there
    /// too. Gated on the effective $SHELL matching exactly — env left in a
    /// daemon of a DIFFERENT shell type would leak into any nested shell of
    /// the targeted type launched later (e.g. ZDOTDIR in a bash daemon leaking
    /// into a nested zsh). Local attaches only: a remote session's daemon
    /// spawns `ssh`, and the resources path doesn't exist on the far host.
    /// deliberate scope ceiling: bash/nu need argv rewriting zmx doesn't
    /// support (`--posix`+`ENV` / `--execute`); elvish is NOT the same shape as
    /// fish despite also using XDG_DATA_DIRS — per ghostty's own docs
    /// (vendor/ghostty/src/shell-integration/README.md, "Elvish" section),
    /// elvish does not auto-source its integration file the way fish does, the
    /// user must explicitly `use ghostty-integration` themselves, so env-only
    /// injection here would neither activate it nor get cleaned up.
    static func shellIntegrationEnvTokens(
        remote: RemoteTarget?,
        ghosttyResourcesDir: String?,
        inheritedZDOTDIR: String?,
        inheritedXDGDataDirs: String?,
        shellPath: String?
    ) -> [String] {
        guard remote == nil,
            let ghosttyResourcesDir, !ghosttyResourcesDir.isEmpty,
            let shellPath
        else { return [] }
        switch ShellRecognition.basename(shellPath) {
        case "zsh":
            var tokens = [
                shellQuote("ZDOTDIR=" + ghosttyResourcesDir + "/shell-integration/zsh"),
                shellQuote("AWESOMUX_SSH_MOUSE_RECOVERY=1"),
            ]
            if let inheritedZDOTDIR {
                tokens.append(shellQuote("GHOSTTY_ZSH_ZDOTDIR=" + inheritedZDOTDIR))
            }
            return tokens
        case "fish":
            let integrationDir = ghosttyResourcesDir + "/shell-integration"
            return [
                shellQuote("GHOSTTY_SHELL_INTEGRATION_XDG_DIR=" + integrationDir),
                shellQuote("XDG_DATA_DIRS=" + prependedXDGDataDirs(integrationDir, inherited: inheritedXDGDataDirs)),
            ]
        default:
            return []
        }
    }

    /// Mirrors ghostty's own `internal_os.prependEnv` exactly
    /// (vendor/ghostty/src/os/env.zig): an ABSENT XDG_DATA_DIRS falls back to
    /// the freedesktop base-dir spec default before prepending, but an
    /// EXPLICITLY EMPTY one is treated as "nothing to prepend onto" and
    /// returns the new value alone — no trailing delimiter, no default
    /// substituted. These are different cases (nil vs. "") and ghostty
    /// itself does not conflate them.
    private static func prependedXDGDataDirs(_ integrationDir: String, inherited: String?) -> String {
        let current = inherited ?? "/usr/local/share:/usr/share"
        return current.isEmpty ? integrationDir : integrationDir + ":" + current
    }

    /// Shared managed connection profile; authentication stays with OpenSSH.
    static func sshMultiplexingOptions() -> [String] {
        [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=" + sshControlPath(),
            "-o", "ControlPersist=60",
        ]
    }

    /// The environment-wrapped SSH command appended after `attach <id>` for a remote pane. Each
    /// token is shell-quoted by the caller. Transport only — no credentials
    /// (ADR-0022).
    static func sshTailTokens(
        for remote: RemoteTarget,
        remoteCommand: String? = nil
    ) -> [String] {
        // The helper keeps xterm-ghostty only for hosts the user set up (#760);
        // every other host, and any other TERM, gets the portable definition.
        let launcher =
            sshTerminalHelperPath.map { [shellExecutablePath, $0, "--portable"] }
            ?? [envExecutablePath, "TERM=xterm-256color", "ssh"]
        var tokens =
            launcher + sshMultiplexingOptions() + [
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=15",
            ]
        if remoteCommand != nil {
            // Supplying a command disables ssh's automatic TTY allocation.
            // The managed session must remain an interactive login shell, so
            // force a remote PTY when the bridge injects its env wrapper.
            tokens.append("-t")
        }
        tokens.append("--")
        tokens.append(remote.sshDestination)
        if let remoteCommand {
            tokens.append(remoteCommand)
        }
        return tokens
    }

    static var hasTerminalSetupHelper: Bool { sshTerminalHelperPath != nil }

    /// The shell command that offers xterm-ghostty setup for `remote`, or nil
    /// when the bundled helper is missing.
    static func terminalSetupCommand(for remote: RemoteTarget) -> String? {
        guard let helper = sshTerminalHelperPath else { return nil }
        let tokens =
            [shellExecutablePath, helper, "--setup-terminfo"] + sshMultiplexingOptions() + ["--", remote.sshDestination]
        return tokens.map(shellQuote).joined(separator: " ")
    }

    /// `awesomux-ssh` from this app's own shell integration, run through
    /// `/bin/sh` because Ghostty installs resources without the executable bit.
    /// Read from the bundle, not the inherited environment, so test runs inside
    /// an awesoMux pane don't pick up the installed app's helper.
    private static let sshTerminalHelperPath: String? = {
        guard let resources = Bundle.main.resourcePath else { return nil }
        let path = resources + "/ghostty/shell-integration/awesomux-ssh"
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }()

    /// The backend ships beside the app's main executable in `Contents/MacOS`,
    /// the same convention as `awesoMuxAgentHook`.
    static func bundledExecutableURL() -> URL? {
        cachedBundledExecutableURL
    }

    /// Resolved once at first use. The bundle layout can't change in-place for a
    /// running .app — Sparkle-style updates relaunch the process — so the
    /// `isExecutableFile` stat is wasted work to repeat on every `queryCwd`.
    private static let cachedBundledExecutableURL: URL? = {
        guard
            let url = Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent(executableName),
            FileManager.default.isExecutableFile(atPath: url.path)
        else {
            return nil
        }
        return url
    }()

    /// Which integration-tree probe path gates injection for a given `$SHELL`
    /// basename. zsh probes its own subdirectory directly (matches ghostty's
    /// `setupZsh`); fish probes the shell-integration parent dir — NOT a
    /// per-shell subdir — because fish applies its own `vendor_conf.d`
    /// subpath convention when scanning `XDG_DATA_DIRS` entries (matches
    /// ghostty's `setupXdgDataDirs`, which never probes a per-shell path
    /// either). Any other shell (including elvish — see the scope-ceiling
    /// note on `shellIntegrationEnvTokens`) returns nil: no injection, no
    /// probe.
    private static func shellIntegrationProbeSuffix(forShellNamed shellName: String?) -> String? {
        switch shellName {
        case "zsh": return "/shell-integration/zsh"
        case "fish": return "/shell-integration"
        default: return nil
        }
    }

    struct ShellIntegrationInputs {
        let ghosttyResourcesDir: String?
        let inheritedZDOTDIR: String?
        let inheritedXDGDataDirs: String?
        let shellPath: String?
    }

    /// Env-derived inputs for shellIntegrationEnvTokens, resolved at attach
    /// time (post app-init sanitization). The resources dir is forwarded only
    /// when the integration subtree for the effective $SHELL actually exists
    /// — ghostty's own setup routines probe before pinning, and pointing e.g.
    /// ZDOTDIR at a missing dir makes zsh skip the user's dotfiles entirely
    /// (a silently worse failure than missing OSC-133). Not cached: attach
    /// commands assemble at surface-creation frequency, not per-frame.
    static func shellIntegrationInputs(
        from environment: [String: String],
        fileExists: (String) -> Bool = { path in
            // Mirrors ghostty's own probes (setupZsh/setupXdgDataDirs both use
            // openDirAbsolute, not a plain existence check): a regular file
            // squatting on the expected directory path should fail the probe,
            // not silently pass and produce env vars fish/zsh can never load
            // or clean up.
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            return exists && isDirectory.boolValue
        }
    ) -> ShellIntegrationInputs {
        var resourcesDir = environment["GHOSTTY_RESOURCES_DIR"]
        let shellName = environment["SHELL"].map(ShellRecognition.basename)
        let probeSuffix = shellIntegrationProbeSuffix(forShellNamed: shellName)
        let integrationDirExists: Bool = {
            guard let dir = resourcesDir, !dir.isEmpty, let probeSuffix else { return false }
            return fileExists(dir + probeSuffix)
        }()
        if !integrationDirExists {
            resourcesDir = nil
        }
        return ShellIntegrationInputs(
            ghosttyResourcesDir: resourcesDir, inheritedZDOTDIR: environment["ZDOTDIR"],
            inheritedXDGDataDirs: environment["XDG_DATA_DIRS"], shellPath: environment["SHELL"]
        )
    }

    static func attachCommand(
        for sessionID: TerminalSessionID,
        status: AmxStatusChannel? = nil,
        remote: RemoteTarget? = nil,
        remoteSessionName: RemoteSessionName? = nil,
        mode: AmxAttachMode = .createOrAttach(
            metadata: .init(
                workspaceTitle: nil, paneTitle: nil, groupID: nil, groupName: nil,
                groupRemote: nil, agentKind: nil))
    ) -> String? {
        guard let executableURL = bundledExecutableURL() else {
            return nil
        }
        let watchKeyFile = mode == .existingOnly ? nil : AmxWatchKey.prepareFile()
        let inputs = Self.shellIntegrationInputs(from: ProcessInfo.processInfo.environment)
        return attachCommand(
            executablePath: executableURL.path,
            sessionID: sessionID,
            socketDirectory: sessionSocketDirectory(),
            status: status,
            remote: remote,
            remoteSessionName: remoteSessionName,
            // If the key is unavailable, native reattach still works and may not create a daemon.
            mode: watchKeyFile == nil ? .existingOnly : mode,
            watchKeyFile: watchKeyFile,
            ghosttyResourcesDir: inputs.ghosttyResourcesDir,
            inheritedZDOTDIR: inputs.inheritedZDOTDIR,
            inheritedXDGDataDirs: inputs.inheritedXDGDataDirs,
            shellPath: inputs.shellPath
        )
    }
}
