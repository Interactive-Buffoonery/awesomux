import AwesoMuxBridgeProtocol
import Foundation

/// Best-effort display information from controls on the active screen.
/// The caller must prove an unmanaged SSH foreground and exclude hook identity.
/// Text inference does not establish a provider session identity or permission
/// to send prompts.
public enum UnmanagedSSHAgentIdentity {
    public static func detectedKind(inActiveText text: String) -> AgentKind? {
        detectedControls(inActiveText: text)?.kind
    }

    public static func detectedControls(inActiveText text: String) -> (kind: AgentKind, state: AgentState?)? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(40)
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            }
        while lines.last == "" { lines.removeLast() }
        guard let footer = lines.last else { return nil }

        if let state = codexState(lines: lines, footer: footer) { return (.codex, state) }

        let hasClaudeFooter =
            footer == "? for shortcuts" || footer.hasPrefix("⏵⏵ auto mode on")
            || footer.hasPrefix("esc to interrupt")
            || ((footer.hasPrefix("⏵⏵ bypass permissions on")
                || footer.hasPrefix("⏵⏵ accept edits on")
                || footer.hasPrefix("⏸ plan mode on"))
                && footer.contains("shift+tab to cycle"))
        guard hasClaudeFooter else { return nil }
        lines.removeLast()
        if let model = lines.last, ["opus ", "sonnet ", "haiku "].contains(where: model.hasPrefix),
            model.contains(" · ")
        {
            lines.removeLast()
        }
        let input = lines.suffix(3)
        guard input.count == 3, isInputBorder(input[input.startIndex]),
            input[input.startIndex + 1] == "❯" || input[input.startIndex + 1].hasPrefix("❯ "),
            isInputBorder(input[input.startIndex + 2])
        else { return nil }

        // Claude keeps its composer on screen during work. Only a turn timer
        // immediately above the prompt (possibly followed by a recap) ends it.
        let above = lines.dropLast(3).reversed().drop(while: { $0.isEmpty })
        let paragraph = above.prefix(while: { !$0.isEmpty })
        let isRecap = paragraph.last?.dropFirst().hasPrefix(" recap:") == true
        let hasInterruptControl =
            !isRecap
            && paragraph.contains { line in
                line == "esc to interrupt"
                    || line.range(of: #"\([^()]*\besc to interrupt(?: · [^()]*)?\)$"#, options: .regularExpression) != nil
            }
        if footer.contains("esc to interrupt") || hasInterruptControl {
            return (.claudeCode, .thinking)
        }
        let timer = isRecap ? above.dropFirst(paragraph.count).first(where: { !$0.isEmpty }) : above.first
        if timer?.range(of: #"^\S \w+ for .+ · done \d{1,2}:\d{2}(?: [ap]m)?$"#, options: .regularExpression) != nil {
            return (.claudeCode, .waiting)
        }
        return (.claudeCode, nil)
    }

    private static func codexState(lines: [String], footer: String) -> AgentState? {
        if footer.hasPrefix("← for agents"),
            let promptIndex = lines.dropLast().suffix(3).lastIndex(where: { $0.hasPrefix("› ") }),
            let state = AgentOutputDetector.codexComposerState(lines)
        {
            let hasModelStatus = lines[(promptIndex + 1)..<(lines.count - 1)]
                .contains { $0.hasPrefix("gpt-") && $0.contains(" · ") }
            if lines[promptIndex] == "› ask codex to do anything" || hasModelStatus {
                return state
            }
        }
        return nil
    }

    private static func isInputBorder(_ line: String) -> Bool {
        line.count >= 5 && line.allSatisfy { $0 == "─" }
    }
}
