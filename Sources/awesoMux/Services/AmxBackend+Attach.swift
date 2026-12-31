import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import os

extension AmxBackend {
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
        let highBits = UInt64.random(in: .min ... .max, using: &rng)
        let lowBits = UInt64.random(in: .min ... .max, using: &rng)
        let token = String(format: "%016llx%016llx", highBits, lowBits)
        // Embed a token prefix in the filename so the file is unique per attach.
        let filename = "\(sessionID.rawValue)-\(token.prefix(8)).status.jsonl"
        let fileURL = URL(fileURLWithPath: sessionSocketDirectory())
            .appendingPathComponent(filename)
        guard AgentRuntimeEventFile.prepare(at: fileURL) else {
            return nil
        }
        return AmxStatusChannel(fileURL: fileURL, token: token)
    }

    // MARK: - Bridge attach assembly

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

    /// The token and socket travel on stdin, never in the command line.
    /// Each writer gets its own temporary file. Publication and guarded
    /// deletion share a bounded lock per state file so stale cleanup can't
    /// unlink a successor between the identity check and removal.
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
        guard let stdinData = try? JSONEncoder().encode(stateFile) else {
            return nil
        }

        guard let remoteScript = bridgeStateFileWriteRemoteScript(channel: channel) else {
            return nil
        }
        let command = bridgeExecCommand(
            controlPath: controlPath,
            remote: remote,
            quotedRemoteWords: [shellQuote(remoteScript)]
        )
        return BridgeStateFileWrite(command: command, stdinData: stdinData)
    }

    static func bridgeStateFileWriteRemoteScript(channel: BridgeChannel) -> String? {
        guard channel.stateFilePath.hasPrefix("/") else { return nil }
        // Re-expanding `~` could diverge from the captured absolute home.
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

    /// Mirror the attach options in `sshTailTokens`. After a disconnect
    /// the exec channel must be able to establish a new shared master.
    /// Without `ControlMaster=auto`, home resolution can succeed over a
    /// direct connection and leave `-O forward` with no master to use.
    static func bridgeExecCommand(
        controlPath: String,
        remote: RemoteTarget,
        quotedRemoteWords: [String]
    ) -> String {
        let tokens =
            [
                "ssh",
                "-S", shellQuote(controlPath),
                "-o", "ControlMaster=auto",
                "-o", "ControlPersist=60",
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=15",
                // `--` ends option parsing so a destination that begins with `-`
                // (a hostile saved target like `-oProxyCommand=…`) can never be
                // read as an ssh option — the ADR-0021 submitted-target lesson.
                "--",
                shellQuote(remote.sshDestination),
            ] + quotedRemoteWords
        return tokens.joined(separator: " ")
    }
}
