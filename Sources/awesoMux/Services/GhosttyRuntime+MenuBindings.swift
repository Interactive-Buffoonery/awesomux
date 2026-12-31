import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import os

extension GhosttyRuntime {
    /// Last collision set the menu-binding-collision warning actually logged.
    /// `makeGhosttyConfig` (and therefore `logMenuBindingCollisionsIfAny`) runs
    /// on every `initialize()`/`reload()`/`applyTerminalAppearance(_:)` call —
    /// including the 75ms-debounced settings-drag path in
    /// `TerminalAppearanceSync.swift` — so a single slider drag can trigger it
    /// dozens of times. A `Set` (not a fire-once `Bool` like
    /// `didLogConfigEnvironment`) so a collision set that clears and later
    /// reappears logs again instead of going silent forever after the first hit.
    private static var lastLoggedCollisions: Set<String> = []

    /// Compares awesoMux's ~25 CommandGroup menu shortcuts against
    /// currently-configured libghostty bindings, except the intentional
    /// Reload Ghostty Configuration overlap. This only warns on collisions,
    /// it does not change dispatch order (reordering would break every
    /// existing menu shortcut, since they're outside libghostty's binding
    /// config by design).
    ///
    /// `isConfiguredBinding` is injected so tests can stub it without a real
    /// `ghostty_config_t`; the production call site wires
    /// `ghostty_config_key_is_binding`.
    nonisolated static func detectMenuBindingCollisions(
        catalogBindings: [KeyBinding],
        isConfiguredBinding: (KeyBinding) -> Bool
    ) -> [String] {
        catalogBindings.filter(isConfiguredBinding).map { binding in
            "\(binding.action) (\(binding.displaySymbol))"
        }
    }

    // This covers only KeyboardShortcutCatalog's current
    // punctuation/arrow characters, not a full US or non-US keyboard layout.
    // Extend it when the catalog grows.
    // `internal` (not private) so the table's entries are unit-testable.
    nonisolated static let catalogPhysicalKeyCodes: [Character: UInt32] = [
        ",": UInt32(kVK_ANSI_Comma),
        "[": UInt32(kVK_ANSI_LeftBracket),
        "]": UInt32(kVK_ANSI_RightBracket),
        "=": UInt32(kVK_ANSI_Equal),
        "-": UInt32(kVK_ANSI_Minus),
        "'": UInt32(kVK_ANSI_Quote),
        "\\": UInt32(kVK_ANSI_Backslash),
        KeyEquivalent.upArrow.character: UInt32(kVK_UpArrow),
        KeyEquivalent.downArrow.character: UInt32(kVK_DownArrow),
        KeyEquivalent.leftArrow.character: UInt32(kVK_LeftArrow),
        KeyEquivalent.rightArrow.character: UInt32(kVK_RightArrow),
    ]

    /// Builds a `ghostty_input_key_s` from each catalog `KeyBinding` and asks
    /// libghostty whether it already owns that chord as a binding, logging
    /// any hits (de-duped against `lastLoggedCollisions` — see
    /// `shouldLogCollisions`). The diagnostic populates the macOS hardware
    /// keycode for KeyboardShortcutCatalog's current punctuation/arrow entries
    /// so libghostty can match both literal-character and physical-key config
    /// triggers. `.text` and `.unshifted_codepoint` still come from the
    /// catalog's base/unshifted `KeyBinding.character` (shift is carried
    /// separately in `.modifiers`), not a real keyboard layout's shifted
    /// output — an unusual layout could theoretically still diverge, but
    /// that's an accepted limit of this diagnostic.
    func logMenuBindingCollisionsIfAny(config: ghostty_config_t) {
        let collisions = Self.detectMenuBindingCollisions(
            catalogBindings: KeyboardShortcutCatalog.allBindings()
        ) { binding in
            if Self.isExpectedReloadBinding(binding, config: config) { return false }
            var keyEvent = ghostty_input_key_s()
            keyEvent.action = GHOSTTY_ACTION_PRESS
            keyEvent.mods = GhosttyInputMapper.modifiers(binding.modifiers.toNSEventModifierFlags())
            keyEvent.unshifted_codepoint = UInt32(binding.key.character.unicodeScalars.first?.value ?? 0)
            if let keycode = Self.catalogPhysicalKeyCodes[binding.key.character] {
                keyEvent.keycode = keycode
            }
            return String(binding.key.character).withCString { ptr in
                keyEvent.text = ptr
                return ghostty_config_key_is_binding(config, keyEvent)
            }
        }
        let collisionSet = Set(collisions)
        defer { Self.lastLoggedCollisions = collisionSet }
        guard Self.shouldLogCollisions(collisionSet, lastLogged: Self.lastLoggedCollisions) else { return }
        Self.configEnvironmentLogger.warning(
            "possible menu-binding collision (assumes US ANSI layout) for: \(collisions.joined(separator: ", "), privacy: .public)"
        )
    }

    nonisolated static func isExpectedReloadBinding(_ binding: KeyBinding, config: ghostty_config_t) -> Bool {
        let expected = KeyboardShortcutCatalog.reloadGhosttyConfiguration
        guard binding.id == expected.id,
            binding.key == expected.key,
            binding.modifiers == expected.modifiers
        else { return false }
        let action = "reload_config"
        let trigger = action.withCString { ghostty_config_trigger(config, $0, UInt(action.utf8.count)) }
        guard trigger.mods == GhosttyInputMapper.modifiers([.command, .shift]) else { return false }
        // Physical and Unicode bindings can coexist for the same chord. The
        // inverse action lookup proves only one; keep warning if another exists.
        var otherRepresentation = ghostty_input_key_s()
        otherRepresentation.action = GHOSTTY_ACTION_PRESS
        otherRepresentation.mods = trigger.mods
        switch trigger.tag {
        case GHOSTTY_TRIGGER_UNICODE:
            guard trigger.key.unicode == 44 else { return false }
            otherRepresentation.keycode = UInt32(kVK_ANSI_Comma)
            return !ghostty_config_key_is_binding(config, otherRepresentation)
        case GHOSTTY_TRIGGER_PHYSICAL:
            guard trigger.key.physical == GHOSTTY_KEY_COMMA else { return false }
            otherRepresentation.keycode = UInt32.max
            otherRepresentation.unshifted_codepoint = 44
            return ",".withCString { text in
                otherRepresentation.text = text
                return !ghostty_config_key_is_binding(config, otherRepresentation)
            }
        default:
            return false
        }
    }

    /// Pure de-dupe decision, split out from `logMenuBindingCollisionsIfAny`
    /// so it's testable without a real `ghostty_config_t`: should
    /// `newCollisions` produce a new warning log, given what was logged last
    /// time? A no-collision result never logs (nothing to warn about); a
    /// repeat of the same non-empty set is treated as already-reported.
    nonisolated static func shouldLogCollisions(
        _ newCollisions: Set<String>,
        lastLogged: Set<String>
    ) -> Bool {
        !newCollisions.isEmpty && newCollisions != lastLogged
    }

    /// Ghostty may emit app/window/workspace actions from user keybindings.
    /// awesoMux owns those commands through SwiftUI menus, the command palette,
    /// and `KeyboardShortcutCatalog`; known Ghostty application actions are
    /// claimed here so libghostty treats them as handled, but they do not become
    /// a parallel command surface. Terminal-surface callbacks that need bridge
    /// integration stay in `action(_:,target:action:)`.
    nonisolated static func shouldClaimIgnoredGhosttyApplicationAction(
        _ tag: ghostty_action_tag_e
    ) -> Bool {
        switch tag {
        case GHOSTTY_ACTION_QUIT,
            GHOSTTY_ACTION_NEW_WINDOW,
            GHOSTTY_ACTION_NEW_TAB,
            GHOSTTY_ACTION_CLOSE_TAB,
            GHOSTTY_ACTION_NEW_SPLIT,
            GHOSTTY_ACTION_CLOSE_ALL_WINDOWS,
            GHOSTTY_ACTION_TOGGLE_MAXIMIZE,
            GHOSTTY_ACTION_TOGGLE_FULLSCREEN,
            GHOSTTY_ACTION_TOGGLE_TAB_OVERVIEW,
            GHOSTTY_ACTION_TOGGLE_WINDOW_DECORATIONS,
            GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL,
            GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE,
            GHOSTTY_ACTION_TOGGLE_VISIBILITY,
            GHOSTTY_ACTION_TOGGLE_BACKGROUND_OPACITY,
            GHOSTTY_ACTION_MOVE_TAB,
            GHOSTTY_ACTION_GOTO_TAB,
            GHOSTTY_ACTION_GOTO_SPLIT,
            GHOSTTY_ACTION_GOTO_WINDOW,
            GHOSTTY_ACTION_RESIZE_SPLIT,
            GHOSTTY_ACTION_EQUALIZE_SPLITS,
            GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM,
            GHOSTTY_ACTION_PRESENT_TERMINAL,
            GHOSTTY_ACTION_RESET_WINDOW_SIZE,
            GHOSTTY_ACTION_INITIAL_SIZE,
            GHOSTTY_ACTION_INSPECTOR,
            GHOSTTY_ACTION_SHOW_GTK_INSPECTOR,
            GHOSTTY_ACTION_RENDER_INSPECTOR,
            GHOSTTY_ACTION_OPEN_CONFIG,
            GHOSTTY_ACTION_RELOAD_CONFIG,
            GHOSTTY_ACTION_CONFIG_CHANGE,
            GHOSTTY_ACTION_CLOSE_WINDOW,
            GHOSTTY_ACTION_FLOAT_WINDOW,
            GHOSTTY_ACTION_UNDO,
            GHOSTTY_ACTION_REDO,
            GHOSTTY_ACTION_CHECK_FOR_UPDATES,
            GHOSTTY_ACTION_SHOW_ON_SCREEN_KEYBOARD,
            GHOSTTY_ACTION_COPY_TITLE_TO_CLIPBOARD,
            GHOSTTY_ACTION_SET_WINDOW_THEME:
            return true
        default:
            return false
        }
    }
}
