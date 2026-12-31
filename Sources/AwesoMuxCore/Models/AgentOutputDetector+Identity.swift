import AwesoMuxBridgeProtocol
import Foundation

extension AgentOutputDetector {
    func containsAgentContext(_ text: String, lines: [Substring]) -> Bool {
        containsStatefulAgentContext(lines)
            || containsConfidentGrokIdentity(text)
            || containsStrongHermesIdentity(lines, allowsPromptLaunch: true)
    }

    func containsStatefulAgentContext(_ lines: [Substring]) -> Bool {
        containsConfidentClaudeIdentity(lines, allowsPromptLaunch: true)
            || containsConfidentOpenCodeIdentity(lines)
            || containsConfidentCodexIdentity(lines)
            || containsConfidentAntigravityIdentity(lines)
            || containsConfidentGenericIdentity(lines, allowsPromptLaunch: true)
    }

    // `hasGrokIdentity` is threaded through rather than re-derived here: the
    // caller already scanned for it once (`containsConfidentGrokIdentity` at
    // the top of `detectedOutput`), and this is called twice per sample.
    func inferredAgentKind(
        lines: [Substring],
        allowsPromptLaunch: Bool,
        allowsGrokIdentity: Bool,
        hasGrokIdentity: Bool,
        hasStrongHermesIdentity: Bool
    ) -> AgentKind? {
        // Generic checked before Claude so a Muse/Cursor pane that mentions
        // "claude code" in prose does not get hijacked. Generic is prompt-anchored
        // (or banner-anchored for Muse) so plain prose mentioning these CLIs is safe.
        if containsConfidentGenericIdentity(lines, allowsPromptLaunch: allowsPromptLaunch) {
            return .generic
        }
        // Strong Hermes (splash/prompt) before all other provider text: leftover
        // agent docs in a Hermes viewport must still first-tag as Hermes.
        if hasStrongHermesIdentity {
            return .hermes
        }
        let hasClaudeIdentity = containsConfidentClaudeIdentity(
            lines,
            allowsPromptLaunch: allowsPromptLaunch
        )
        // Preserve Claude's established precedence over stale provider text.
        if hasClaudeIdentity {
            return .claudeCode
        }
        if allowsGrokIdentity, hasGrokIdentity {
            return .grok
        }
        if containsConfidentCodexIdentity(lines, allowsPromptLaunch: allowsPromptLaunch) {
            return .codex
        }
        if containsConfidentOpenCodeIdentity(lines, allowsPromptLaunch: allowsPromptLaunch) {
            return .openCode
        }
        if containsConfidentAntigravityIdentity(lines, allowsPromptLaunch: allowsPromptLaunch) {
            return .antigravity
        }
        return nil
    }

    // Prompt-anchored / title-anchored only: a bare "grok" appears in prose,
    // model names, and URLs far too often to tag a session on. Requires a shell
    // prompt (`$`/`❯`) launching `grok`, Grok's own prompt, or the terminal
    // title suffix awesoMux/Grok set (`… - grok`).
    func containsConfidentGrokIdentity(_ text: String) -> Bool {
        text.contains("$ grok")
            || text.contains("❯ grok")
            || text.contains("grok >")
            || text.contains("grok ›")
            || text.contains(" - grok")
            || text.hasSuffix(" grok")
            || text.contains("\ngrok\n")
    }

    private func containsConfidentClaudeIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool
    ) -> Bool {
        // Banner- and prompt-anchored only. A viewport that merely *mentions*
        // "claude code" or "claude ·" in prose, grep output, or another agent's
        // docs must not first-tag the pane Claude — that was the widest sticky
        // net. Keep genuine Claude Code splash/status lines working.
        if lineHasAnchoredPrefix(
            lines,
            [
                "claude code",
                "claude ·",
                "claude >",
                "claude ›",
            ])
        {
            return true
        }
        guard allowsPromptLaunch else {
            return false
        }
        return lineHasPromptLaunch(lines, command: "claude")
    }

    // Hermes heading or prompt-anchored launch. Bare "hermes" in
    // prose (NASA, mythology, a package name) is not identity, and neither is
    // a live `Ruminating…` status line on its own.
    /// Splash heading or a prompt-anchored `hermes` launch.
    func containsStrongHermesIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool
    ) -> Bool {
        if lineIsHermesHeading(lines) {
            return true
        }
        guard allowsPromptLaunch else {
            return false
        }
        return lineHasPromptLaunch(lines, command: "hermes")
    }

    /// Anchored live status only. Mid-line historical "ruminating" in a recap
    /// must not keep Thinking after the status line is gone.
    func containsHermesThinkingCue(_ lines: [Substring]) -> Bool {
        lineHasAnchoredPrefix(lines, ["ruminating"])
    }

    /// True when a line, after a *narrow* decorative strip, starts with one of
    /// the prefixes at a token boundary. Mid-sentence mentions do not match.
    private func lineHasAnchoredPrefix(_ lines: [Substring], _ prefixes: [String]) -> Bool {
        lines.contains { line in
            let content = dropDecorativePrefix(line)
            return prefixes.contains { prefix in
                hasTokenBoundedPrefix(content, prefix)
            }
        }
    }

    private func lineHasPromptLaunch(_ lines: [Substring], command: String) -> Bool {
        lineHasAnchoredPrefix(lines, ["$ \(command)", "❯ \(command)"])
    }

    /// Folded `hermes`, optionally `agent`, optionally `v0.21.3`-style version.
    /// Ordinary sentences (`hermes is a messaging protocol`) are not identity.
    private func lineIsHermesHeading(_ lines: [Substring]) -> Bool {
        lines.contains { line in
            let content = dropDecorativePrefix(line)
            guard hasTokenBoundedPrefix(content, "hermes") else {
                return false
            }
            var remaining = content.dropFirst("hermes".count).drop(while: \.isWhitespace)
            if remaining.isEmpty {
                return true
            }
            guard hasTokenBoundedPrefix(remaining, "agent") else {
                return false
            }
            remaining = remaining.dropFirst("agent".count).drop(while: \.isWhitespace)
            if remaining.isEmpty {
                return true
            }
            return remainderIsHermesBannerVersion(remaining)
        }
    }

    /// Optional `v` plus dotted digits, then trailing whitespace only.
    private func remainderIsHermesBannerVersion(_ rest: Substring) -> Bool {
        var remaining = rest
        if remaining.first == "v" {
            remaining = remaining.dropFirst()
        }
        guard remaining.first?.isNumber == true else {
            return false
        }
        var expectingDigit = false
        var index = remaining.startIndex
        while index < remaining.endIndex {
            let character = remaining[index]
            if character.isNumber {
                expectingDigit = false
                index = remaining.index(after: index)
                continue
            }
            if character == "." {
                if expectingDigit {
                    return false
                }
                expectingDigit = true
                index = remaining.index(after: index)
                continue
            }
            break
        }
        if expectingDigit {
            return false
        }
        return remaining[index...].allSatisfy(\.isWhitespace)
    }

    /// Needle at the start of the remaining line, not continuing an identifier
    /// (`$ claudecode` must not count as `$ claude`).
    func hasTokenBoundedPrefix(_ content: Substring, _ prefix: String) -> Bool {
        guard content.hasPrefix(prefix) else {
            return false
        }
        let rest = content.dropFirst(prefix.count)
        guard let next = rest.first else {
            return true
        }
        if prefix.last?.isLetter == true || prefix.last?.isNumber == true {
            return !next.isLetter && !next.isNumber
        }
        return true
    }

    /// Strip leading whitespace and known box-drawing / bullet chrome only.
    /// Quotes, brackets, asterisks, digits, and other punctuation stay so
    /// `(claude code)` / `42 claude code` cannot first-tag.
    func dropDecorativePrefix(_ line: Substring) -> Substring {
        line.drop(while: { $0.isWhitespace || $0.isAgentDecorativeGlyph })
    }

    // Codex has no status-hook identity at launch: its SessionStart hook event
    // only lands batched with the first prompt, so without a text signature the
    // pane shows the generic shell icon until the user types. Match the Codex
    // splash banner and a prompt-anchored launch. Prompt-anchored (not a bare
    // "codex" substring) so prose/paths naming codex don't mis-tag a shell.
    private func containsConfidentCodexIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool = true
    ) -> Bool {
        if lines.contains(where: { $0.contains("openai codex (") }) {
            return true
        }
        guard allowsPromptLaunch else {
            return false
        }
        return lines.contains { line in
            line.contains("$ codex") || line.contains("❯ codex")
        }
    }

    private func containsConfidentOpenCodeIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool = true
    ) -> Bool {
        guard allowsPromptLaunch else {
            return false
        }
        return lines.contains { line in
            line.contains("$ opencode") || line.contains("❯ opencode")
        }
    }

    private func containsConfidentAntigravityIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool = true
    ) -> Bool {
        if lineHasAnchoredPrefix(lines, ["google antigravity", "antigravity cli"]) {
            return true
        }
        guard allowsPromptLaunch else {
            return false
        }
        return lineHasPromptLaunch(lines, command: "agy")
            || lineHasPromptLaunch(lines, command: "antigravity")
    }

    private func containsConfidentGenericIdentity(
        _ lines: [Substring],
        allowsPromptLaunch: Bool
    ) -> Bool {
        if containsVersionedMuseBanner(lines) {
            return true
        }
        guard allowsPromptLaunch else {
            return false
        }
        return lines.contains { line in
            ["$ ", "❯ "].contains { marker in
                guard let markerRange = line.range(of: marker) else {
                    return false
                }
                let command = line[markerRange.upperBound...]
                    .prefix { !$0.isWhitespace }
                return AgentProcessRecognition.agentKind(forCommand: String(command)) == .generic
            }
        }
    }

    private func containsVersionedMuseBanner(_ lines: [Substring]) -> Bool {
        lines.contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[0] == "muse", parts[1] == "code" else {
                return false
            }
            let rawVersion = parts[2]
            let version = rawVersion.first == "v" ? rawVersion.dropFirst() : rawVersion[...]
            let components = version.split(separator: ".", omittingEmptySubsequences: false)
            return components.count >= 2
                && components.allSatisfy { component in
                    !component.isEmpty && component.allSatisfy { $0.isASCII && $0.isNumber }
                }
        }
    }
}

extension Character {
    /// Box-drawing and known bullet/block glyphs used as TUI chrome. Not
    /// arbitrary punctuation or digits — those wrap prose mentions.
    fileprivate var isAgentDecorativeGlyph: Bool {
        unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x2500...0x257F, 0x2580...0x259F:
                true
            case 0x2022, 0x2023, 0x2043, 0x2219,
                0x25AA, 0x25AB, 0x25B8, 0x25B9, 0x25BA,
                0x25C6, 0x25CB, 0x25CF, 0x25E6:
                true
            default:
                false
            }
        }
    }
}
