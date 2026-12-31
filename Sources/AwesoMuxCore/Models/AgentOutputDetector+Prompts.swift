import AwesoMuxBridgeProtocol
import Foundation

extension AgentOutputDetector {
    struct ApprovalChoice {
        let selected: Bool
        let text: String
        let label: String
    }

    func codexApprovalChoice(in line: String) -> ApprovalChoice? {
        let display = line.trimmingCharacters(in: .whitespaces)
        let selected = display.hasPrefix("› ")
        let choice = selected ? String(display.dropFirst(2)) : display
        let parts = choice.split(separator: ".", maxSplits: 1)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].allSatisfy(\.isNumber) else { return nil }
        let label = parts[1].trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard Self.codexApprovalChoices.contains(where: { label.hasPrefix($0) }) else { return nil }
        return ApprovalChoice(selected: selected, text: choice, label: label)
    }

    /// Codex 0.166's request_user_input menu and notes editor share this frame.
    func containsCodexQuestionPrompt(_ lines: [Substring]) -> Bool {
        let bottom = lines.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(40)
        guard let footer = bottom.last,
            footer == "tab to add notes | enter to submit answer | esc to interrupt"
                || footer == "tab or esc to clear notes | enter to submit answer",
            let header = bottom.lastIndex(where: { line in
                guard line.hasPrefix("question "),
                    line.range(of: #"^question [0-9]+/[0-9]+ \([0-9]+ unanswered\)$"#, options: .regularExpression) != nil
                else { return false }
                let counts = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                return counts.count == 3 && counts[0] > 0 && counts[0] <= counts[1]
                    && counts[2] > 0 && counts[2] <= counts[1]
            })
        else { return false }
        // The footer must end the viewport: a later composer/work line makes a quoted frame inert.
        let hasSelectedChoice = bottom.suffix(from: bottom.index(after: header)).contains { line in
            guard line.hasPrefix("› ") else { return false }
            let parts = line.dropFirst(2).split(separator: ".", maxSplits: 1)
            return parts.count == 2 && Int(parts[0]).map { $0 > 0 } == true
                && !parts[1].trimmingCharacters(in: .whitespaces).isEmpty
        }
        return hasSelectedChoice
    }

    static func codexComposerState(_ trimmed: [String]) -> AgentState? {
        let bottom = trimmed.indices.filter { !trimmed[$0].isEmpty }.suffix(8)
        guard let footer = bottom.last,
            trimmed[footer].range(
                of: #"\? for shortcuts(?:\s+⚠ [0-9]+ warnings? · f2 to view)?$"#, options: .regularExpression) != nil,
            let composer = bottom.last(where: { trimmed[$0] == "›" || trimmed[$0].hasPrefix("› ") }),
            composer < footer
        else { return nil }
        let prompt = trimmed[composer].dropFirst().trimmingCharacters(in: .whitespaces)
        guard prompt.range(of: #"^[0-9]+\."#, options: .regularExpression) == nil,
            !trimmed[composer...footer].contains(where: { $0.contains("enter to submit answer") })
        else { return nil }
        // Read only the adjacent status paragraph; tips may wrap, while earlier prose is inert.
        let paragraph = trimmed[..<composer].reversed().drop(while: { $0.isEmpty })
            .prefix(while: { !$0.isEmpty }).prefix(40).reversed()
        let status = paragraph.prefix(while: { !$0.hasPrefix("└ tip:") }).joined(separator: " ")
        // Codex may append its background-terminal notice after the timer; other trailing text stays inert.
        if status.range(
            of: #"^• .*esc to interrupt\)(?: · [0-9]+ background terminals? running(?: · /ps to view)?(?: · /stop to close)?)?$"#,
            options: .regularExpression) != nil
        {
            return .thinking
        }
        return .waiting
    }

    /// Codex 0.163's approval overlay: a question followed by its numbered
    /// choices at the bottom of the viewport, where the composer would sit.
    func containsCodexApprovalPrompt(_ lines: [Substring]) -> Bool {
        let bottom = lines.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(12)
        guard let question = bottom.lastIndex(where: { Self.codexApprovalQuestions.contains($0) }) else {
            return false
        }
        let menu = bottom.suffix(from: bottom.index(after: question))
        var hasSelectedChoice = false
        var hasApproval = false
        var hasRejection = false
        for line in menu {
            if let choice = codexApprovalChoice(in: line) {
                hasSelectedChoice = hasSelectedChoice || choice.selected
                hasApproval = hasApproval || choice.label.hasPrefix("yes,")
                hasRejection = hasRejection || choice.label.hasPrefix("no,")
            } else if line == "›" || line.hasPrefix("› ") || containsThinkingCue(line) {
                // A later composer or work indicator means this is transcript,
                // even when the response quotes a complete numbered menu.
                return false
            }
        }
        return hasSelectedChoice && hasApproval && hasRejection
    }

    static let codexApprovalQuestions = [
        "would you like to run the following command?",
        "would you like to make the following edits?",
        "would you like to grant these permissions?",
        "would you like to send input to the existing terminal?",
    ]

    private static let codexApprovalChoices = [
        "yes, proceed",
        "yes, just this once",
        "yes, and don't ask again",
        "no, and tell codex what to do differently",
    ]

    static let attentionPromptHeadings = [
        "permission needed", "permission required", "needs permission", "approve pending request",
    ]

    func containsNeedsAttentionPrompt(_ text: String, agentKind: AgentKind?) -> Bool {
        if Self.attentionPromptHeadings.contains(where: { text.contains($0) }) {
            return true
        }

        if text.contains("[y/n]")
            || text.contains("[y/n/a]")
            || text.contains("[y/n/s]")
            || text.contains("[y/n/e]")
            || (agentKind == .antigravity && text.contains("approve/reject"))
        {
            return true
        }

        let hasSeparateChoices = text.contains("[y]") && text.contains("[n]")
        return hasSeparateChoices && containsActionPrompt(text)
    }

    func containsActionPrompt(_ text: String) -> Bool {
        text.contains("run ")
            || text.contains("allow")
            || text.contains("approve")
            || text.contains("proceed")
            || text.contains("continue")
    }

    func containsThinkingCue(_ text: String) -> Bool {
        text.contains("claude · thinking")
            || text.contains("claude is thinking")
            || text.contains("esc to interrupt")
            || text.contains("ctrl-c to interrupt")
    }

    /// *Live* activity lines Grok Build prints while a turn is in flight.
    /// Kept separate from Claude's interrupt cues so leftover Claude scrollback
    /// does not flip a Grok pane (see Grok identity tests).
    ///
    /// Deliberately excluded:
    /// - Past-tense `Thought for Xs` — remains in scrollback after the turn ends
    ///   and would re-arm sticky thinking forever.
    /// - Always-visible footer (`ctrl+c:cancel`) — present at the idle prompt.
    func containsGrokThinkingCue(_ text: String) -> Bool {
        text.contains("subagent running")
            // Live status / title while a turn is in flight (ASCII + unicode ellipsis).
            || text.contains("thinking...")
            || text.contains("thinking…")
            || text.contains(": thinking")
            || text.contains("- thinking -")
            || text.contains("thinking (grok")
    }

    func containsDoneCue(_ text: String) -> Bool {
        text.contains("awaiting your review")
            || text.contains("task complete")
            || text.contains("done ·")
            || text.contains("complete ·")
    }
}
