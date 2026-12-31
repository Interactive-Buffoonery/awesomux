import AwesoMuxBridgeProtocol
import Foundation
import SecureFileIO

extension AgentTranscriptRenderer {
    // MARK: Codex

    /// Positive evidence from a bounded, already-decoded prefix record. Reuse
    /// rendering's exclusions, including harness-only user content, so setup
    /// sidecars cannot outrank history. No evidence is not proof of an empty file.
    static func isCodexConversationRecord(_ record: [String: Any]) -> Bool {
        renderCodexRecord(record, type: record["type"] as? String ?? "") != nil
    }

    /// Codex records every turn twice: once as `response_item` and again as
    /// `event_msg`. Reading both double-renders the entire conversation, so
    /// `response_item` is the only top-level type read here.
    ///
    /// Note that `agent_message` occurs under *both* top-level types, so a filter
    /// on the payload type alone would not be enough — the top-level gate is.
    static func renderCodexRecord(_ record: [String: Any], type: String) -> String? {
        guard type == "response_item",
            let payload = record["payload"] as? [String: Any],
            let kind = payload["type"] as? String
        else { return nil }

        switch kind {
        case "message":
            let role = payload["role"] as? String ?? "message"
            // Codex emits harness setup as explicit non-conversation roles.
            guard role != "system", role != "developer" else { return nil }
            return turn(
                role: role,
                detail: nil,
                isSidechain: false,
                body: plainText(from: role == "user" ? codexUserContent(payload) : payload["content"])
            )
        case "agent_message":
            return turn(
                role: "assistant",
                detail: payload["author"] as? String,
                isSidechain: false,
                body: plainText(from: payload["content"])
            )
        case "reasoning":
            // `encrypted_content` is opaque ciphertext and is never rendered; the
            // readable part is the summary, with `content` present on some builds.
            let parts = [payload["summary"], payload["content"]].compactMap(plainText(from:))
            return turn(
                role: "assistant",
                detail: "thinking",
                isSidechain: false,
                body: parts.isEmpty ? nil : parts.joined(separator: "\n")
            )
        case "function_call", "custom_tool_call":
            let input = kind == "function_call" ? payload["arguments"] : payload["input"]
            return turn(
                role: "assistant",
                detail: toolDetail(payload["name"]),
                isSidechain: false,
                body: jsonBody(input)
            )
        case "function_call_output", "custom_tool_call_output":
            return turn(
                role: "tool result",
                detail: nil,
                isSidechain: false,
                body: plainText(from: payload["output"]) ?? jsonBody(payload["output"])
            )
        default:
            // `tool_search_call`, `tool_search_output`, `web_search_call`, and
            // every payload type a future release adds.
            return nil
        }
    }

    /// Codex writes provider-owned content kinds aligned with user content items.
    /// Missing or malformed provenance stays visible so legacy user input is never guessed away.
    private static func codexUserContent(_ payload: [String: Any]) -> Any? {
        guard let content = payload["content"] as? [Any],
            let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any],
            let kinds = metadata["content_item_kinds"] as? [String],
            kinds.count == content.count
        else { return payload["content"] }

        return zip(content, kinds).compactMap { item, kind -> Any? in
            switch kind {
            case "agents_md.instructions", "environments.environment_context": return nil
            default: return item
            }
        }
    }

    // MARK: Pi

    /// Pi stores a tree of entries in JSONL. The caller narrows records to the
    /// last entry's parent chain, then this maps each retained conversation row.
    static func renderPiRecord(_ record: [String: Any], type: String) -> String? {
        switch type {
        case "message":
            guard let message = record["message"] as? [String: Any] else { return nil }
            return turn(
                role: message["role"] as? String ?? "message",
                detail: nil,
                isSidechain: false,
                body: plainText(from: message["content"])
            )
        case "custom_message":
            return turn(
                role: record["role"] as? String ?? "message",
                detail: record["customType"] as? String,
                isSidechain: false,
                body: plainText(from: record["content"])
            )
        default:
            return nil
        }
    }

    /// Pi's JSONL is a tree. The last entry is the active leaf; walking its
    /// parent ids prevents abandoned branches from appearing as if they were
    /// part of the current conversation. A bounded tail may begin mid-branch,
    /// in which case the walk naturally stops at the oldest entry available.
    ///
    /// The index decodes only the two graph fields. Record bodies are decoded
    /// by `renderRecord` only after branch membership is known, so abandoned
    /// branches do not pay to materialize content that will be discarded.
    /// Lines past `maximumRecordBytes` never enter the index by design: they
    /// answer by measured length, not by content — see the loop.
    struct PiBranchIndex {
        /// Ids of every parseable, measurable record, in window order.
        var lineIDs: [String?]
        /// The active branch's entry ids.
        var active: Set<String>

        func isActiveBranchLine(at index: Int) -> Bool {
            guard index < lineIDs.count, let id = lineIDs[index] else { return false }
            return active.contains(id)
        }
    }

    static func piBranchIndex(in lines: [Data.SubSequence]) -> PiBranchIndex? {
        var parents: [String: String?] = [:]
        var leafID: String?
        var lineIDs: [String?] = []
        lineIDs.reserveCapacity(lines.count)
        let decoder = JSONDecoder()
        for line in lines {
            guard line.count <= maximumRecordBytes,
                let link = try? decoder.decode(PiBranchLink.self, from: Data(line))
            else {
                lineIDs.append(nil)
                continue
            }
            parents[link.id] = link.parentID
            leafID = link.id
            lineIDs.append(link.id)
        }
        guard var current = leafID else { return nil }
        var branch: Set<String> = []
        while branch.insert(current).inserted,
            let parent = parents[current] ?? nil
        {
            current = parent
        }
        return PiBranchIndex(lineIDs: lineIDs, active: branch)
    }

    // MARK: Antigravity

    static func renderAntigravityRecord(_ record: [String: Any], type: String) -> String? {
        switch type {
        case "USER_INPUT":
            guard let content = record["content"] as? String else { return nil }
            return turn(
                role: "user",
                detail: nil,
                isSidechain: false,
                body: extractAntigravityUserInput(from: content)
            )
        case "PLANNER_RESPONSE":
            var chunks: [String] = []
            if let thinking = record["thinking"] as? String,
                let chunk = turn(
                    role: "assistant", detail: "thinking", isSidechain: false, body: thinking
                )
            {
                chunks.append(chunk)
            }
            if let content = record["content"] as? String,
                let chunk = turn(role: "assistant", detail: nil, isSidechain: false, body: content)
            {
                chunks.append(chunk)
            }
            if let toolCalls = record["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    if let chunk = turn(
                        role: "assistant",
                        detail: toolDetail(call["name"]),
                        isSidechain: false,
                        body: jsonBody(call["args"])
                    ) {
                        chunks.append(chunk)
                    }
                }
            }
            return chunks.isEmpty ? nil : chunks.joined()
        case "GENERIC":
            return turn(
                role: "tool result",
                detail: nil,
                isSidechain: false,
                body: record["content"] as? String
            )
        default:
            return nil
        }
    }

    private static func extractAntigravityUserInput(from content: String) -> String {
        let openTag = "<USER_REQUEST>"
        let closeTag = "</USER_REQUEST>"
        guard let openRange = content.range(of: openTag),
            let closeRange = content.range(
                of: closeTag, range: openRange.upperBound..<content.endIndex
            )
        else {
            return content
        }
        var slice = content[openRange.upperBound..<closeRange.lowerBound]
        if slice.first?.isNewline == true {
            slice = slice.dropFirst()
        }
        if slice.last?.isNewline == true {
            slice = slice.dropLast()
        }
        return String(slice)
    }
}

private struct PiBranchLink: Decodable {
    var id: String
    var parentID: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case parentID = "parentId"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        parentID = (try? container.decodeIfPresent(String.self, forKey: .parentID)) ?? nil
    }
}
