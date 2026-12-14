import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

// MARK: - AmxStatusChannel

/// Per-attach side-channel descriptor for the `amx` daemon lifecycle feed.
///
/// `fileURL` is the JSONL file the daemon writes lifecycle events to (minted
/// unique per attach so a respawn never appends to a stale file).  `token` is a
/// forgery-guard value exported into the attach environment; the daemon embeds it
/// in every emitted event so the reader can reject stale or mis-routed writes.
///
/// Both values are minted by `AmxBackend.makeStatusChannel(for:)` and injected
/// into the child environment by `AmxBackend.attachCommand(for:status:)` as
/// `AMX_STATUS_FILE` and `AMX_STATUS_TOKEN`.
struct AmxStatusChannel: Equatable {
    let fileURL: URL
    let token: String
}

// MARK: -

/// Locator for the bundled `amx` persistent-session backend (the vendored zmx,
/// see [ADR-0011](../../../docs/adr/0011-persistent-session-daemon-command-bridge.md)).
///
/// `amx` ships beside the main executable in `Contents/MacOS` (staged by
/// `script/build_and_run.sh`). The command-bridge spawns `amx attach <id>` as a
/// surface's child instead of a login shell; `amx` is also the awesoMux-owned
/// seam for daemon queries (cwd, idle/`wait`, history) that should be sourced
/// out-of-band rather than scraped from forwarded OSC.
///
/// This type is intentionally just the locator; the attach/list/wait/history
/// command surface and the `TerminalSessionID` mapping land with the bridge
/// implementation (INT-561 Increment 2).
enum AmxBackend {
    static let executableName = "amx"
    private static let envExecutablePath = "/usr/bin/env"
    private static let shellExecutablePath = "/bin/sh"
    private static let establishedMetadataRawValue = "amx:v1:established"
    /// 0700 so the socket dir is user-only (zmx's default is 0750, group-readable).
    private static let socketDirectoryMode = "700"
    /// Inherited zmx control vars that must not leak into the bridge — `ZMX_DIR`
    /// and `ZMX_DIR_MODE` are set explicitly below, so only these are scrubbed.
    private static let scrubbedEnvironmentKeys: Set<String> = [
        "ZMX_SESSION",
        "ZMX_SESSION_PREFIX",
        "ZMX_LOG_MODE",
    ]

    /// Dedicated, per-user socket directory for awesoMux's daemons. Because
    /// `amx list`/`amx kill` are scoped to `ZMX_DIR`, GC can only ever see — and
    /// reap — daemons awesoMux itself created here; a user's hand-run `zmx`/`amx`
    /// sessions live in zmx's default dir and are invisible to us by construction.
    ///
    /// Placed directly under `$TMPDIR` (per-user, not world-writable — no `/tmp`
    /// squatting) and kept short on purpose: the socket path is `dir + "/" + name`
    /// and must fit `sockaddr_un` (~103 bytes on macOS). Under `$TMPDIR` the name
    /// budget stays ≥ the 46-byte `TerminalSessionID` cap, so UUID ids always fit.
    static func sessionSocketDirectory() -> String {
        cachedSocketDirectory
    }

    /// A failed lookup only proves absence when the socket path is missing.
    static func sessionSocketIsMissing(_ id: TerminalSessionID) -> Bool {
        var info = stat()
        return lstat(sessionSocketDirectory() + "/" + id.rawValue, &info) != 0 && errno == ENOENT
    }

    /// Where zmx writes per-session logs. Because awesoMux pins `ZMX_DIR` to the
    /// socket directory, zmx's `logDir` resolves to `ZMX_DIR/logs` (its
    /// `ZMX_DIR/logs` branch), so this is the sole log location for our daemons.
    static func sessionLogDirectory() -> String {
        cachedSocketDirectory + "/logs"
    }

    /// Computed once: `$TMPDIR` is process-stable, so re-deriving the path on
    /// every spawn just churns string work on the bridge hot path.
    private static let cachedSocketDirectory: String = {
        let path = AppRuntimeProfile.current.amxSocketDirectoryPath
        // Runs under the same `once` that publishes the path, so no caller can
        // have written into the directory yet.
        discardResidueOfPriorRun(at: path, profile: AppRuntimeProfile.current)
        return path
    }()

    /// A test process's socket directory is named for its pid, and a pid is
    /// unique among LIVE processes — so anything already in there was left by a
    /// run that has since exited, never by a peer we could be racing. Clearing
    /// it is what makes runs independent across pid reuse; `$TMPDIR` purging is
    /// not a bound on that, because pids can wrap well inside the purge window
    /// and a recycled pid would otherwise inherit the dead run's status files
    /// and bring #296 back.
    ///
    /// Deliberately inert for every other profile: those directories belong to a
    /// real app that may be running right now, and emptying one would take a
    /// live session's sockets with it.
    static func discardResidueOfPriorRun(at path: String, profile: AppRuntimeProfile) {
        guard case .test = profile else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Dedicated directory for ssh ControlMaster sockets — deliberately NOT the
    /// amx/zmx socket dir, which `amx list`/GC enumerate (a foreign %C socket
    /// there pollutes session state).
    ///
    /// Must be SHORT: `$TMPDIR` (`/var/folders/<hash>/T/…` = 60 bytes) leaves the
    /// final ControlPath at 102 bytes — under the 104-byte sockaddr_un limit, but
    /// ssh's `muxserver_listen` binds a *temporary* socket at `ControlPath` + `.`
    /// + 16 random chars first, which overflows to 119 bytes, so `unix_listener`
    /// fails and ssh exits with no session at all (INT-766). A short `/tmp` dir
    /// keeps the whole budget — dir + `/%C` + `.tmpsuffix` + NUL — well under 104.
    ///
    /// SECURITY: the socket placed here grants master access to the authenticated
    /// ssh connection (remote command execution), so the directory must not be
    /// hijackable. The dir is STABLE and lives under `$HOME` (`~/.awesomux/ssh`,
    /// OpenSSH's own `ControlPath ~/.ssh/sockets/%C` convention): unlike the
    /// earlier per-launch `mkdtemp` under world-writable `/tmp`, the parent is
    /// user-owned, so no other local user can pre-create or symlink the path.
    /// Stability is load-bearing, not just tidy (INT-698 live-smoke finding #8):
    /// a reattached pane's inner ssh — held alive by the persistent local zmx
    /// session — rides the ControlPath it was SPAWNED with. With a per-launch
    /// random dir, a relaunched app's bridge preflight forwarded through a fresh
    /// throwaway master that idled out at `ControlPersist=60` and silently took
    /// the forward (and the bridge) with it. One stable path means every launch,
    /// reattach, and preflight converge on the same `%C` master.
    ///
    /// Creation still verifies before trusting (lstat: real dir, not a symlink,
    /// owned by us, no group/world bits) and falls back to the old `mkdtemp`
    /// primitive on any doubt — degraded-but-safe, exactly the posture the
    /// mkdtemp design had.
    static func sshControlDirectory() -> String {
        cachedSSHControlDirectory
    }

    private static let cachedSSHControlDirectory: String = {
        let stable = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".awesomux/" + AppRuntimeProfile.current.sshControlDirectoryName)
        try? FileManager.default.createOwnerOnlyDirectory(
            at: URL(fileURLWithPath: stable, isDirectory: true)
        )
        // createDirectory is a no-op on an existing path (it never re-applies
        // 0700 or checks what the path IS), so verify before trusting: a real
        // directory, not a symlink, owned by this uid, no group/world access.
        var status = stat()
        if lstat(stable, &status) == 0,
            (status.st_mode & S_IFMT) == S_IFDIR,
            status.st_uid == geteuid(),
            (status.st_mode & 0o077) == 0
        {
            return stable
        }

        // Verification failed (hostile or corrupted `~/.awesomux`): fall back to
        // the unpredictable per-launch primitive. Bridge forwards won't survive
        // an app relaunch in this mode (finding #8), but the transport is safe —
        // which is the priority when $HOME itself can't be trusted.
        var template = Array("/tmp/awesomux-ssh-XXXXXX".utf8CString)
        let created = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        if let created {
            return created
        }
        // mkdtemp failed too (e.g. /tmp unwritable): the OS-isolated per-user
        // `$TMPDIR`. It may be long enough that the sockaddr_un guard below
        // trips and ssh drops the shared ControlMaster — but that degradation
        // is safe, which is the priority when both $HOME and /tmp are broken.
        let fallback = (NSTemporaryDirectory() as NSString).appendingPathComponent("awesomux-ssh")
        try? FileManager.default.createOwnerOnlyDirectory(
            at: URL(fileURLWithPath: fallback, isDirectory: true)
        )
        return fallback
    }()

    /// macOS `sockaddr_un.sun_path` is 104 bytes, NUL-terminated (`<sys/un.h>`).
    /// Past that budget ssh does NOT degrade gracefully: setting up the
    /// ControlMaster fails and the whole `ControlMaster=auto` session exits
    /// without opening a shell (INT-766). `%C` expands to a fixed 40-char hex
    /// connection hash, and — critically — `muxserver_listen` first binds a
    /// TEMPORARY path of `ControlPath` + `.` + 16 random chars (17 bytes) before
    /// renaming to the final path, so the budget must reserve that suffix too or
    /// a ControlPath that "fits" still overflows during master setup.
    private static let sshControlPathHashWidth = 40
    /// `.` + 16 random chars appended by OpenSSH `muxserver_listen` for the
    /// pre-rename temporary control socket. Must be reserved in the budget.
    private static let sshControlPathTempSuffixWidth = 17
    /// Shared with `BridgeChannel`'s remote-socket-path budget check — one
    /// definition of the macOS `sockaddr_un` limit, not two drifting copies.
    static let sockaddrUnPathLimit = 104
    private static let logger = Logger(
        subsystem: "awesomux.amx",
        category: "ssh-control-path"
    )
    private static let diagnosticsProcessRunner = BoundedCommandRunner(
        executableCandidates: ["/bin/ps"],
        timeout: .seconds(2),
        maxOutputBytes: 4 * 1024 * 1024,
        environment: [:]
    )

    /// ControlMaster socket path for remote panes. `%C` (ssh's 40-char
    /// connection hash) is fixed-length and fits the sockaddr_un budget in the
    /// short dedicated dir above.
    static func sshControlPath() -> String {
        let directory = sshControlDirectory()
        // +1 separator, + the pre-rename temp suffix ssh actually binds, +1 NUL.
        let estimatedLength =
            directory.utf8.count + 1
            + sshControlPathHashWidth + sshControlPathTempSuffixWidth + 1
        if estimatedLength > sockaddrUnPathLimit {
            logger.warning(
                "ssh ControlPath temp-socket length \(estimatedLength, privacy: .public) exceeds the \(Self.sockaddrUnPathLimit, privacy: .public)-byte sockaddr_un limit; ControlMaster setup will fail and remote panes will not open"
            )
            // deliberate scope: fail loud in dev where it's cheap to notice; never
            // crash a release build — a warning plus the degraded path beats a
            // crash, and the short /tmp dir keeps this branch unreachable.
            #if DEBUG
                assertionFailure("ssh ControlPath is too long for sockaddr_un — shorten sshControlDirectory()")
            #endif
        }
        return "\(directory)/%C"
    }

    /// `env -u` tokens shared by both attach-command overloads. The ZMX
    /// control vars and the `AMX_STATUS_*` pair are scrubbed on every attach:
    /// an awesoMux launched from inside another awesoMux pane inherits the
    /// parent instance's status file *and* its matching forgery token, and
    /// without the scrub a status-less attach would hand the daemon a stale
    /// pair that validates against the wrong instance. (In the status
    /// overload the scrub is followed by fresh assignments — `env` applies
    /// `-u` flags before `NAME=VALUE` arguments, so the assignment wins.)
    ///
    /// The `AWESOMUX_*` pane-scoped keys are scrubbed only when the attach
    /// crosses ssh (spec "Security analysis": "the ssh command scrubs
    /// AWESOMUX_AGENT_EVENT_FILE, AWESOMUX_AGENT_*, and AMX_STATUS_*" —
    /// stripping the local ssh client's environment is what stops a
    /// promiscuous `SendEnv` from ever transmitting the local event channel).
    /// They must NOT be scrubbed for a local attach: the pane shell the
    /// daemon spawns inherits its environment through this very command, and
    /// the local agent hook reads `AWESOMUX_AGENT_EVENT_FILE` (and the
    /// health check requires the full pane-scoped set) from that inherited
    /// environment — an unconditional scrub would sever the local agent
    /// side channel. `env -u` takes exact names only — no globs — so the
    /// spec's `AWESOMUX_AGENT_*` is enumerated via
    /// `AgentRuntimeEnvironmentKey.paneScopedKeys`, the app's own definition
    /// of every pane-scoped key it injects (a future key added there is
    /// scrubbed here automatically). The Claude child-session unset is
    /// defense in depth for daemon boundaries; app startup sanitation is the
    /// primary fresh-pane boundary.
    private static func environmentScrubTokens(remote: RemoteTarget?) -> [String] {
        var tokens = [
            "-u CLAUDE_CODE_CHILD_SESSION",
            "-u ZMX_SESSION",
            "-u ZMX_SESSION_PREFIX",
            "-u ZMX_LOG_MODE",
            "-u AMX_STATUS_FILE",
            "-u AMX_STATUS_TOKEN",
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
    private static func shellIntegrationEnvTokens(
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
    private static func sshTailTokens(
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
    ) -> (
        ghosttyResourcesDir: String?,
        inheritedZDOTDIR: String?,
        inheritedXDGDataDirs: String?,
        shellPath: String?
    ) {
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
        return (
            resourcesDir, environment["ZDOTDIR"], environment["XDG_DATA_DIRS"], environment["SHELL"]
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

    /// Pure assembly of the `/bin/sh -c` string libghostty runs for the bridge.
    /// Split out from `bundledExecutableURL()` so the security-sensitive shell
    /// construction — the zmx control-env scrub, the explicit `ZMX_DIR` pin,
    /// single-quote escaping, and the defense-in-depth id revalidation — is
    /// unit-testable without a real `amx` beside the test runner. Returns nil if
    /// the id fails validation (it can't via a constructed `TerminalSessionID`,
    /// but the guard is the last line if that invariant ever regresses).
    static func attachCommand(
        executablePath: String,
        sessionID: TerminalSessionID,
        socketDirectory: String,
        status: AmxStatusChannel? = nil,
        remote: RemoteTarget? = nil,
        remoteSessionName: RemoteSessionName? = nil,
        mode: AmxAttachMode = .createOrAttach(
            metadata: .init(
                workspaceTitle: nil, paneTitle: nil, groupID: nil, groupName: nil,
                groupRemote: nil, agentKind: nil)),
        watchKeyFile: URL? = nil,
        ghosttyResourcesDir: String? = nil,
        inheritedZDOTDIR: String? = nil,
        inheritedXDGDataDirs: String? = nil,
        shellPath: String? = nil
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
        tokens += shellIntegrationEnvTokens(
            remote: remote,
            ghosttyResourcesDir: ghosttyResourcesDir,
            inheritedZDOTDIR: inheritedZDOTDIR,
            inheritedXDGDataDirs: inheritedXDGDataDirs,
            shellPath: shellPath
        )
        tokens += [shellQuote(executablePath), "attach"]
        switch mode {
        case .createOrAttach(let metadata):
            let labels = (remoteSessionName == nil ? metadata : .remoteCarrier)
                .encodedLabelAssignments.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            tokens += ["--labels", shellQuote(labels)]
            if let watchKeyFile { tokens += managedWatchKeyArguments(watchKeyFile) }
        case .existingOnly:
            tokens += ["--existing"]
        }
        tokens += [shellQuote(sessionID.rawValue)]
        if let remote {
            if let remoteSessionName {
                // Status belongs to the attach client, never the SSH child.
                // Every recreate receives this same command instead of a shell.
                tokens +=
                    [shellQuote(envExecutablePath), "-u", "ZMX_DIR", "-u", "ZMX_DIR_MODE"]
                    + environmentScrubTokens(remote: remote)
                tokens += sshTailTokens(
                    for: remote,
                    remoteCommand: remoteBackendDiscoveryCommand(sessionName: remoteSessionName)
                ).map(shellQuote)
            } else {
                tokens += sshTailTokens(for: remote).map(shellQuote)
            }
        }
        return tokens.joined(separator: " ")
    }

    /// Mints a fresh per-attach status side-channel and pre-creates its file.
    ///
    /// The file path is unique per call (token bytes embedded in the name) so a
    /// respawn never appends to a stale file. The token is 16 bytes of
    /// crypto-random data expressed as a 32-char lowercase hex string — no
    /// shell-special characters.
    ///
    /// Returns nil if the file can't be created securely. We pre-create it via
    /// `AgentRuntimeEventFile.prepare(at:)` — `O_CREAT | O_EXCL`, owner
    /// validation, `fchmod 0600` on the descriptor — for two reasons:
    /// (1) it closes a same-UID pre-squat/forge window before the daemon opens
    /// the path, and (2) the watcher's `O_EVTONLY` arm silently no-ops on a
    /// missing file, so at attach time (before the daemon writes anything) the
    /// watcher would never arm and the session would lose its status feed. With
    /// the file present up front the watcher always arms. nil → the caller
    /// attaches without a status channel and falls back to the legacy exit path.
    static func makeStatusChannel(for sessionID: TerminalSessionID) -> AmxStatusChannel? {
        // 16 bytes = two random UInt64 values → 32 hex chars.
        var rng = SystemRandomNumberGenerator()
        let hi = UInt64.random(in: .min ... .max, using: &rng)
        let lo = UInt64.random(in: .min ... .max, using: &rng)
        let token = String(format: "%016llx%016llx", hi, lo)
        // Embed a token prefix in the filename so the file is unique per attach.
        let filename = "\(sessionID.rawValue)-\(token.prefix(8)).status.jsonl"
        let fileURL = URL(fileURLWithPath: sessionSocketDirectory())
            .appendingPathComponent(filename)
        guard AgentRuntimeEventFile.prepare(at: fileURL) else {
            return nil
        }
        return AmxStatusChannel(fileURL: fileURL, token: token)
    }

    // MARK: - Bridge attach assembly (INT-698 D1)

    /// The exec-channel command's result: a shell command to run over the
    /// shared ControlMaster and the JSON payload to pipe on its **stdin**.
    /// Declared as a value (not executed here) so the caller — the attach
    /// sequence, which owns the injected exec-channel closure — decides how
    /// and when to actually open the channel; this type only describes what
    /// to run and what to feed it.
    struct BridgeStateFileWrite: Sendable, Equatable {
        let command: String
        let stdinData: Data
    }

    /// Protocol string this app build offers in the bridge state file's
    /// `proto` field. Declared independently from
    /// `BridgeConnectionSupervisor.supportedProtocols` for the same reason
    /// that type documents: the wire is the contract, not shared Swift code.
    static let bridgeProtocolVersion = "awesomux-bridge-v1"

    /// Pure assembly of the exec-channel command that atomically replaces
    /// the remote bridge state file (spec: "The bridge state file"). Secrets
    /// (`token`, the current `socket`) travel on **stdin**, never argv or a
    /// remote command line; the temp name is a fresh 8-byte-random suffix
    /// per call — never a shared fixed `.tmp` name — so two overlapping
    /// writers for different attaches can never corrupt each other's temp
    /// file. Publication shares a bounded per-state-file lock with guarded
    /// deletion so a stale cleanup cannot unlink a successor between identity
    /// check and removal. Returns nil only if `channel.stateFilePath` isn't absolute,
    /// which `BridgeChannel.mint` already guarantees for any channel this
    /// app minted itself.
    static func bridgeStateFileWriteCommand(
        controlPath: String,
        remote: RemoteTarget,
        channel: BridgeChannel
    ) -> BridgeStateFileWrite? {
        guard channel.stateFilePath.hasPrefix("/") else {
            return nil
        }
        let stateFile = BridgeStateFile(
            proto: bridgeProtocolVersion,
            gen: channel.gen,
            socket: channel.remoteSocketPath,
            token: channel.token
        )
        // `BridgeStateFile` is a flat String/Int struct — encode failure has
        // no realistic path; `try?` just folds the impossible case into the
        // same nil as the path-shape guard above rather than pretending it
        // deserves its own error channel.
        guard let stdinData = try? JSONEncoder().encode(stateFile) else {
            return nil
        }

        guard let remoteScript = bridgeStateFileWriteRemoteScript(channel: channel) else {
            return nil
        }
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                // `--` ends option parsing so a destination that begins with `-`
                // (a hostile saved target like `-oProxyCommand=…`) can never be
                // read as an ssh option — the ADR-0021 submitted-target lesson.
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(remoteScript),
            ]
        return BridgeStateFileWrite(command: tokens.joined(separator: " "), stdinData: stdinData)
    }

    static func bridgeStateFileWriteRemoteScript(channel: BridgeChannel) -> String? {
        guard channel.stateFilePath.hasPrefix("/") else { return nil }
        // mkdir targets the state file's own parent, not a `~` respelling:
        // the spec's `~` is display shorthand for the captured absolute home,
        // and re-expanding `~` remotely could diverge from the captured value.
        let bridgeDirectory = (channel.stateFilePath as NSString).deletingLastPathComponent
        let quotedDirectory = shellQuote(bridgeDirectory)
        let criticalSection =
            "bridge_state_lock_tmp=$(mktemp "
            + shellQuote(bridgeDirectory + "/.bridge-state.XXXXXXXX") + ")"
            + " && cat > \"$bridge_state_lock_tmp\""
            + " && chmod 600 \"$bridge_state_lock_tmp\""
            + " && mv \"$bridge_state_lock_tmp\" " + shellQuote(channel.stateFilePath)
            + " && bridge_state_lock_tmp="
        // Same two `stat` spellings as `bridgeRemoteSocketAdmissionCommand`:
        // GNU (`-c`) first, BSD (`-f`) as the fallback. `-f` alone would mean
        // "stat the filesystem" on a GNU target, so a Linux remote would be
        // comparing filesystem trivia against the uid. Both substitutions fail
        // closed — an empty or unparseable capture matches neither `$(id -u)`
        // nor `700`, and a pair that both fail breaks the `&&` chain outright.
        return "umask 077; mkdir -p " + quotedDirectory
            + " && owner=$(stat -c %u " + quotedDirectory + " 2>/dev/null"
            + " || stat -f %u " + quotedDirectory + " 2>/dev/null)"
            + " && mode=$(stat -c %a " + quotedDirectory + " 2>/dev/null"
            + " || stat -f %Lp " + quotedDirectory + " 2>/dev/null)"
            + " && [ \"$owner\" = \"$(id -u)\" ] && [ \"$mode\" = 700 ]"
            + " && "
            + bridgeStateFileLockedRemoteScript(
                stateFilePath: channel.stateFilePath,
                criticalSection: criticalSection
            )
    }

    static func bridgeStateFileLockedRemoteScript(
        stateFilePath: String,
        criticalSection: String
    ) -> String {
        bridgeStateFileLockPrelude(stateFilePath: stateFilePath)
            + " && { bridge_state_lock_status=0; { " + criticalSection
            + "; } || bridge_state_lock_status=$?"
            + "; trap - EXIT HUP INT TERM"
            + "; cleanup_bridge_state_lock"
            + "; [ \"$bridge_state_lock_status\" -eq 0 ]; }"
    }

    private static func bridgeStateFileLockPrelude(stateFilePath: String) -> String {
        let lockDirectory = stateFilePath + ".lock"
        // A newly created parent is briefly ownerless until its lease child is
        // published. Contenders must treat that state as an in-progress owner,
        // never remove it: stealing the empty parent can let both writers enter.
        // If the owner crashes in that instruction window, acquisition fails
        // closed after the bounded retry budget and requires manual removal of
        // this session's empty lock directory. The attach then degrades to its
        // base command instead of risking concurrent state-file mutation. A
        // live incumbent whose start identity cannot be read is equally
        // indeterminate and must retain its lease until a later retry.
        return "{ bridge_state_lock=" + shellQuote(lockDirectory)
            + "; bridge_state_lock_pid=$$"
            + "; bridge_state_lock_started=$(LC_ALL=C ps -o lstart= -p \"$bridge_state_lock_pid\" 2>/dev/null)"
            + "; [ -n \"$bridge_state_lock_started\" ] || exit 1"
            + "; bridge_state_lock_identity=$(printf '%s' \"$bridge_state_lock_started\""
            + " | od -An -tx1 | tr -d ' \\n')"
            + "; [ -n \"$bridge_state_lock_identity\" ] || exit 1"
            + "; bridge_state_lock_lease=\"$bridge_state_lock/$bridge_state_lock_pid.$bridge_state_lock_identity\""
            + "; bridge_state_lock_tmp="
            + "; bridge_state_lock_cleaned=0"
            + "; cleanup_bridge_state_lock() {"
            + " [ \"$bridge_state_lock_cleaned\" -eq 0 ] || return 0"
            + "; bridge_state_lock_cleaned=1"
            + "; [ -z \"$bridge_state_lock_tmp\" ] || rm -f -- \"$bridge_state_lock_tmp\""
            + "; rmdir -- \"$bridge_state_lock_lease\" 2>/dev/null"
            + " && rmdir -- \"$bridge_state_lock\" 2>/dev/null || true; }"
            + "; bridge_state_lock_signal() {"
            + " trap - EXIT HUP INT TERM; cleanup_bridge_state_lock; exit 1; }"
            + "; bridge_state_lock_attempts=0"
            + "; while ! mkdir -- \"$bridge_state_lock\" 2>/dev/null; do"
            + " bridge_state_lock_entry=$(ls -1A \"$bridge_state_lock\" 2>/dev/null)"
            + "; if [ -z \"$bridge_state_lock_entry\" ]; then :"
            + "; elif printf '%s\\n' \"$bridge_state_lock_entry\""
            + " | grep -Eq '^[0-9]+[.][0-9a-f]+$'; then"
            + " bridge_state_lock_owner=$(printf '%s' \"$bridge_state_lock_entry\" | cut -d. -f1)"
            + "; bridge_state_lock_owner_identity=$(printf '%s' \"$bridge_state_lock_entry\" | cut -d. -f2)"
            + "; bridge_state_lock_reclaim=0"
            + "; if kill -0 \"$bridge_state_lock_owner\" 2>/dev/null; then"
            + " bridge_state_lock_owner_started=$(LC_ALL=C ps -o lstart= -p \"$bridge_state_lock_owner\" 2>/dev/null)"
            + "; bridge_state_lock_owner_current_identity="
            + "; if [ -n \"$bridge_state_lock_owner_started\" ]; then"
            + " bridge_state_lock_owner_current_identity=$(printf '%s' \"$bridge_state_lock_owner_started\""
            + " | od -An -tx1 | tr -d ' \\n'); fi"
            + "; if [ -n \"$bridge_state_lock_owner_current_identity\" ]"
            + " && [ \"$bridge_state_lock_owner_current_identity\" != \"$bridge_state_lock_owner_identity\" ]; then"
            + " bridge_state_lock_reclaim=1; fi"
            + "; else bridge_state_lock_reclaim=1; fi"
            + "; if [ \"$bridge_state_lock_reclaim\" -eq 1 ]; then"
            + " rmdir -- \"$bridge_state_lock/$bridge_state_lock_entry\" 2>/dev/null"
            + " && rmdir -- \"$bridge_state_lock\" 2>/dev/null && continue"
            + "; fi; fi"
            + "; bridge_state_lock_attempts=$((bridge_state_lock_attempts + 1))"
            + "; if [ \"$bridge_state_lock_attempts\" -ge 200 ]; then"
            + " exit 1; fi"
            + "; sleep 0.05; done"
            + "; trap bridge_state_lock_signal HUP INT TERM"
            + "; trap cleanup_bridge_state_lock EXIT"
            + "; mkdir -- \"$bridge_state_lock_lease\"; }"
    }

    /// ssh options for bridge EXEC-channel commands (home resolution,
    /// state-file write, admission, socket remove, helper version/self-check).
    /// Unlike the bare `-S` control operations (`-O forward`/`-O cancel`, which
    /// REQUIRE a live master), exec commands must be able to ESTABLISH the
    /// shared master when none exists: without `ControlMaster=auto`, an attach
    /// that begins with no live master (reconnect after master death — the
    /// live-smoke gate-9 failure) rides a direct fallback connection for the
    /// `$HOME` resolution, and the subsequent `-O forward` finds no master and
    /// the preflight permanently degrades. Flags mirror `sshTailTokens` (the
    /// attach path's exact persistence posture), minus the destination.
    private static let bridgeExecMasterOptionTokens = [
        "-o", "ControlMaster=auto",
        "-o", "ControlPersist=60",
        "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=15",
    ]

    /// Pure assembly of the one-time exec-channel command that resolves the
    /// remote `$HOME` (spec: "the one-time $HOME capture"), so the caller
    /// can inject `AWESOMUX_BRIDGE_STATE` as a fully resolved absolute path —
    /// helpers never expand `~` themselves. This probe is deliberately read-only:
    /// an unmanaged target without the installed helper must not be mutated just
    /// because the user opened a remote pane. The later state-file publish creates
    /// the bridge directory only after helper compatibility is confirmed. Callers
    /// resolve this exactly once (per host, or per process) and reuse the value for
    /// every subsequent
    /// `BridgeChannel.mint`; re-running it on every attach would still be
    /// correct (idempotent) but is wasted round trips.
    static func bridgeHomeResolutionCommand(controlPath: String, remote: RemoteTarget) -> String {
        let remoteScript = #"printf '%s' "$HOME""#
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                // See bridgeStateFileWriteCommand: `--` stops a `-`-prefixed
                // destination from being parsed as an ssh option.
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(remoteScript),
            ]
        return tokens.joined(separator: " ")
    }

    /// Pure assembly of the non-secret `env` prefix the spec's "Environment
    /// injected at session creation" table names — EXACTLY
    /// `AWESOMUX_BRIDGE_STATE`/`_SESSION`/`_HELPER` — prepended to whatever
    /// remote command actually runs on the far host (`$SHELL -l` or
    /// `zmx attach <remote-id>`, ADR-0023 §2). The per-attach secrets
    /// (token, socket) deliberately never appear here; they reach the remote
    /// only through the state file (`bridgeStateFileWriteCommand`), on
    /// stdin — this prefix carries only creation-stable, non-secret values.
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

    private static func managedWatchKeyArguments(_ file: URL) -> [String] {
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
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
            (st.st_mode & S_IFMT) == S_IFREG,
            st.st_uid == geteuid()
        else {
            return nil
        }

        // A shell status is at most three digits; anything longer is not ours.
        var buffer = [UInt8](repeating: 0, count: 8)
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 8) }
        guard count > 0,
            let text = String(bytes: buffer.prefix(count), encoding: .utf8)
        else {
            return nil
        }
        return Int16(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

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
        let name = sessionName.rawValue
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
        var clauses = ["amx", "zmx"].map {
            "command -v \($0) 2>/dev/null | grep -q \"^/\" && exec \($0) attach \(name)"
        }
        clauses += remoteBundledBackendPaths.map {
            "[ -x \"\($0)\" ] && exec \"\($0)\" attach \(name)"
        }
        clauses.append(
            "echo \"awesoMux: no amx or zmx found on this host."
                + " Install one, or reconnect without a remote session name.\" >&2"
        )
        // 127 is the shell's own not-found status, which is what this is.
        // awesoMux does not branch on it — every nonzero exit latches the same
        // overlay — so this is for a human reading the raw status, and a seam
        // for the exit-code plumbing #238 left as follow-up.
        clauses.append("exit 127")
        return "exec \"$SHELL\" -lc " + shellQuote(clauses.joined(separator: "; "))
    }

    /// Establishes the per-attach reverse forward against the shared
    /// ControlMaster (spec "Socket lifecycle": `-O forward` is unambiguous
    /// about master ownership, unlike a slave-side `-R`). Pairs with
    /// `bridgeReverseForwardCancelCommand` on teardown.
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

    /// Cancels a previously-established reverse forward by its exact
    /// `remote:local` socket pair (spec "Socket lifecycle"). Callers treat a
    /// nonzero exit as a no-op, not an error (master already gone, or an
    /// OpenSSH that rejects the cancel — "Cancellation failure is modeled").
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
            // See bridgeStateFileWriteCommand: `--` stops a `-`-prefixed
            // destination from being read as an ssh option (ADR-0021).
            "--",
            shellQuote(remote.sshDestination),
        ]
        return tokens.joined(separator: " ")
    }

    /// Removes exactly one remote socket file by its exact path — never a glob
    /// (spec "Socket lifecycle": the socket ledger is the only deletion
    /// authority; no `find … -delete` over the shared `/tmp` prefix, ever).
    static func bridgeRemoteSocketRemoveCommand(
        controlPath: String,
        remote: RemoteTarget,
        remoteSocketPath: String
    ) -> String {
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                "--",
                shellQuote(remote.sshDestination),
                "rm", "-f", shellQuote(remoteSocketPath),
            ]
        return tokens.joined(separator: " ")
    }

    /// Removes exactly one remote bridge STATE FILE by its exact minted path
    /// (INT-698 live-smoke finding #7): teardown previously cancelled the
    /// forward and removed the socket but left `~/.awesomux/bridge/<session>.json`
    /// behind forever on every clean pane close — not the spec's accepted
    /// crash-leak. Same exact-path/no-glob discipline as the socket removal.
    ///
    /// The delete is GUARDED on generation identity (adversarial-review
    /// finding): the state path is per-SESSION, shared with any successor
    /// re-mint, and teardown's ssh round trips suspend long enough for a
    /// close-then-reopen successor to publish at the same path — an
    /// unconditional `rm` would then delete the successor's live file and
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
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(script),
            ]
        return tokens.joined(separator: " ")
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

    /// Owner-only admission probe (spec attach sequence, step 3): stats the
    /// just-bound remote socket over the exec channel. `[ -O ]` is true only
    /// when the socket's owner is this ssh session's own user — the spec's
    /// "owner = session user" without the app needing to know the remote uid.
    /// The two `stat` spellings cover GNU (`-c %a`) and BSD (`-f %Lp`); the
    /// first that succeeds prints the octal mode, which `bridgeAdmissionPassed`
    /// then checks for owner-only bits.
    static func bridgeRemoteSocketAdmissionCommand(
        controlPath: String,
        remote: RemoteTarget,
        remoteSocketPath: String
    ) -> String {
        let quoted = shellQuote(remoteSocketPath)
        let script =
            "if [ -S \(quoted) ] && [ -O \(quoted) ]; then "
            + "stat -c %a \(quoted) 2>/dev/null || stat -f %Lp \(quoted) 2>/dev/null; fi"
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(script),
            ]
        return tokens.joined(separator: " ")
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
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                // See bridgeStateFileWriteCommand: `--` stops a `-`-prefixed
                // destination from being parsed as an ssh option (ADR-0021).
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(remoteScript),
            ]
        return tokens.joined(separator: " ")
    }

    static func browserHelperCheckCommand(
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String
    ) -> String {
        let wrapperPath = RemoteHelperInstaller.browserWrapperPath(helperPath: helperPath)
        let remoteScript = "test -x " + shellQuote(wrapperPath)
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
            ] + bridgeExecMasterOptionTokens + [
                "--",
                shellQuote(remote.sshDestination),
                shellQuote(remoteScript),
            ]
        return tokens.joined(separator: " ")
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
        let tokens =
            ["ssh", "-S", shellQuote(controlPath)] + bridgeExecMasterOptionTokens + [
                "--", shellQuote(remote.sshDestination), shellQuote(remoteScript),
            ]
        return tokens.joined(separator: " ")
    }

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

    private static func runProcessQuery(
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
    private static let killIdentityChangedExitStatus: Int32 = 3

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
    private static func bridgeProcessEnvironment() -> [String: String] {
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

    private static func shellQuote(_ value: String) -> String {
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
