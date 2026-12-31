import AwesoMuxBridgeProtocol
import Foundation

public struct AgentOutputDetection: Equatable, Sendable {
    public enum CodexUI: Equatable, Sendable { case question, composer }
    public var state: AgentState
    public var agentKind: AgentKind?
    /// Whether the kind was proven by an authoritative source (the live
    /// foreground process `comm`) rather than guessed from scraped viewport
    /// text. Only an authoritative kind may reclaim a pane already tagged with
    /// a different non-shell kind — a scraped signature still sitting in the
    /// scrollback must not. Text detections leave this `false`.
    public var agentKindIsAuthoritative: Bool
    /// Positively framed current Codex controls, distinct from transcript prose.
    public var codexUI: CodexUI?
    public var isLiveCodexQuestion: Bool { codexUI == .question }

    public init(
        state: AgentState,
        agentKind: AgentKind? = nil,
        agentKindIsAuthoritative: Bool = false,
        codexUI: CodexUI? = nil
    ) {
        self.state = state
        self.agentKind = agentKind
        self.agentKindIsAuthoritative = agentKindIsAuthoritative
        self.codexUI = codexUI
    }
}

public struct AgentOutputDetector: Sendable {
    public init() {}

    public func attentionCue(
        in visibleText: String, liveAgentKind: AgentKind, inferredAgentKind: AgentKind? = nil
    ) -> String? {
        let originalLines = visibleText.split(separator: "\n", omittingEmptySubsequences: false)
        let normalized = visibleText.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        if liveAgentKind == .codex {
            guard containsCodexApprovalPrompt(lines) else { return nil }
            let bottom = trimmed.indices.filter { !trimmed[$0].isEmpty }.suffix(12)
            guard let question = bottom.last(where: { Self.codexApprovalQuestions.contains(trimmed[$0]) }),
                let lastChoice = bottom.last(where: { codexApprovalChoice(in: trimmed[$0]) != nil })
            else { return nil }
            return (question...lastChoice).map { index in
                let raw = String(originalLines[index])
                // Only numbered menu rows normalize indentation and the moving selection arrow.
                return codexApprovalChoice(in: raw)?.text ?? raw
            }.joined(separator: "\n")
        }
        let cueAgentKind = liveAgentKind == .shell ? inferredAgentKind : liveAgentKind
        guard containsNeedsAttentionPrompt(normalized, agentKind: cueAgentKind) else { return nil }
        let isChoice: (String) -> Bool = { $0.contains("[y]") || $0.contains("[n]") || $0.contains("[y/") }
        let isHeading: (String) -> Bool = { line in
            let content = dropDecorativePrefix(line[...])
            return Self.attentionPromptHeadings.contains { hasTokenBoundedPrefix(content, $0) }
        }
        // An older structured prompt must not hide a newer introductory permission request.
        guard
            let last = trimmed.lastIndex(where: {
                isChoice($0) || (!$0.hasPrefix("-") && containsNeedsAttentionPrompt($0, agentKind: cueAgentKind))
            })
        else { return nil }
        let start: Int
        let end: Int
        if !isChoice(trimmed[last]) {
            let paragraphStart = trimmed[..<last].lastIndex(where: \.isEmpty).map { $0 + 1 } ?? 0
            start =
                isHeading(trimmed[last])
                ? last
                : (trimmed[paragraphStart..<last].lastIndex(where: { $0.hasPrefix("command:") }) ?? last)
            // Without a choice row, use the first body paragraph as the
            // request boundary so unrelated output stays out of the cue.
            if trimmed[start].hasPrefix("command:"), trimmed[start] != "command:" {
                end = (trimmed[(start + 1)...].firstIndex(where: \.isEmpty) ?? trimmed.endIndex) - 1
            } else if let body = trimmed[(start + 1)...].firstIndex(where: { !$0.isEmpty }) {
                end = (trimmed[body...].firstIndex(where: \.isEmpty) ?? trimmed.endIndex) - 1
            } else {
                end = last
            }
        } else {
            end = last
            start = choicePromptStart(in: trimmed, last: last, isChoice: isChoice, isHeading: isHeading)
        }
        // Recognition folds case; identity preserves the actual command text, including case and accents.
        return originalLines[start...end].joined(separator: "\n")
    }

    private func choicePromptStart(
        in trimmed: [String], last: Int, isChoice: (String) -> Bool, isHeading: (String) -> Bool
    ) -> Int {
        let hasInlineQuestion: (String) -> Bool = { line in
            let choice = ["[y", "[n]"].compactMap { line.range(of: $0)?.lowerBound }.min()
            return choice.map { !line[..<$0].trimmingCharacters(in: .whitespaces).isEmpty } ?? false
        }
        var firstChoice = last
        while firstChoice > 0, !hasInlineQuestion(trimmed[firstChoice]),
            trimmed[firstChoice - 1].isEmpty || isChoice(trimmed[firstChoice - 1])
        {
            firstChoice -= 1
        }
        // A question-bearing choice row starts a new block, even directly after older choices.
        let lowerBound = trimmed[..<firstChoice].lastIndex(where: isChoice).map { $0 + 1 } ?? 0
        let paragraphStart = trimmed[lowerBound..<firstChoice].lastIndex(where: \.isEmpty).map { $0 + 1 } ?? lowerBound
        if let marker = trimmed[paragraphStart..<firstChoice].lastIndex(where: isHeading) {
            return marker
        } else if let command = trimmed[paragraphStart..<firstChoice].lastIndex(where: { $0.hasPrefix("command:") }) {
            return command
        } else if hasInlineQuestion(trimmed[firstChoice]) {
            return firstChoice
        } else if let question = trimmed[paragraphStart..<firstChoice].lastIndex(where: { line in
            !line.hasPrefix("-") && containsActionPrompt(line)
        }) {
            return question
        } else {
            return trimmed[paragraphStart..<firstChoice].lastIndex(where: { !$0.isEmpty }) ?? firstChoice
        }
    }

    public func detectedState(
        in visibleText: String,
        assumingAgentContext: Bool = false,
        liveAgentKind: AgentKind = .shell
    ) -> AgentState? {
        detectedOutput(
            in: visibleText,
            assumingAgentContext: assumingAgentContext,
            liveAgentKind: liveAgentKind
        )?.state
    }

    public func detectedOutput(
        in visibleText: String,
        assumingAgentContext: Bool = false,
        liveAgentKind: AgentKind = .shell
    ) -> AgentOutputDetection? {
        // locale: nil, not .current — every needle below is ASCII, and a
        // locale-sensitive fold breaks matching outright (Turkish İ/ı turns
        // "THINKING" into "thınkıng"). Case-insensitive folding already
        // lowercases, so no second .lowercased() pass over the viewport.
        let normalized =
            visibleText
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        // A live Codex pane may get no hooks (shared app-server), and its launch
        // banner scrolls away, so the live identity stands in for agent context.
        let liveKindIsCodex = liveAgentKind == .codex
        guard
            assumingAgentContext || liveAgentKind == .hermes || liveKindIsCodex
                || containsAgentContext(normalized, lines: lines)
        else {
            return nil
        }

        // Current native controls outrank provider/work prose left in the transcript.
        if liveKindIsCodex {
            if containsCodexQuestionPrompt(lines) {
                return AgentOutputDetection(state: .needsAttention, agentKind: .codex, codexUI: .question)
            }
            if let composerState = Self.codexComposerState(lines.map { $0.trimmingCharacters(in: .whitespaces) }) {
                return AgentOutputDetection(state: composerState, agentKind: .codex, codexUI: .composer)
            }
        }

        let context = cueContext(normalized, lines: lines, liveAgentKind: liveAgentKind, assumingAgentContext: assumingAgentContext)
        return activity(in: normalized, lines: lines, liveAgentKind: liveAgentKind, context: context)
    }

    private struct CueContext {
        let hasGrokIdentity: Bool
        let hasStrongHermesIdentity: Bool
        let treatAsHermes: Bool
        let canEvaluateStateCues: Bool
        let canEvaluateAttentionCues: Bool
        let stateCueAgentKind: AgentKind?
        let attentionCueAgentKind: AgentKind?
    }

    private func cueContext(
        _ normalized: String, lines: [Substring], liveAgentKind: AgentKind, assumingAgentContext: Bool
    ) -> CueContext {
        let liveKindIsCodex = liveAgentKind == .codex
        let hasStatefulAgentContext = containsStatefulAgentContext(lines)
        let hasGrokIdentity = containsConfidentGrokIdentity(normalized)
        let hasStrongHermesIdentity = containsStrongHermesIdentity(
            lines,
            allowsPromptLaunch: true
        )
        let treatAsHermes = hasStrongHermesIdentity || liveAgentKind == .hermes
        let canEvaluateStateCues =
            hasStatefulAgentContext
            || liveKindIsCodex
            || (assumingAgentContext
                && !hasGrokIdentity
                && !hasStrongHermesIdentity)
        let canEvaluateAttentionCues =
            hasStatefulAgentContext
            || liveKindIsCodex
            || assumingAgentContext
            || hasGrokIdentity
            || hasStrongHermesIdentity
            || liveAgentKind == .hermes
        let stateCueAgentKind = inferredAgentKind(
            lines: lines,
            allowsPromptLaunch: false,
            allowsGrokIdentity: false,
            hasGrokIdentity: hasGrokIdentity,
            hasStrongHermesIdentity: hasStrongHermesIdentity
        )
        let attentionCueAgentKind =
            hasGrokIdentity
            ? AgentKind.grok
            : (hasStrongHermesIdentity ? AgentKind.hermes : stateCueAgentKind)
        return CueContext(
            hasGrokIdentity: hasGrokIdentity, hasStrongHermesIdentity: hasStrongHermesIdentity, treatAsHermes: treatAsHermes,
            canEvaluateStateCues: canEvaluateStateCues, canEvaluateAttentionCues: canEvaluateAttentionCues,
            stateCueAgentKind: stateCueAgentKind, attentionCueAgentKind: attentionCueAgentKind)
    }

    private func activity(
        in normalized: String, lines: [Substring], liveAgentKind: AgentKind, context: CueContext
    ) -> AgentOutputDetection? {
        let liveKindIsCodex = liveAgentKind == .codex

        // Grok Build currently does not invoke plugin lifecycle hooks (verified
        // against 0.2.x), so the sidebar cannot rely on UserPromptSubmit /
        // PreToolUse for thinking. When the viewport is confidently Grok, honor
        // *live* Grok activity cues only — never past-tense "Thought for …"
        // scrollback, which sticks after the turn ends. Live activity is checked
        // BEFORE attention so a mid-turn subagent transcript that still contains
        // an old `[y/n]` line does not beat an active thinking cue.
        if context.hasGrokIdentity && containsGrokThinkingCue(normalized) {
            return AgentOutputDetection(state: .thinking, agentKind: .grok)
        }

        if context.treatAsHermes && containsHermesThinkingCue(lines) {
            return AgentOutputDetection(state: .thinking, agentKind: .hermes)
        }

        // Codex attention must come from its live interactive UI, never from
        // prose: a hookless (shared app-server) pane has no hook to correct it.
        if liveKindIsCodex
            ? containsCodexApprovalPrompt(lines)
            : context.canEvaluateAttentionCues
                && containsNeedsAttentionPrompt(
                    normalized,
                    agentKind: liveAgentKind == .shell ? context.attentionCueAgentKind : liveAgentKind
                )
        {
            return AgentOutputDetection(state: .needsAttention, agentKind: context.attentionCueAgentKind)
        }

        // Claude thinking/done needles must not drive Hermes (or Grok): leftover
        // Claude chrome is common after SSH, and Hermes has no Stop hooks to
        // clear a false `.thinking` or `.done`.
        let skipClaudeStateCues =
            context.treatAsHermes
            || context.hasGrokIdentity
            || liveAgentKind == .grok
        if context.canEvaluateStateCues && !skipClaudeStateCues && containsThinkingCue(normalized) {
            return AgentOutputDetection(state: .thinking, agentKind: context.stateCueAgentKind)
        }

        // Codex ends a turn at its composer, not with completion prose.
        if context.canEvaluateStateCues && !skipClaudeStateCues && !liveKindIsCodex && containsDoneCue(normalized) {
            return AgentOutputDetection(state: .done, agentKind: context.stateCueAgentKind)
        }

        // Identity without a live activity cue: light the Grok/Codex/… icon and
        // report `.waiting`. For most kinds the reducer treats text-waiting as
        // kind-only (no state change). For Grok and Hermes, the reducer allows
        // waiting to clear sticky thinking while plugin Stop hooks stay dead.
        let inferredKind = inferredAgentKind(
            lines: lines,
            allowsPromptLaunch: true,
            allowsGrokIdentity: true,
            hasGrokIdentity: context.hasGrokIdentity,
            hasStrongHermesIdentity: context.hasStrongHermesIdentity
        )
        // A bannerless Codex viewport counts as idle only at its composer, so
        // a transcript overlay or pager mid-turn cannot clear thinking.
        let hasCodexComposer =
            liveKindIsCodex && lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("›") }
        let agentKind =
            inferredKind ?? (liveAgentKind == .hermes || hasCodexComposer ? liveAgentKind : nil)
        if let agentKind {
            return AgentOutputDetection(state: .waiting, agentKind: agentKind)
        }

        return nil
    }

    public func observesAgentContext(in visibleText: String) -> Bool {
        let normalized =
            visibleText
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        return containsAgentContext(normalized, lines: lines)
    }

    public func stateForCommandFinished(
        exitCode: Int16,
        agentWasActive: Bool,
        liveAgentKind: AgentKind = .shell
    ) -> AgentState? {
        guard exitCode >= 0 else {
            return nil
        }

        guard agentWasActive else {
            return nil
        }

        // Hook-capable kinds own turn completion (Stop → waiting). A tool's
        // shell exit must not paint Done while Claude/Codex/Grok/etc. still
        // drive the pane — Grok especially, since its plugin hooks do not fire
        // today and shell exits were the only signal reaching the tile.
        if exitCode == 0, liveAgentKind.usesReliableHooks {
            return nil
        }

        return exitCode == 0 ? .done : .error
    }
}
