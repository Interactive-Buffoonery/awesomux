import AwesoMuxTestSupport
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

extension BridgeAttachAssemblyTests {
    @Test("a reused live PID with a different process identity is stale")
    func reusedPIDLeaseIsRecovered() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-lock-pid-reuse-\(UUID().uuidString)", isDirectory: true)
        let bridgeDirectory = root.appendingPathComponent("bridge", isDirectory: true)
        try fileManager.createDirectory(
            at: bridgeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let lockURL = URL(fileURLWithPath: stateURL.path + ".lock", isDirectory: true)
        try fileManager.createDirectory(at: lockURL, withIntermediateDirectories: false)
        let staleLeaseURL = lockURL.appendingPathComponent(
            "\(ProcessInfo.processInfo.processIdentifier).deadbeef",
            isDirectory: true
        )
        try fileManager.createDirectory(at: staleLeaseURL, withIntermediateDirectories: false)
        let acquiredURL = root.appendingPathComponent("acquired")

        try await Self.runShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(acquiredURL.path))"
            )
        )

        #expect(fileManager.fileExists(atPath: acquiredURL.path))
        #expect(!fileManager.fileExists(atPath: lockURL.path))
    }

    // MARK: - Remote-command env prefix

    @Test("environment prefix assigns bridge authority after scrubbing local status", arguments: ["zmx attach remote-id"])
    func environmentPrefix(remoteCommand: String) {
        let command = AmxBackend.bridgeEnvironmentPrefixedRemoteCommand(
            stateFilePath: "/Users/example/.awesomux/bridge/abc123-bridge.json",
            session: Self.sessionID,
            helperPath: "/usr/local/bin/awesomux-remote-helper",
            remoteCommand: remoteCommand
        )
        let bridgeVarCount = command.components(separatedBy: "AWESOMUX_BRIDGE_").count - 1
        #expect(bridgeVarCount == 3)
        #expect(command.contains("'AWESOMUX_BRIDGE_STATE=/Users/example/.awesomux/bridge/abc123-bridge.json'"))
        #expect(command.contains("'AWESOMUX_BRIDGE_SESSION=abc123-bridge'"))
        #expect(command.contains("'AWESOMUX_BRIDGE_HELPER=/usr/local/bin/awesomux-remote-helper'"))
        #expect(command.hasSuffix("zmx attach remote-id"))
        // No secret (token/socket) ever rides this env prefix.
        #expect(!command.contains("token"))
        #expect(!command.contains(".sock"))
        // Defense-in-depth against a promiscuous `SendEnv AMX_STATUS_*` +
        // `AcceptEnv` leaking the LOCAL status channel into the remote session.
        #expect(command.contains("-u AMX_STATUS_FILE"))
        #expect(command.contains("-u AMX_STATUS_TOKEN"))
        // `env` honors `-u` before NAME=VALUE only in argv order — the scrub
        // must precede the bridge assignments.
        if let scrubIndex = command.range(of: "-u AMX_STATUS_FILE")?.lowerBound,
            let assignIndex = command.range(of: "'AWESOMUX_BRIDGE_STATE=")?.lowerBound
        {
            #expect(scrubIndex < assignIndex)
        } else {
            Issue.record("expected both the status scrub and the bridge assignment")
        }
        // The status pair is scrubbed, never re-assigned on the bridge prefix.
        #expect(!command.contains("'AMX_STATUS_FILE="))
        #expect(!command.contains("'AMX_STATUS_TOKEN="))
    }

    @Test("bridge attach injects its environment on the managed target")
    func bridgeAttachInjectsEnvironmentAfterSSHDestination() throws {
        let status = AmxStatusChannel(
            fileURL: URL(fileURLWithPath: "/tmp/amx/abc123.status.jsonl"),
            token: "aabbccddeeff0011aabbccddeeff0011"
        )
        let command = try #require(
            AmxBackend.bridgeAttachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: Self.sessionID,
                socketDirectory: "/tmp/amx",
                status: status,
                remote: Self.remote,
                stateFilePath: "/Users/example/.awesomux/bridge/abc123-bridge.json",
                helperPath: "/Users/example/.awesomux/bin/awesomux-bridge-helper"
            ))

        let destination = try #require(command.range(of: "'alice@box'"))
        let stateAssignment = try #require(
            command.range(
                of: "AWESOMUX_BRIDGE_STATE=/Users/example/.awesomux/bridge/abc123-bridge.json"
            ))
        #expect(destination.lowerBound < stateAssignment.lowerBound)
        #expect(command.contains("'ssh'"))
        #expect(command.contains("'-t'"))
        #expect(command.contains("\"$SHELL\" -l"))
        #expect(!command.contains("exec \"$SHELL\""))
        #expect(command.contains("'AMX_STATUS_FILE=/tmp/amx/abc123.status.jsonl'"))
    }
}

extension BridgeAttachAssemblyTests {
    // MARK: - Scrub anchor: exact-name -u tokens, no globs

    /// Extracts the value following each `-u` flag — exact names only, never
    /// a glob (`env -u` can't glob `AWESOMUX_AGENT_*`).
    private func scrubbedNames(in command: String) -> Set<String> {
        let parts = command.components(separatedBy: " ")
        var names: Set<String> = []
        for (index, part) in parts.enumerated() where part == "-u" {
            guard index + 1 < parts.count else { continue }
            names.insert(parts[index + 1])
        }
        return names
    }

    @Test("remote attach explicitly -u-scrubs every pane-scoped agent key and the status pair")
    func remoteAttachScrubsAgentAndStatusKeys() throws {
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/amx",
                sessionID: Self.sessionID,
                socketDirectory: "/tmp/amx",
                remote: Self.remote
            ))
        let names = scrubbedNames(in: command)
        #expect(names.isSuperset(of: Self.sshCrossingScrubKeys))
        #expect(names.isSuperset(of: ["ZMX_SESSION", "ZMX_SESSION_PREFIX", "ZMX_LOG_MODE"]))
        // Sanity: the enumerated set really includes the three keys the spec
        // names verbatim.
        #expect(names.contains("AWESOMUX_AGENT_EVENT_FILE"))
        #expect(names.contains("AMX_STATUS_FILE"))
        #expect(names.contains("AMX_STATUS_TOKEN"))
    }

    @Test("local attach never scrubs the pane-scoped agent keys the local hook depends on")
    func localAttachPreservesAgentKeys() throws {
        // The pane shell the daemon spawns inherits its env through this
        // command; the local agent hook reads AWESOMUX_AGENT_EVENT_FILE from
        // that inherited environment, so a local scrub would sever the local
        // agent side channel.
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/amx",
                sessionID: Self.sessionID,
                socketDirectory: "/tmp/amx"
            ))
        let names = scrubbedNames(in: command)
        for key in AgentRuntimeEnvironmentKey.paneScopedKeys {
            #expect(!names.contains(key), "local attach must not scrub \(key)")
        }
        // The stale-status defense stays on for local attaches: a nested
        // awesoMux launch inherits the parent's status file AND its matching
        // token, which would validate against the wrong instance.
        #expect(names.isSuperset(of: ["AMX_STATUS_FILE", "AMX_STATUS_TOKEN"]))
    }

    @Test("status overload re-assigns the fresh status pair after the -u scrub in argv order")
    func statusOverloadScrubThenAssignOrder() throws {
        let channel = AmxStatusChannel(
            fileURL: URL(fileURLWithPath: "/tmp/amx/abc123-bridge-deadbeef.status.jsonl"),
            token: "deadbeef01234567deadbeef01234567"
        )
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/amx",
                sessionID: Self.sessionID,
                socketDirectory: "/tmp/amx",
                status: channel,
                remote: Self.remote
            ))
        // `env` applies `-u` flags before NAME=VALUE arguments, but only in
        // argv order — the fresh assignment must come after the scrub or the
        // daemon starts with no status channel at all.
        let scrubIndex = try #require(command.range(of: "-u AMX_STATUS_FILE")?.lowerBound)
        let assignIndex = try #require(command.range(of: "'AMX_STATUS_FILE=")?.lowerBound)
        #expect(scrubIndex < assignIndex)
        #expect(command.contains("'AMX_STATUS_TOKEN=deadbeef01234567deadbeef01234567'"))
        // Remote + status still scrubs the agent keys.
        #expect(scrubbedNames(in: command).isSuperset(of: Self.sshCrossingScrubKeys))
    }
}
