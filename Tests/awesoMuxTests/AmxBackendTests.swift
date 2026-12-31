import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

// Regression coverage for the security-sensitive bridge command construction
// (INT-561 / INT-570 / INT-572). `attachCommand(executablePath:sessionID:socketDirectory:)`
// is the injectable, `Bundle.main`-free seam so the env scrub, the explicit
// ZMX_DIR pin, and single-quote escaping can be asserted without a real `amx`
// beside the test runner.
@Suite("AmxBackend attach-command assembly")
struct AmxBackendAttachCommandTests {

    @Test("existing-only attach cannot create or mutate labels")
    func existingOnlyAttach() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-existing"))
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                mode: .existingOnly
            ))

        #expect(command.contains(" attach --existing 'abc123-existing'"))
        #expect(!command.contains("--labels"))
        #expect(command.contains("-u ZMX_SESSION"))
    }

    @Test(arguments: ["plain", "spaces", "quote", "socket", "status", "zsh", "fish", "hostile"])
    func attachCommandPreservesShellArguments(scenario: String) throws {
        let directory = try TemporaryDirectory(prefix: "amx-shell-quoting")
        let root = directory.url
        let executable = try makeExecutable(in: root, scenario: scenario)
        let id = try #require(TerminalSessionID(rawValue: "abc123-def"))
        let socketDirectory = scenario == "socket" ? "/weird dir/amx" : "/tmp/amx"
        let statusPath = "/tmp/weird dir/abc123-sp-aabb.status.jsonl"
        let status = scenario == "status" ? AmxStatusChannel(fileURL: URL(fileURLWithPath: statusPath), token: "aabbccdd") : nil
        let zsh = scenario == "zsh"
        let fish = scenario == "fish"
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: executable.path, sessionID: id, socketDirectory: socketDirectory,
                status: status, ghosttyResourcesDir: zsh || fish ? "/a'b/ghostty" : nil,
                inheritedZDOTDIR: zsh ? "/c'; touch pwned #" : nil,
                inheritedXDGDataDirs: fish ? "/c'; touch pwned #" : nil,
                shellPath: zsh ? "/bin/zsh" : fish ? "/usr/local/bin/fish" : nil
            ))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = root
        let scrubbed = [
            "CLAUDE_CODE_CHILD_SESSION", "ZMX_SESSION", "ZMX_SESSION_PREFIX", "ZMX_LOG_MODE", "AMX_STATUS_FILE", "AMX_STATUS_TOKEN",
            "AWESOMUX_SSH_MOUSE_RECOVERY",
        ]
        process.environment = Dictionary(uniqueKeysWithValues: scrubbed.map { ($0, "inherited-sentinel") })
        let captured = try captureOutput(of: process)
        #expect(process.terminationStatus == 0, "\(captured.stderr)")
        let fields = captured.stdout.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        let expected = [
            socketDirectory, "700", status == nil ? "" : statusPath, status == nil ? "" : "aabbccdd",
            zsh ? "/a'b/ghostty/shell-integration/zsh" : "", zsh ? "/c'; touch pwned #" : "",
            fish ? "/a'b/ghostty/shell-integration" : "", fish ? "/a'b/ghostty/shell-integration:/c'; touch pwned #" : "",
        ]
        #expect(Array(fields.prefix(8)) == expected)
        #expect(fields.dropFirst(8).first == "attach")
        #expect(fields.dropLast().last == id.rawValue)
        let environment = try String(contentsOf: root.appending(path: "captured-env"), encoding: .utf8)
        #expect(!environment.contains("inherited-sentinel"))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "pwned").path))
    }

    private func makeExecutable(in root: URL, scenario: String) throws -> URL {
        let suffix: String
        switch scenario {
        case "spaces": suffix = "weird path/amx"
        case "quote": suffix = "a'b/amx"
        case "hostile": suffix = "'; touch pwned #/amx"
        default: suffix = "Apps/awesoMux.app/Contents/MacOS/amx"
        }
        let executable = root.appending(path: suffix)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(
            """
            #!/bin/sh
            printf '%s\\000' "$ZMX_DIR" "$ZMX_DIR_MODE" "$AMX_STATUS_FILE" "$AMX_STATUS_TOKEN" "$ZDOTDIR" "$GHOSTTY_ZSH_ZDOTDIR" "$GHOSTTY_SHELL_INTEGRATION_XDG_DIR" "$XDG_DATA_DIRS"
            /usr/bin/env > captured-env
            printf '%s\\000' "$@"
            """.utf8
        ).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    enum ClaudeChildContextScrubCase: String, CaseIterable {
        case remoteAttachScrubsClaudeContext = "remoteStatusAttachScrubsClaudeChildContext"
        case bridgeAttachScrubsClaudeContext = "bridgeStatusAttachScrubsClaudeChildContext"
    }

    @Test(arguments: ClaudeChildContextScrubCase.allCases)
    func claudeChildContextScrub(_ scenario: ClaudeChildContextScrubCase) throws {
        switch scenario {
        case .remoteAttachScrubsClaudeContext:
            let id = try #require(TerminalSessionID(rawValue: "abc123-remote-status"))
            let command = try #require(
                AmxBackend.attachCommand(
                    executablePath: "/opt/awesomux/amx",
                    sessionID: id,
                    socketDirectory: "/tmp/amx",
                    status: AmxStatusChannel(
                        fileURL: URL(fileURLWithPath: "/tmp/amx/status.jsonl"),
                        token: "token"
                    ),
                    remote: RemoteTarget(user: "alice", host: "box")!
                )
            )

            #expect(command.contains("-u CLAUDE_CODE_CHILD_SESSION"))
            #expect(command.contains("-u AWESOMUX_AGENT_EVENT_FILE"))
        case .bridgeAttachScrubsClaudeContext:
            let id = try #require(TerminalSessionID(rawValue: "abc123-bridge"))
            let command = try #require(
                AmxBackend.bridgeAttachCommand(
                    executablePath: "/opt/awesomux/amx",
                    sessionID: id,
                    socketDirectory: "/tmp/amx",
                    status: AmxStatusChannel(
                        fileURL: URL(fileURLWithPath: "/tmp/amx/status.jsonl"),
                        token: "token"
                    ),
                    remote: RemoteTarget(user: "alice", host: "box")!,
                    stateFilePath: "/tmp/bridge-state.json",
                    helperPath: "/opt/awesomux/bridge"
                )
            )

            #expect(command.contains("-u CLAUDE_CODE_CHILD_SESSION"))
            #expect(command.contains("-u AWESOMUX_AGENT_EVENT_FILE"))
        }
    }

}
