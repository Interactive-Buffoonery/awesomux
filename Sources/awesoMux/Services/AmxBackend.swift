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
enum AmxBackend {
    static let executableName = "amx"
    static let envExecutablePath = "/usr/bin/env"
    static let shellExecutablePath = "/bin/sh"
    static let establishedMetadataRawValue = "amx:v1:established"
    /// 0700 so the socket dir is user-only (zmx's default is 0750, group-readable).
    static let socketDirectoryMode = "700"
    /// Inherited zmx control vars that must not leak into the bridge — `ZMX_DIR`
    /// and `ZMX_DIR_MODE` are set explicitly below, so only these are scrubbed.
    static let scrubbedEnvironmentKeys: Set<String> = [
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
    static let cachedSocketDirectory: String = {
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
    /// Stability is load-bearing:
    /// a reattached pane's inner ssh — held alive by the persistent local zmx
    /// session — rides the ControlPath it was SPAWNED with. With a per-launch
    /// random dir, a relaunched app's bridge preflight forwarded through a fresh
    /// throwaway master that idled out at `ControlPersist=60` and silently took
    /// the forward (and the bridge) with it. One stable path means every launch,
    /// reattach, and preflight converge on the same `%C` master.
    ///
    /// Creation still verifies before trusting (lstat: real dir, not a symlink,
    /// owned by us, no group/world bits) and falls back to the old `mkdtemp`
    /// primitive on any doubt, or when a long `$HOME` would push the socket
    /// past the `sockaddr_un` limit — degraded-but-safe, exactly the posture the
    /// mkdtemp design had.
    static func sshControlDirectory() -> String {
        cachedSSHControlDirectory
    }

    private static let cachedSSHControlDirectory = makeSSHControlDirectory(home: NSHomeDirectory())

    static func makeSSHControlDirectory(home: String) -> String {
        let stable = (home as NSString)
            .appendingPathComponent(".awesomux/" + AppRuntimeProfile.current.sshControlDirectoryName)
        try? FileManager.default.createOwnerOnlyDirectory(
            at: URL(fileURLWithPath: stable, isDirectory: true)
        )
        // createDirectory is a no-op on an existing path (it never re-applies
        // 0700 or checks what the path IS), so verify before trusting: a real
        // directory, not a symlink, owned by this uid, no group/world access.
        var status = stat()
        if sshControlSocketLength(in: stable) <= sockaddrUnPathLimit,
            lstat(stable, &status) == 0,
            (status.st_mode & S_IFMT) == S_IFDIR,
            status.st_uid == geteuid(),
            (status.st_mode & 0o077) == 0
        {
            return stable
        }

        // The path is too long, or verification failed (hostile or corrupted
        // `~/.awesomux`): fall back to the unpredictable per-launch primitive.
        // Bridge forwards won't survive an app relaunch in this mode (finding
        // #8), but the transport is safe — which is the priority when $HOME
        // itself can't be trusted.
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
    }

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
    static let diagnosticsProcessRunner = BoundedCommandRunner(
        executableCandidates: ["/bin/ps"],
        timeout: .seconds(2),
        maxOutputBytes: 4 * 1024 * 1024,
        environment: [:]
    )

    /// +1 separator, + the pre-rename temp suffix ssh actually binds, +1 NUL.
    private static func sshControlSocketLength(in directory: String) -> Int {
        directory.utf8.count + 1 + sshControlPathHashWidth + sshControlPathTempSuffixWidth + 1
    }

    /// ControlMaster socket path for remote panes. `%C` (ssh's 40-char
    /// connection hash) is fixed-length and fits the sockaddr_un budget in the
    /// short dedicated dir above.
    static func sshControlPath() -> String {
        let directory = sshControlDirectory()
        let estimatedLength = sshControlSocketLength(in: directory)
        if estimatedLength > sockaddrUnPathLimit {
            logger.warning(
                "ssh ControlPath temp-socket length \(estimatedLength, privacy: .public) exceeds the \(Self.sockaddrUnPathLimit, privacy: .public)-byte sockaddr_un limit; ControlMaster setup will fail and remote panes will not open"
            )
            // deliberate scope: fail loud in dev where it's cheap to notice; never
            // crash a release build — a warning plus the degraded path beats a
            // crash, and only the last-resort `$TMPDIR` fallback can reach this.
            #if DEBUG
                assertionFailure("ssh ControlPath is too long for sockaddr_un — shorten sshControlDirectory()")
            #endif
        }
        return "\(directory)/%C"
    }
}
