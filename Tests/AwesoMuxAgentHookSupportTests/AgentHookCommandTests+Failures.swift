import AwesoMuxBridgeProtocol
import Foundation
import Darwin
import Testing
@testable import AwesoMuxAgentHookSupport
@testable import AwesoMuxCore

extension AgentHookCommandTests {
    private static let invalidInvocations: [([String], Data)] =
        [
            Data("{".utf8),
            Data("{}".utf8),
            Data(#"{"hook_event_name":"UnknownEvent"}"#.utf8),
            Data(#"{"hook_event_name":"PreCompact"}"#.utf8),
            Data(#"{"hook_event_name":"PostCompact"}"#.utf8),
        ].map { (["--provider", "codex"], $0) }
        + [
            [],
            ["--provider"],
            ["--provider", "gemini"],
            ["--source", "codex"],
            ["--provider", "codex", "--phase", "toolStart"],
        ].map { ($0, hookPayload("SessionStart")) }
        + [
            ["open-document"],
            ["open-document", "--provider", "gemini", "/tmp/notes.md"],
            ["open-document", "--source", "codex", "/tmp/notes.md"],
            ["open-document", "--provider", "codex"],
            ["open-document", "--provider", "codex", "/tmp/notes.md", "extra"],
        ].map { ($0, Data()) }
        + [
            "notes.md",
            "/tmp/notes.txt",
            "/tmp/notes.md\u{0}suffix",
        ].map { (["open-document", "--provider", "codex", $0], Data()) }

    @Test(arguments: invalidInvocations)
    func invalidInvocationWritesNothing(arguments: [String], stdin: Data) throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        let status = AgentHookCommand.run(
            arguments: arguments,
            environment: ["AWESOMUX_AGENT_EVENT_FILE": temp.file.path],
            stdin: stdin,
            isSharedAppServer: { false }
        )
        #expect(status == 0)
        #expect(try Data(contentsOf: temp.file).isEmpty)
    }

    @Test
    func oversizedOpenDocumentPayloadWritesNothing() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        let eventFile = temp.file
        let path = "/" + String(repeating: "a", count: AgentRuntimeEvent.maximumLineByteCount) + ".md"

        let status = AgentHookCommand.run(
            arguments: ["open-document", "--provider", "codex", path],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": eventFile.path],
            stdin: Data(),
            isSharedAppServer: { false }
        )

        #expect(status == 0)
        #expect(try Data(contentsOf: eventFile).isEmpty)
    }

    @Test
    func oversizedInputWritesNothing() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        let eventFile = temp.file
        let oversized = Data(repeating: UInt8(ascii: "x"), count: AgentHookCommand.maximumInputByteCount + 1)

        let status = AgentHookCommand.run(
            arguments: ["--provider", "claude-code"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": eventFile.path],
            stdin: oversized
        )

        #expect(status == 0)
        #expect(try Data(contentsOf: eventFile).isEmpty)
    }

    @Test
    func missingEventFileWritesNothing() throws {
        let temp = try Self.temporaryEventFile(createFile: false)
        defer { temp.remove() }
        let eventFile = temp.file

        let status = AgentHookCommand.run(
            arguments: ["--provider", "claude-code"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": eventFile.path],
            stdin: Self.hookPayload("SessionStart")
        )

        #expect(status == 0)
        #expect(!FileManager.default.fileExists(atPath: eventFile.path))
    }

    @Test
    func concurrentHookRunsAppendCompleteLines() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        let eventFile = temp.file
        let payload = Self.hookPayload("PermissionRequest")
        let environment = ["AWESOMUX_AGENT_EVENT_FILE": eventFile.path]

        DispatchQueue.concurrentPerform(iterations: 50) { _ in
            _ = AgentHookCommand.run(
                arguments: ["--provider", "codex"],
                environment: environment,
                stdin: payload,
                isSharedAppServer: { false }
            )
        }

        let output = try Data(contentsOf: eventFile)
        let lines = output.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        #expect(lines.count == 50)

        for line in lines {
            #expect(AgentRuntimeEvent.parse(data: Data(line)) != nil)
        }
    }

    @Test
    func unwritableEventFileExitsSuccess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-hook-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let status = AgentHookCommand.run(
            arguments: ["--provider", "claude-code"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": directory.path],
            stdin: Self.hookPayload("SessionStart")
        )

        #expect(status == 0)
    }

    @Test
    func symlinkEventFileExitsSuccessAndDoesNotWriteTarget() throws {
        let temp = try Self.temporaryEventFile(createFile: false)
        defer { temp.remove() }
        let target = temp.directory.appending(path: "target.jsonl")
        try Data("sentinel".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: temp.file, withDestinationURL: target)

        let status = AgentHookCommand.run(
            arguments: ["--provider", "claude-code"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": temp.file.path],
            stdin: Self.hookPayload("SessionStart")
        )

        #expect(status == 0)
        #expect(try String(contentsOf: target, encoding: .utf8) == "sentinel")
    }

    @Test(arguments: [(true, false), (false, true)])
    func unsafeFileMetadataIsRejected(isRegularFile: Bool, owned: Bool) throws {
        let fileInfo = AgentHookEventFileAppender.FileInfo(
            isRegularFile: isRegularFile,
            ownerUID: owned ? geteuid() : geteuid() + 1
        )

        #expect(throws: POSIXError.self) {
            try AgentHookEventFileAppender.validate(
                fileInfo: fileInfo,
                effectiveUID: geteuid()
            )
        }
    }

    @Test("Antigravity CLI event flag and conversationId append runtime event and emit JSON stdout")
    func antigravityEventFlagAndConversationIDAppendRuntimeEvent() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        var stdoutLines: [String] = []

        let payload = Data(
            #"{"conversationId":"2E914558-9675-43F3-9BAC-238D469A8583","terminationReason":"NO_TOOL_CALL","fullyIdle":true}"#
                .utf8
        )
        let status = AgentHookCommand.run(
            arguments: ["--provider", "antigravity", "--event", "Stop"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": temp.file.path],
            stdin: payload,
            output: { stdoutLines.append($0) }
        )

        #expect(status == 0)
        #expect(stdoutLines == ["{}"])
        let event = try #require(try Self.readSingleEvent(from: temp.file))
        #expect(event.source == .antigravity)
        #expect(event.kind == .antigravity)
        #expect(event.phase == .stop)
        #expect(event.executionState == .waiting)
        #expect(event.providerSessionID == "2e914558-9675-43f3-9bac-238d469a8583")
    }

    @Test("Antigravity subagent hooks with parentConversationId are ignored")
    func antigravitySubagentHooksWithParentConversationIDWriteNothing() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }
        var stdoutLines: [String] = []

        let payload = Data(
            #"{"conversationId":"11111111-2222-3333-4444-555555555555","parentConversationId":"2e914558-9675-43f3-9bac-238d469a8583","terminationReason":"NO_TOOL_CALL"}"#
                .utf8
        )
        let status = AgentHookCommand.run(
            arguments: ["--provider", "antigravity", "--event", "Stop"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": temp.file.path],
            stdin: payload,
            output: { stdoutLines.append($0) }
        )

        #expect(status == 0)
        #expect(stdoutLines == ["{}"])
        #expect(try Data(contentsOf: temp.file).isEmpty)
    }

    @Test("Antigravity PostToolUse for write_file and edit_file surfaces Markdown touchedPath")
    func antigravityPostToolUseSurfacesMarkdownTouchedPath() throws {
        let temp = try Self.temporaryEventFile()
        defer { temp.remove() }

        let payload = Data(
            #"{"conversationId":"2e914558-9675-43f3-9bac-238d469a8583","toolCall":{"name":"write_file","args":{"Path":"/Users/agent/plan.md"}}}"#
                .utf8
        )
        let status = AgentHookCommand.run(
            arguments: ["--provider", "antigravity", "--event", "PostToolUse"],
            environment: ["AWESOMUX_AGENT_EVENT_FILE": temp.file.path],
            stdin: payload,
            output: { _ in }
        )

        #expect(status == 0)
        let event = try #require(try Self.readSingleEvent(from: temp.file))
        #expect(event.source == .antigravity)
        #expect(event.phase == .toolEnd)
        #expect(event.touchedPath == "/Users/agent/plan.md")
    }
}
