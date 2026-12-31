import AwesoMuxConfig
import AppKit
import Carbon.HIToolbox
import SwiftUI
import UnicodeHygiene

enum ShortcutKeyResolver {
    struct ResolvedKey {
        let key: KeyEquivalent
        let display: String
        let spokenName: String?
    }

    static func keyEquivalent(for storedKey: String) -> ResolvedKey? {
        switch storedKey {
        case "↑", "up_arrow":
            return ResolvedKey(key: .upArrow, display: "↑", spokenName: "Up Arrow")
        case "↓", "down_arrow":
            return ResolvedKey(key: .downArrow, display: "↓", spokenName: "Down Arrow")
        case "←", "left_arrow":
            return ResolvedKey(key: .leftArrow, display: "←", spokenName: "Left Arrow")
        case "→", "right_arrow":
            return ResolvedKey(key: .rightArrow, display: "→", spokenName: "Right Arrow")
        case " ":
            return ResolvedKey(key: .space, display: "Space", spokenName: "Space")
        case "\u{1b}", "escape":
            return ResolvedKey(key: .escape, display: "Esc", spokenName: "Escape")
        default:
            guard storedKey.unicodeScalars.count == 1,
                let scalar = storedKey.unicodeScalars.first,
                !UnicodeHygiene.isDisallowedScalar(scalar),
                let character = storedKey.first
            else {
                return nil
            }
            let display = String(character).uppercased()
            return ResolvedKey(key: KeyEquivalent(character), display: display, spokenName: spokenName(for: display))
        }
    }

    static func configKey(for event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case kVK_UpArrow:
            return "↑"
        case kVK_DownArrow:
            return "↓"
        case kVK_LeftArrow:
            return "←"
        case kVK_RightArrow:
            return "→"
        case kVK_Space:
            return " "
        case kVK_Escape:
            return "\u{1b}"
        default:
            guard let characters = ShortcutEventMatcher.unmodifiedCharacters(for: event),
                let character = characters.first
            else {
                return nil
            }
            return String(character).lowercased()
        }
    }

    private static func spokenName(for display: String) -> String? {
        let punctuation = [
            "/": "Slash",
            "?": "Question Mark",
            "\\": "Backslash",
            "'": "Apostrophe",
            "[": "Left Bracket",
            "]": "Right Bracket",
            "=": "Equals",
            "-": "Minus",
            ";": "Semicolon",
            ",": "Comma",
            ".": "Period",
            "`": "Grave Accent",
        ]
        if let name = punctuation[display] { return name }
        // Any digit speaks bare — "Command 3", not "Command Key 3". The "Key"
        // disambiguator exists so VoiceOver doesn't read a lone letter as a
        // phoneme; a digit is never ambiguous, so it doesn't need one. Keyed
        // off the character rather than the binding id deliberately: the
        // catalog's own digit bindings and anything a user rebinds onto a
        // digit should announce the same way.
        return display.count == 1 && display.allSatisfy { $0.isASCII && $0.isNumber }
            ? display : nil
    }
}

enum ShortcutEventMatcher {
    static func unmodifiedCharacters(for event: NSEvent) -> String? {
        let suppliedCharacters = event.charactersIgnoringModifiers
        if normalizedModifierFlags(for: event).contains(.shift),
            let characters = event.characters,
            let suppliedCharacters,
            !suppliedCharacters.isEmpty,
            characters.caseInsensitiveCompare(suppliedCharacters) == .orderedSame,
            let shiftedCharacters = event.characters(byApplyingModifiers: [.shift]),
            shiftedCharacters == suppliedCharacters,
            let unshiftedCharacters = event.characters(byApplyingModifiers: []),
            !unshiftedCharacters.isEmpty
        {
            return unshiftedCharacters
        }
        if let characters = event.characters,
            let suppliedCharacters,
            !suppliedCharacters.isEmpty,
            characters.caseInsensitiveCompare(suppliedCharacters) == .orderedSame
        {
            // Synthesized and accessibility-generated events can carry a logical
            // layout character that cannot be reconstructed from their keyCode.
            return suppliedCharacters
        }
        if let characters = event.characters(byApplyingModifiers: []),
            !characters.isEmpty
        {
            return characters
        }
        return suppliedCharacters
    }

    static func normalizedModifierFlags(for event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .function, .numericPad])
    }

    static func matches(key: KeyEquivalent, event: NSEvent) -> Bool {
        switch key {
        case .upArrow:
            return event.keyCode == UInt16(kVK_UpArrow)
        case .downArrow:
            return event.keyCode == UInt16(kVK_DownArrow)
        case .leftArrow:
            return event.keyCode == UInt16(kVK_LeftArrow)
        case .rightArrow:
            return event.keyCode == UInt16(kVK_RightArrow)
        case .space:
            return event.keyCode == UInt16(kVK_Space)
        case .escape:
            return event.keyCode == UInt16(kVK_Escape)
        default:
            if key.character == "?" {
                return event.characters == "?"
                    || event.charactersIgnoringModifiers == "?"
            }
            guard let characters = unmodifiedCharacters(for: event) else {
                return false
            }
            let expected = String(key.character)
            return characters.caseInsensitiveCompare(expected) == .orderedSame
        }
    }

    static func modifiersMatch(
        expected: NSEvent.ModifierFlags,
        event: NSEvent
    ) -> Bool {
        let actual = normalizedModifierFlags(for: event)
        return actual == expected
    }
}

extension ShortcutEventModifiers {
    var eventFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.control) { flags.insert(.control) }
        if contains(.option) { flags.insert(.option) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.command) { flags.insert(.command) }
        return flags
    }

    init(_ modifiers: [ShortcutModifier]) {
        self = []
        for modifier in modifiers {
            switch modifier {
            case .control: insert(.control)
            case .option: insert(.option)
            case .shift: insert(.shift)
            case .command: insert(.command)
            }
        }
    }
}

private enum ModifierDisplay {
    case control
    case option
    case shift
    case command

    var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }

    var spokenName: String {
        switch self {
        case .control: "Control"
        case .option: "Option"
        case .shift: "Shift"
        case .command: "Command"
        }
    }
}
