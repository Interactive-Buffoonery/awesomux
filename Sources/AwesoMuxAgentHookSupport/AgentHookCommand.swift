import AwesoMuxCore
import Darwin
import Foundation
import os

public enum AgentHookCommand {
    // 1 MiB: a Claude Code PostToolUse payload embeds the full `tool_input`
    // (a Write carries the entire file `content`) plus `tool_response`, so a
    // 64 KiB cap dropped the whole event — and with it the touched-path
    // surfacing (issue #175) — for any moderately large Markdown write. This is
    // a one-shot hook process reading one payload, so a larger bound costs
    // nothing. Ceiling: a >1 MiB write still drops; raise again only if real
    // agent writes routinely exceed it.
    public static let maximumInputByteCount = 1024 * 1024

    private static let eventFileEnvironmentKey = AgentRuntimeEnvironmentKey.eventFile
    private static let decoder = JSONDecoder()
    private static let logger = Logger(subsystem: "awesomux.agent", category: "agent-hook")

    public static func shouldReadStandardInput(arguments: [String]) -> Bool {
        arguments != ["--health-check"] && arguments.first != "open-document"
    }

    public static func run(
        arguments: [String],
        environment: [String: String],
        stdin: Data,
        output: ((String) -> Void)? = nil,
        permissionOutput: ((String) -> Bool)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isSharedAppServer: (() -> Bool)? = nil
    ) -> Int {
        if arguments == ["--health-check"] {
            return AgentHookHealthCheck.run(
                environment: environment,
                output: output ?? writeStandardOutput,
                errorOutput: errorOutput ?? writeStandardError
            )
        }

        guard let invocation = parseInvocation(arguments: arguments) else {
            log(provider: nil, eventName: nil, category: "invalid-arguments")
            return 0
        }
        let provider = invocation.provider
        defer {
            if case .hookPayload = invocation, provider == .antigravity {
                // Antigravity's hook runner parses stdout as JSON on every hook
                // execution; emit an empty JSON object on all exit paths.
                (output ?? writeStandardOutput)("{}")
            }
        }

        // Codex's shared daemon inherits its founder pane's environment, so
        // even the founder's events cannot be routed safely (openai/codex#48500).
        guard !(provider == .codex && (isSharedAppServer ?? CodexHookProcessAncestry.isSharedAppServer)()) else {
            log(provider: provider, eventName: nil, category: "shared-app-server")
            return 0
        }

        guard let eventFilePath = environment[eventFileEnvironmentKey],
            !eventFilePath.isEmpty
        else {
            log(provider: provider, eventName: nil, category: "missing-event-file")
            return 0
        }

        guard let (event, eventName) = makeEvent(invocation, environment: environment, stdin: stdin),
            appendEvent(event, named: eventName, provider: provider, to: eventFilePath)
        else { return 0 }

        if provider == .claudeCode,
            case .hookPayload = invocation,
            let payload = try? decoder.decode(AgentHookPayload.self, from: stdin),
            payload.hookEventName(for: provider) == "PermissionRequest"
        {
            AgentHookPermission.run(
                payload: payload, environment: environment,
                output: permissionOutput ?? { message in
                    if let output {
                        output(message)
                        return false  // A void callback is not a successful-write receipt.
                    }
                    return writePermissionOutput(message)
                })
        }
        return 0
    }

    private static func makeEvent(
        _ invocation: Invocation, environment: [String: String], stdin: Data
    ) -> (AgentRuntimeEvent, String)? {
        switch invocation {
        case .hookPayload(let provider, let cliEventName):
            return hookEvent(provider, cliEventName: cliEventName, environment: environment, stdin: stdin)
        case .openDocument(let provider, let documentPath):
            guard let eventDocumentPath = AgentRuntimeEvent.validatedDocumentPath(documentPath) else {
                log(provider: provider, eventName: "open-document", category: "invalid-document-path")
                return nil
            }
            let event = AgentRuntimeEvent(
                source: provider.source,
                kind: provider.kind,
                phase: .openDocument,
                eventID: UUID().uuidString,
                documentPath: eventDocumentPath,
                timestamp: Date()
            )
            return (event, "open-document")
        }
    }

    private static func hookEvent(
        _ provider: AgentHookProvider, cliEventName: String?, environment: [String: String], stdin: Data
    ) -> (AgentRuntimeEvent, String)? {
        // Claude Code marks commands launched from its child session. Its
        // environment reaches nested `codex exec`, whose lifecycle hooks
        // would otherwise claim the enclosing Claude pane's JSONL stream.
        guard !(provider == .codex && environment["CLAUDE_CODE_CHILD_SESSION"] == "1") else {
            log(provider: provider, eventName: nil, category: "nested-child-session")
            return nil
        }
        guard stdin.count <= maximumInputByteCount else {
            log(provider: provider, eventName: nil, category: "oversized-input")
            return nil
        }

        guard let payload = try? decoder.decode(AgentHookPayload.self, from: stdin) else {
            log(provider: provider, eventName: nil, category: "invalid-json")
            return nil
        }

        if provider == .antigravity,
            let parentID = payload.parentConversationID?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ),
            !parentID.isEmpty
        {
            log(provider: provider, eventName: cliEventName, category: "nested-child-session")
            return nil
        }

        guard let hookEventName = payload.hookEventName(for: provider) ?? cliEventName else {
            log(provider: provider, eventName: nil, category: "invalid-json")
            return nil
        }

        guard
            let mappedEvent = AgentHookEventMapper.event(
                provider: provider,
                hookEventName: hookEventName,
                notificationType: payload.notificationType,
                // Validated here, at the write end, not only where it is
                // read: an unbounded id would push the whole line past the
                // JSONL cap below and drop the lifecycle transition with it.
                providerSessionID: provider.source.validatedProviderSessionID(
                    payload.providerSessionID
                ),
                reason: payload.reason,
                toolName: payload.toolName,
                toolFilePath: payload.toolFilePath,
                // Tool-related hooks share this native id. Keep it as the
                // event id so the reducer can correlate the matching
                // start, permission request, and end; timestamps still
                // distinguish the individual events for dedupe.
                eventID: payload.toolUseID ?? UUID().uuidString
            )
        else {
            log(provider: provider, eventName: hookEventName, category: "unknown-event")
            return nil
        }
        return (mappedEvent, hookEventName)
    }

    private static func appendEvent(
        _ event: AgentRuntimeEvent, named eventName: String, provider: AgentHookProvider, to eventFilePath: String
    ) -> Bool {
        do {
            var line = try event.hookJSONLineData()
            // A very long touched path can push the line past the JSONL cap. The
            // path is the droppable extra here; the lifecycle transition is not.
            // Re-encode without it so an oversized path degrades to "no link",
            // never to a lost `.toolEnd` (issue #175). `documentPath` is not
            // retried: an open-document event with no path has nothing to do.
            if line.count > AgentRuntimeEvent.maximumLineByteCount,
                event.touchedPath != nil
            {
                var trimmed = event
                trimmed.touchedPath = nil
                line = try trimmed.hookJSONLineData()
            }
            guard line.count <= AgentRuntimeEvent.maximumLineByteCount else {
                log(provider: provider, eventName: eventName, category: "oversized-payload")
                return false
            }
            try AgentHookEventFileAppender.append(line, to: eventFilePath)
        } catch {
            log(provider: provider, eventName: eventName, category: "append-failed")
        }
        return true
    }

    private static func parseInvocation(arguments: [String]) -> Invocation? {
        if arguments.first == "open-document" {
            guard arguments.count == 4,
                arguments[1] == "--provider",
                let provider = AgentHookProvider(rawValue: arguments[2])
            else {
                return nil
            }
            return .openDocument(provider: provider, documentPath: arguments[3])
        }

        if arguments.count == 2,
            arguments[0] == "--provider",
            let provider = AgentHookProvider(rawValue: arguments[1])
        {
            return .hookPayload(provider: provider, eventName: nil)
        }

        if arguments.count == 4,
            arguments[0] == "--provider",
            let provider = AgentHookProvider(rawValue: arguments[1]),
            arguments[2] == "--event",
            !arguments[3].isEmpty
        {
            return .hookPayload(provider: provider, eventName: arguments[3])
        }

        return nil
    }

    private enum Invocation {
        case hookPayload(provider: AgentHookProvider, eventName: String?)
        case openDocument(provider: AgentHookProvider, documentPath: String)

        var provider: AgentHookProvider {
            switch self {
            case .hookPayload(let provider, _), .openDocument(let provider, _):
                provider
            }
        }
    }

    private static func log(
        provider: AgentHookProvider?,
        eventName: String?,
        category: StaticString
    ) {
        logger.debug(
            "agent hook ignored provider=\(provider?.rawValue ?? "unknown", privacy: .public) event=\(eventName ?? "unknown", privacy: .public) category=\(category, privacy: .public)"
        )
    }

    private static func writePermissionOutput(_ message: String) -> Bool {
        let bytes = Array((message + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.write(STDOUT_FILENO, $0.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }

    private static func writeStandardOutput(_ message: String) {
        writeLine(message, to: .standardOutput)
    }

    private static func writeStandardError(_ message: String) {
        writeLine(message, to: .standardError)
    }

    private static func writeLine(_ message: String, to fileHandle: FileHandle) {
        var data = Data(message.utf8)
        data.append(0x0a)
        fileHandle.write(data)
    }
}
