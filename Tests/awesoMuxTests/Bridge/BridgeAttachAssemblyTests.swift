import AwesoMuxTestSupport
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

// Coverage for INT-698 D1's pure command builders and the local execution of
// their state-file scripts. No live SSH or remote host is involved.
@Suite("Bridge attach command assembly")
struct BridgeAttachAssemblyTests {
    static let sessionID = TerminalSessionID(rawValue: "abc123-bridge")!
    static let remote = RemoteTarget(user: "alice", host: "box")!

    /// Every pane-scoped agent key plus the status pair — the exact-name
    /// expansion of the spec's `AWESOMUX_AGENT_*` / `AMX_STATUS_*` scrub
    /// (env -u cannot glob, so each must appear literally).
    static let sshCrossingScrubKeys =
        Set(AgentRuntimeEnvironmentKey.paneScopedKeys + ["AMX_STATUS_FILE", "AMX_STATUS_TOKEN"])

    // MARK: - BridgeChannel.mint

    @Test("mint advances identity within the socket path budget", arguments: [0, 1])
    func mintAdvancesIdentityWithinPathBudget(previousGeneration: Int) throws {
        let first = try #require(
            BridgeChannel.mint(
                session: Self.sessionID,
                previousGeneration: previousGeneration,
                localSocketPath: "/tmp/local.sock",
                remoteHome: "/Users/example"
            ))
        #expect(first.gen == previousGeneration + 1)
        #expect(first.remoteSocketPath.hasPrefix("/tmp/awesomux-bridge-"))
        #expect(first.remoteSocketPath.hasSuffix(".sock"))
        #expect(first.remoteSocketPath.utf8.count < BridgeChannel.sockaddrUnPathLimit)

        let second = try #require(
            BridgeChannel.mint(
                session: Self.sessionID,
                previousGeneration: first.gen,
                localSocketPath: "/tmp/local.sock",
                remoteHome: "/Users/example"
            ))
        #expect(second.gen == previousGeneration + 2)
        #expect(second.token != first.token)
        #expect(second.remoteSocketPath != first.remoteSocketPath)
    }

    @Test(
        "mint rejects an unusable remoteHome",
        arguments: ["relative/home", "", "~", "/Users/ed\0", "/Users/\u{202E}de"]
    )
    func mintRejectsUnusableHome(remoteHome: String) {
        #expect(
            BridgeChannel.mint(
                session: Self.sessionID,
                previousGeneration: 0,
                localSocketPath: "/tmp/local.sock",
                remoteHome: remoteHome
            ) == nil)
    }

    @Test(
        "state paths normalize captured homes",
        arguments: [
            ("/Users/example", "/Users/example/.awesomux/bridge/abc123-bridge.json"),
            ("/Users/example/", "/Users/example/.awesomux/bridge/abc123-bridge.json"),
            ("/", "/.awesomux/bridge/abc123-bridge.json"),
        ])
    func stateFilePath(home: String, expected: String) throws {
        let channel = try #require(
            BridgeChannel.mint(
                session: Self.sessionID, previousGeneration: 0,
                localSocketPath: "/tmp/local.sock", remoteHome: home
            ))
        #expect(channel.stateFilePath == expected)
    }

    // MARK: - $HOME resolution — one-time exec channel

    @Test("exec-channel commands establish the master; -O control commands require it")
    func onlyExecCommandsEstablishControlSocket() throws {
        // Live-smoke gate-9 regression: an attach that begins with NO live
        // master (reconnect after master death) must not permanently degrade.
        // Exec commands carry ControlMaster=auto so the first of them (the
        // $HOME resolution) establishes the shared master; the -O forward that
        // follows then finds it. The -O commands themselves stay bare: `-O`
        // against a missing master fails by design (that's the step-5 no-op
        // shape), and ControlMaster=auto on a -O command is meaningless.
        let channel = BridgeChannel(
            token: "4f3c00000000000000000000000000a19b",
            gen: 1,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/awesomux-bridge-deadbeefdeadbeef.sock",
            stateFilePath: "/Users/example/.awesomux/bridge/abc123-bridge.json",
            session: Self.sessionID
        )
        let execCommands: [String] = [
            AmxBackend.bridgeHomeResolutionCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote
            ),
            AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote, channel: channel
            )!.command,
            AmxBackend.bridgeRemoteSocketAdmissionCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                remoteSocketPath: channel.remoteSocketPath
            ),
            AmxBackend.bridgeRemoteSocketRemoveCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                remoteSocketPath: channel.remoteSocketPath
            ),
            AmxBackend.bridgeHelperVersionCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                helperPath: "/home/ed/.awesomux/bin/awesomux-bridge-helper"
            ),
            AmxBackend.bridgeHelperForegroundLivenessCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                helperPath: "/home/ed/a helper/awesomux-bridge-helper",
                session: Self.sessionID
            ),
            AmxBackend.bridgeStateFileRemoveCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                stateFilePath: "/home/ed/.awesomux/bridge/abc.json",
                remoteSocketPath: channel.remoteSocketPath
            ),
        ]
        try checkExecOptions(execCommands)
        checkControlCommands(channel)
    }

    private func checkControlCommands(_ channel: BridgeChannel) {
        let controlCommands: [String] = [
            AmxBackend.bridgeReverseForwardCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote, channel: channel
            ),
            AmxBackend.bridgeReverseForwardCancelCommand(
                controlPath: "/tmp/c/%C", remote: Self.remote,
                remoteSocketPath: channel.remoteSocketPath,
                localSocketPath: channel.localSocketPath
            ),
        ]
        for command in controlCommands {
            #expect(!command.contains("ControlMaster"), "-O command must not claim master establishment: \(command)")
        }
    }

    private func checkExecOptions(_ execCommands: [String]) throws {
        for command in execCommands {
            // Options must sit in ssh's option region — BEFORE the `--` that
            // ends option parsing. A match after `--` would be inert text
            // inside the remote command, not an ssh flag.
            let optionRegionEnd = try #require(command.range(of: " -- ")).lowerBound
            for option in ["-o ControlMaster=auto", "-o ControlPersist=60", "-o ServerAliveInterval=15"] {
                let match = command.range(of: option)
                #expect(match != nil, "missing \(option): \(command)")
                if let match {
                    #expect(
                        match.upperBound <= optionRegionEnd,
                        "\(option) landed after `--` (inert): \(command)")
                }
            }
            let timeout = try #require(command.range(of: "-o ConnectTimeout=10"))
            #expect(timeout.upperBound <= optionRegionEnd)
            #expect(
                !command.contains("ForwardAgent"),
                "the user's SSH config must control agent forwarding: \(command)"
            )
        }
    }
}

extension BridgeAttachAssemblyTests {
    // MARK: - State-file write — the exec-channel command

    @Test("state-file write keeps secrets on stdin and quotes the captured path")
    func stateFileWriteKeepsSecretsOnStdin() throws {
        let channel = BridgeChannel(
            token: "4f3c00000000000000000000000000a19b",
            gen: 3,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/awesomux-bridge-deadbeefdeadbeef.sock",
            stateFilePath: "/Users/example/.awesomux/bridge/abc123-bridge.json",
            session: Self.sessionID
        )
        let write = try #require(
            AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/awesomux-ssh-XXXXXX/%C",
                remote: Self.remote,
                channel: channel
            ))

        // Secrets (token, socket) are in the JSON payload, which rides stdin —
        // never the command string itself.
        #expect(!write.command.contains(channel.token))
        #expect(!write.command.contains(channel.remoteSocketPath))

        let decoded = try JSONDecoder().decode(BridgeStateFile.self, from: write.stdinData)
        #expect(
            decoded
                == BridgeStateFile(
                    proto: "awesomux-bridge-v1", gen: 3,
                    socket: channel.remoteSocketPath, token: channel.token
                ))

        #expect(write.command.hasPrefix("ssh -S "))
        #expect(write.command.contains("/tmp/awesomux-ssh-XXXXXX/%C"))
        #expect(write.command.contains(" -- 'alice@box'"))
        // mkdir targets the state file's own (absolute, quoted) parent — the
        // captured home, never a remote-side `~` re-expansion of it.
        #expect(write.command.contains("umask 077; mkdir -p '\\''/Users/example/.awesomux/bridge'\\''"))
        #expect(write.command.contains("mktemp"))
        #expect(write.command.contains("cat > \"$bridge_state_lock_tmp\""))
        #expect(write.command.contains(" && mv "))
        #expect(write.command.contains(channel.stateFilePath))
    }

    /// The directory gate runs on whatever `stat` the remote has, so it is
    /// exercised against both dialects rather than asserted as a spelling: a
    /// shim that answers only GNU `-c` stands in for a Linux destination, one
    /// that answers only BSD `-f` for a macOS one.
    @Test("state-file write's directory gate behaves identically under GNU and BSD stat")
    func stateFileWriteDirectoryGateIsPortable() throws {
        let uid = String(getuid())
        struct DirectoryProbe {
            let owner: String
            let mode: String
            let publishes: Bool
            let expectation: String
        }
        let cases: [DirectoryProbe] = [
            .init(owner: uid, mode: "700", publishes: true, expectation: "an owner-only 0700 directory publishes"),
            .init(owner: "4294967294", mode: "700", publishes: false, expectation: "a directory owned by another user is rejected"),
            .init(owner: uid, mode: "755", publishes: false, expectation: "a group/world-accessible directory is rejected"),
            .init(owner: "", mode: "", publishes: false, expectation: "empty stat output fails closed"),
            .init(owner: "drwx------", mode: "drwx------", publishes: false, expectation: "malformed stat output fails closed"),
        ]
        for dialect in Self.statDialects {
            for probe in cases {
                let published = try Self.publishesUnderStatGate(
                    dialect: dialect, owner: probe.owner, mode: probe.mode
                )
                #expect(
                    published == probe.publishes,
                    "\(dialect.name) stat: \(probe.expectation)"
                )
            }
        }

        // Neither spelling understood: the capture's own non-zero exit has to
        // break the `&&` chain, since there is no output to compare at all.
        let unusable = StatDialect(name: "unusable", script: "#!/bin/sh\nexit 1\n")
        let publishedWithoutStat = try Self.publishesUnderStatGate(
            dialect: unusable, owner: uid, mode: "700"
        )
        #expect(
            !publishedWithoutStat,
            "unusable stat: an otherwise correct directory still fails closed"
        )
    }

    @Test("a single quote in the captured home survives quoting without a shell break-out")
    func stateFileWriteQuotesHostileHome() throws {
        let channel = try #require(
            BridgeChannel.mint(
                session: Self.sessionID,
                previousGeneration: 0,
                localSocketPath: "/tmp/local.sock",
                remoteHome: "/Users/e'd"
            ))
        let write = try #require(
            AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/ctl/%C", remote: Self.remote, channel: channel
            ))
        // The path's own quote must always appear in its POSIX-escaped form,
        // never as a bare `'` that would terminate the enclosing quoting.
        #expect(!write.command.contains("/Users/e'd"))
        #expect(write.command.contains("/Users/e'\\''"))
    }
}
