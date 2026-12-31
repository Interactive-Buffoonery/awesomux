import AwesoMuxConfig
import AppKit
import Carbon.HIToolbox
import SwiftUI
import UnicodeHygiene

extension KeyboardShortcutCatalog {
    static let splitRight = KeyBinding(
        id: "splitRight",
        action: "Split Right",
        key: "d",
        keyDisplay: "D"
    )

    static let splitDown = KeyBinding(
        id: "splitDown",
        action: "Split Down",
        key: "d",
        modifiers: [.command, .shift],
        keyDisplay: "D"
    )

    static let balanceSplits = KeyBinding(
        id: "balanceSplits",
        action: String(localized: "Balance Splits"),
        key: "b",
        modifiers: [.command, .option],
        keyDisplay: "B"
    )

    static let closePane = KeyBinding(
        id: "closePane",
        action: "Close Pane",
        key: "w",
        keyDisplay: "W"
    )

    static let find = KeyBinding(
        id: "find",
        action: "Find in Pane",
        key: "f",
        keyDisplay: "F"
    )

    static let scrollbackDump = KeyBinding(
        id: "scrollbackDump",
        action: "Show Scrollback",
        key: "f",
        modifiers: [.command, .shift],
        keyDisplay: "F"
    )

    static let previousPane = KeyBinding(
        id: "previousPane",
        action: "Previous Pane",
        key: "[",
        modifiers: [.command, .option],
        keyDisplay: "[",
        keySpokenName: "Left Bracket"
    )

    static let nextPane = KeyBinding(
        id: "nextPane",
        action: "Next Pane",
        key: "]",
        modifiers: [.command, .option],
        keyDisplay: "]",
        keySpokenName: "Right Bracket"
    )

    static let growActivePane = KeyBinding(
        id: "growActivePane",
        action: "Grow Active Pane",
        key: "=",
        modifiers: [.command, .option],
        keyDisplay: "=",
        keySpokenName: "Equals"
    )

    static let shrinkActivePane = KeyBinding(
        id: "shrinkActivePane",
        action: "Shrink Active Pane",
        key: "-",
        modifiers: [.command, .option],
        keyDisplay: "-",
        keySpokenName: "Minus"
    )

    // Pane MOVE family. `⌘⌥` arrows are clear globally: the only arrow-key
    // bindings in the app are the divider's keyboard resize, which is
    // focus-scoped (`.onKeyPress` fires only while the divider holds focus),
    // so it can't collide with these app-level command chords.
    static let movePaneUp = KeyBinding(
        id: "movePaneUp",
        action: "Move Pane Up",
        key: .upArrow,
        modifiers: [.command, .option],
        keyDisplay: "↑",
        keySpokenName: "Up Arrow"
    )

    static let movePaneDown = KeyBinding(
        id: "movePaneDown",
        action: "Move Pane Down",
        key: .downArrow,
        modifiers: [.command, .option],
        keyDisplay: "↓",
        keySpokenName: "Down Arrow"
    )

    static let movePaneLeft = KeyBinding(
        id: "movePaneLeft",
        action: "Move Pane Left",
        key: .leftArrow,
        modifiers: [.command, .option],
        keyDisplay: "←",
        keySpokenName: "Left Arrow"
    )

    static let movePaneRight = KeyBinding(
        id: "movePaneRight",
        action: "Move Pane Right",
        key: .rightArrow,
        modifiers: [.command, .option],
        keyDisplay: "→",
        keySpokenName: "Right Arrow"
    )

    // Pane SWAP. `⌘⌥S` is free: the only other `s` chord is Focus Sidebar
    // (`⌃⌘S`), and `⌘⌥` is the pane-family modifier (move/focus already live
    // there), so swap reads as part of the same group. Keyboard parity for the
    // center-zone drag-swap (WCAG 2.1.1).
    static let swapPaneWithNext = KeyBinding(
        id: "swapPaneWithNext",
        action: "Swap Pane With Next",
        key: "s",
        modifiers: [.command, .option],
        keyDisplay: "S"
    )

    // Six, not nine: six panes is already the point where each one is too
    // narrow to read, so ⌥⌘7–9 bought a direct chord for layouts nobody builds.
    // Seven-plus panes still work and stay reachable through Previous/Next Pane
    // — they just don't get a numbered row. Every binding here renders as a menu
    // row whether or not it is reachable (ADR-0002 — a disabled row is how the
    // chord stays ours), so this list's length is the menu's length. Raise it if
    // pane density ever changes.
    static let focusPaneBindings: [KeyBinding] = (1...6).map { index in
        let key = String(index)
        return KeyBinding(
            id: "focusPane\(index)",
            action: "Focus Pane \(index)",
            key: KeyEquivalent(Character(key)),
            modifiers: [.command, .option],
            keyDisplay: key,
            keySpokenName: key
        )
    }
}

extension KeyboardShortcutCatalog {
    static let nextAgentNeedingAttention = KeyBinding(
        id: "nextAgentNeedingAttention",
        action: String(localized: "Next Agent Needing Me", comment: "Navigate to the next actionable agent pane"),
        key: "j",
        modifiers: [.command, .option],
        keyDisplay: "J"
    )

    static let acknowledgeWorkspace = KeyBinding(
        id: "acknowledgeWorkspace",
        action: String(localized: "Mark Workspace as Seen", comment: "Clear workspace notifications without approving requests"),
        key: "k",
        modifiers: [.command, .shift],
        keyDisplay: "K"
    )

    /// Moves keyboard/VoiceOver focus TO the active remote permission prompt —
    /// the one deliberate, user-initiated focus move the accessibility contract
    /// requires (arrival never steals focus, so we must provide the route back).
    /// Default ⌘⇧A ("Authorize"); user-rebindable like every catalog entry.
    static let focusPermissionPrompt = KeyBinding(
        id: "focusPermissionPrompt",
        action: "Focus Permission Prompt",
        key: "a",
        modifiers: [.command, .shift],
        keyDisplay: "A"
    )

    static let togglePinWorkspace = KeyBinding(
        id: "togglePinWorkspace",
        action: "Pin or Unpin Workspace",
        key: "p",
        modifiers: [.command, .option],
        keyDisplay: "P"
    )

    static let toggleCommandPalette = KeyBinding(
        id: "toggleCommandPalette",
        action: "Command Palette",
        key: "k",
        keyDisplay: "K"
    )

    static let reloadGhosttyConfiguration = KeyBinding(
        id: "reloadGhosttyConfiguration",
        action: String(localized: "Reload Ghostty Configuration"),
        key: ",",
        modifiers: [.command, .shift],
        keyDisplay: ",",
        keySpokenName: "Comma"
    )

    static let showKeyboardCheatsheet = KeyBinding(
        id: "showKeyboardCheatsheet",
        action: "Keyboard Shortcuts",
        key: "/",
        keyDisplay: "/",
        keySpokenName: "Slash"
    )

    static let missionControl = KeyBinding(
        id: "missionControl", action: String(localized: "Mission Control"), key: "m",
        modifiers: [.command, .control], keyDisplay: "M"
    )

    static let focusSidebar = KeyBinding(
        id: "focusSidebar",
        action: "Focus Sidebar",
        key: "s",
        modifiers: [.command, .control],
        keyDisplay: "S"
    )

    static let sessionManager = KeyBinding(
        id: "sessionManager",
        action: "Session Manager",
        key: "s",
        modifiers: [.command, .shift],
        keyDisplay: "S"
    )

    static let toggleSidebarWidth = KeyBinding(
        id: "toggleSidebarWidth",
        action: "Collapse/Expand Sidebar",
        key: "\\",
        keyDisplay: "\\",
        keySpokenName: "Backslash"
    )

    static let toggleSidebarVisibility = KeyBinding(
        id: "toggleSidebarVisibility", action: "Hide/Show Sidebar", key: "\\",
        modifiers: [.command, .shift], keyDisplay: "\\", keySpokenName: "Backslash"
    )

    /// ⌥⌘T — "T" for transcript, in the `⌥⌘` family the other pane commands use
    /// (⌥⌘R rename, ⌥⌘S swap, ⌥⌘P pin). ⌘T opens a shell tab and ⇧⌘T reopens
    /// a closed workspace. AppKit's ⌥⌘T is Show Toolbar,
    /// which cannot collide here — awesoMux windows hide their title bar and
    /// have no toolbar.
    static let openAgentTranscript = KeyBinding(
        id: "openAgentTranscript",
        action: "Open Agent Transcript",
        key: "t",
        modifiers: [.command, .option],
        keyDisplay: "T"
    )

    static let jumpWorkspaces: [KeyBinding] = (1...9).map { index in
        let key = String(index)
        return KeyBinding(
            id: "jumpWorkspace\(index)",
            action: "Jump to Workspace \(index)",
            key: KeyEquivalent(Character(key)),
            keyDisplay: key,
            keySpokenName: key
        )
    }

    static let toggleFloatingPanel = KeyBinding(
        id: "toggleFloatingPanel",
        action: "Toggle Floating Panel",
        key: "'",
        keyDisplay: "'",
        keySpokenName: "Apostrophe"
    )

    static let togglePopUpTerminal = KeyBinding(
        id: "togglePopUpTerminal",
        action: "Toggle Terminal Companion",
        key: "'",
        modifiers: [.command, .shift],
        keyDisplay: "'",
        keySpokenName: "Apostrophe"
    )

    static let previousWorkspace = KeyBinding(
        id: "previousWorkspace",
        action: "Previous Workspace",
        key: "[",
        modifiers: [.command, .shift],
        keyDisplay: "[",
        keySpokenName: "Left Bracket"
    )

    static let nextWorkspace = KeyBinding(
        id: "nextWorkspace",
        action: "Next Workspace",
        key: "]",
        modifiers: [.command, .shift],
        keyDisplay: "]",
        keySpokenName: "Right Bracket"
    )
}
