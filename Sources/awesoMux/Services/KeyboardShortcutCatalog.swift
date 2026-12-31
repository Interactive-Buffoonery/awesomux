import AwesoMuxConfig
import AppKit
import Carbon.HIToolbox
import SwiftUI
import UnicodeHygiene

typealias ShortcutEventModifiers = SwiftUI.EventModifiers

struct KeyBinding: Identifiable {
    let id: String
    let action: String
    let key: KeyEquivalent
    let modifiers: ShortcutEventModifiers
    let displaySymbol: String
    let spokenForm: String
    let keyDisplay: String
    private let keySpokenName: String?

    init(
        id: String,
        action: String,
        key: KeyEquivalent,
        modifiers: ShortcutEventModifiers = .command,
        keyDisplay: String,
        // Required for any non-letter key (`[`, `]`, `=`, `-`, `;`, etc.).
        // Letters fall back to `"Key X"` so VoiceOver doesn't read a single
        // glyph as an ambiguous phoneme.
        keySpokenName: String? = nil
    ) {
        self.id = id
        self.action = action
        self.key = key
        self.modifiers = modifiers
        self.keyDisplay = keyDisplay
        self.keySpokenName = keySpokenName

        let displays = Self.modifierDisplays(for: modifiers)
        self.displaySymbol = displays.map(\.symbol).joined() + keyDisplay
        let spoken = keySpokenName ?? "Key \(keyDisplay.uppercased())"
        self.spokenForm = keyDisplay.isEmpty ? "" : (displays.map(\.spokenName) + [spoken]).joined(separator: " ")
    }

    /// False for a command that ships without a default shortcut.
    var isAssigned: Bool { !keyDisplay.isEmpty }

    var displayTokens: [String] {
        isAssigned ? Self.modifierDisplays(for: modifiers).map(\.symbol) + [keyDisplay] : []
    }

    func applying(_ override: ShortcutBindingConfig?) -> KeyBinding {
        guard let override,
            KeyboardShortcutCatalog.validationMessage(for: override) == nil,
            let resolved = ShortcutKeyResolver.keyEquivalent(for: override.key)
        else {
            return self
        }

        let normalizedModifiers = ShortcutEventModifiers(override.modifiers)
        return KeyBinding(
            id: id,
            action: action,
            key: resolved.key,
            modifiers: normalizedModifiers,
            keyDisplay: resolved.display,
            // Inherit the original tuned name only when the key itself is
            // unchanged. A rebind to a different key makes the old name a lie
            // VoiceOver reads aloud — better the generic "Key J" than "N".
            // Tuning wins over the resolver's own name on a same-key rebind:
            // the catalog overrode it for a reason, and changing modifiers is
            // not a reason to discard that. Compared on the key itself, not on
            // `display` — that is uppercased, and Unicode's locale-independent
            // uppercasing folds distinct keys together (U+0131 dotless i, a
            // real key on Turkish layouts, uppercases to plain "I").
            keySpokenName: (resolved.key.character == key.character ? keySpokenName : nil)
                ?? resolved.spokenName
        )
    }

    func matches(_ event: NSEvent) -> Bool {
        guard isAssigned, event.type == .keyDown,
            ShortcutEventMatcher.modifiersMatch(
                expected: modifiers.eventFlags,
                event: event
            )
        else {
            return false
        }

        return ShortcutEventMatcher.matches(key: key, event: event)
    }

    // macOS HIG modifier order: Control, Option, Shift, Command.
    // Do not reorder — display and spoken form both depend on this sequence.
    private static func modifierDisplays(for modifiers: ShortcutEventModifiers) -> [ModifierDisplay] {
        [
            modifiers.contains(.control) ? .control : nil,
            modifiers.contains(.option) ? .option : nil,
            modifiers.contains(.shift) ? .shift : nil,
            modifiers.contains(.command) ? .command : nil,
        ].compactMap { $0 }
    }
}

struct KeyboardShortcutEntry: Identifiable {
    let id: String
    let action: String
    let bindings: [KeyBinding]
    let detail: String?
    let keywords: [String]

    init(
        id: String,
        action: String,
        bindings: [KeyBinding],
        detail: String? = nil,
        keywords: [String] = []
    ) {
        self.id = id
        self.action = action
        self.bindings = bindings
        self.detail = detail
        self.keywords = keywords
    }

    init(
        _ binding: KeyBinding,
        detail: String? = nil,
        keywords: [String] = []
    ) {
        self.init(
            id: binding.id,
            action: binding.action,
            bindings: [binding],
            detail: detail,
            keywords: keywords
        )
    }

    func matches(query: String, in sectionTitle: String) -> Bool {
        let foldedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard !foldedQuery.isEmpty else {
            return true
        }

        let haystacks =
            [
                sectionTitle,
                action,
                detail,
            ].compactMap { $0 }
            + keywords
            + bindings.flatMap { [$0.displaySymbol, $0.spokenForm] }

        return haystacks.contains { haystack in
            haystack
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .contains(foldedQuery)
        }
    }
}

enum KeyboardShortcutCatalog {
    static let newWorkspace = KeyBinding(
        id: "newWorkspace",
        action: "New Workspace",
        key: "n",
        keyDisplay: "N",
        // Without this, spokenForm defaults to "Command Key N" — clunky
        // mid-sentence in the welcome tour and empty-state copy that name
        // this shortcut in prose, not just a standalone chip.
        keySpokenName: "N"
    )

    static let newWorkspaceInCurrentDirectory = KeyBinding(
        id: "newWorkspaceInCurrentDirectory",
        action: "New Workspace in Current Directory",
        key: "n",
        modifiers: [.command, .option],
        keyDisplay: "N"
    )

    static let newWorkspaceGroup = KeyBinding(
        id: "newWorkspaceGroup",
        action: "New Workspace Group…",
        key: "n",
        modifiers: [.command, .control],
        keyDisplay: "N"
    )

    static let newShellTab = KeyBinding(
        id: "newShellTab",
        action: String(localized: "New Shell Tab"),
        key: "t",
        keyDisplay: "T"
    )

    static let openTerminalBrowser = KeyBinding(
        id: "openTerminalBrowser",
        action: String(localized: "Open Terminal Browser", comment: "Pane command to open Terminal Browser"),
        key: KeyEquivalent("\0"), modifiers: [], keyDisplay: ""
    )

    static let browserSettingsID = "browserSettings"
    static var browserSettingsTitle: String {
        String(localized: "Browser Settings…", comment: "Command that opens Browser settings")
    }

    static let openGitHubIssueID = "openGitHubIssue"
    static var openGitHubIssueTitle: String {
        String(localized: "GitHub Issue…", comment: "Command to open a GitHub issue tab")
    }

    static let toggleCompanionTabID = "toggleCompanionTab"

    static func companionTabTitle(isCompanion: Bool) -> String {
        isCompanion ? String(localized: "Move Back to Tabs") : String(localized: "Show Side by Side")
    }

    static let setRemoteFileContextID = "setRemoteFileContext"

    static let openMarkdownFile = KeyBinding(
        id: "openMarkdownFile",
        action: "Open Markdown File…",
        key: "o",
        keyDisplay: "O"
    )

    // Document tab cycling. `⌃⌘` brackets are clear: `⌘⌥[/]` is pane focus and
    // `⌘⇧[/]` is workspace switching, so each bracket family keeps one modifier
    // set. App-level commands per ADR-0020 — never Ghostty keybindings.
    static let previousDocumentTab = KeyBinding(
        id: "previousDocumentTab",
        action: String(localized: "Previous Tab"),
        key: "[",
        modifiers: [.command, .control],
        keyDisplay: "[",
        keySpokenName: "Left Bracket"
    )

    static let nextDocumentTab = KeyBinding(
        id: "nextDocumentTab",
        action: String(localized: "Next Tab"),
        key: "]",
        modifiers: [.command, .control],
        keyDisplay: "]",
        keySpokenName: "Right Bracket"
    )

    // The strip's per-tab close X refuses first responder (INT-562), so
    // keyboard users need an app-level close. `⌃⌘W` extends the close family
    // (⌘W pane, ⇧⌘W workspace) with the document-tab modifier set.
    static let closeDocumentTab = KeyBinding(
        id: "closeDocumentTab",
        action: String(localized: "Close Tab"),
        key: "w",
        modifiers: [.command, .control],
        keyDisplay: "W"
    )

    // The transcript tab's Resume button refuses first responder for the same
    // focus-safety reason as the close X (INT-562), so it is unreachable with
    // Full Keyboard Access — and unlike Send to Agent, whose click only opens a
    // keyboard-operable composer, Resume fires a terminal-affecting action
    // directly. `⌃⌘R` keeps the document-tab modifier set (⌃⌘[/] cycle, ⌃⌘W
    // close); ⇧⌘R and ⌥⌘R are already rename.
    static let resumeAgentSession = KeyBinding(
        id: "resumeAgentSession",
        action: "Resume Agent Session",
        key: "r",
        modifiers: [.command, .control],
        keyDisplay: "R"
    )

    static let renameWorkspace = KeyBinding(
        id: "renameWorkspace",
        action: "Rename Workspace",
        key: "r",
        modifiers: [.command, .shift],
        keyDisplay: "R"
    )

    static let renamePane = KeyBinding(
        id: "renamePane",
        action: "Rename Pane",
        key: "r",
        modifiers: [.command, .option],
        keyDisplay: "R"
    )

    static let closeWorkspace = KeyBinding(
        id: "closeWorkspace",
        action: "Close Workspace",
        key: "w",
        modifiers: [.command, .shift],
        keyDisplay: "W"
    )

    // Option layer on the close-workspace chord: soft close (⇧⌘W) is
    // undoable via reopen, clear (⌥⇧⌘W) is permanent — INT-282.
    static let clearWorkspace = KeyBinding(
        id: "clearWorkspace",
        action: "Clear Workspace",
        key: "w",
        modifiers: [.command, .shift, .option],
        keyDisplay: "W"
    )

    static let reopenClosedWorkspace = KeyBinding(
        id: "reopenClosedWorkspace",
        action: "Reopen Closed Workspace",
        key: "t",
        modifiers: [.command, .shift],
        keyDisplay: "T"
    )

}

extension KeyboardShortcutCatalog {
    static func resolved(_ binding: KeyBinding, keyboard: KeyboardConfig) -> KeyBinding {
        binding.applying(keyboard.shortcuts[binding.id])
    }

    static func resolved(_ bindings: [KeyBinding], keyboard: KeyboardConfig) -> [KeyBinding] {
        bindings.map { resolved($0, keyboard: keyboard) }
    }

    static func commandPaletteDisplaySymbol(keyboard: KeyboardConfig) -> String {
        resolved(toggleCommandPalette, keyboard: keyboard).displaySymbol
    }

    static func allBindings() -> [KeyBinding] {
        allBindings(keyboard: .defaultValue)
    }

    static func allBindings(keyboard: KeyboardConfig) -> [KeyBinding] {
        settingsSections(keyboard: keyboard)
            .flatMap(\.entries)
            .flatMap(\.bindings)
    }

    static func collision(
        for candidate: ShortcutBindingConfig,
        assigning bindingID: String,
        keyboard: KeyboardConfig
    ) -> KeyBinding? {
        guard let defaultBinding = defaultBindingsByID[bindingID] else {
            return nil
        }
        let candidateBinding = defaultBinding.applying(candidate)
        return allBindings(keyboard: keyboard).first { binding in
            binding.id != bindingID
                && binding.key == candidateBinding.key
                && binding.modifiers == candidateBinding.modifiers
        }
    }

    static func validationMessage(for candidate: ShortcutBindingConfig) -> String? {
        guard ShortcutKeyResolver.keyEquivalent(for: candidate.key) != nil else {
            return "That key can't be used as a shortcut."
        }
        guard candidate.modifiers.contains(.command) else {
            return "Shortcuts must include the Command key."
        }
        guard !isReservedSystemShortcut(candidate) else {
            return "That shortcut is reserved by macOS."
        }
        return nil
    }

    private static func isReservedSystemShortcut(_ candidate: ShortcutBindingConfig) -> Bool {
        let modifiers = Set(candidate.modifiers)
        guard modifiers == [.command] else { return false }
        return ["h", "m", "q"].contains(candidate.key.lowercased())
    }

    private static let defaultBindingsByID = Dictionary(
        uniqueKeysWithValues: allBindings().map { ($0.id, $0) }
    )
}
