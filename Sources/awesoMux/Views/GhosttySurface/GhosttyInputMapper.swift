import AppKit
import GhosttyKit

enum GhosttyInputMapper {
    static func modifiers(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods = GHOSTTY_MODS_NONE.rawValue

        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }

        let rawFlags = flags.rawValue
        if rawFlags & UInt(NX_DEVICERSHIFTKEYMASK) != 0 {
            mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue
        }
        if rawFlags & UInt(NX_DEVICERCTLKEYMASK) != 0 {
            mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue
        }
        if rawFlags & UInt(NX_DEVICERALTKEYMASK) != 0 {
            mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue
        }
        if rawFlags & UInt(NX_DEVICERCMDKEYMASK) != 0 {
            mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue
        }

        return ghostty_input_mods_e(mods)
    }

    /// Shift bypasses a TUI's mouse grab. When Cmd is held on a captured
    /// surface, inject Shift on every motion: libghostty clears `over_link`
    /// in `cursorPosCallback`, so one unmodified motion can disarm a click.
    /// The TUI may see the same modifiers as a physical Cmd-Shift gesture.
    /// Injecting Shift into key events corrupts kitty modifier reports.
    ///
    /// For plain hover, libghostty's `linkAtPos` requires exactly Ctrl or
    /// Super to recognize an OSC 8 link. Callers set `armLinkHover` only for
    /// button-free motion on an uncaptured surface so the synthetic Super
    /// bit can't reach the TUI. `mouseButtonCallback` restores the real
    /// modifiers before checking a click. Captured panes still support
    /// Cmd-hover through the Shift bypass above.
    static func mouseModifiers(
        _ flags: NSEvent.ModifierFlags,
        mouseCaptured: Bool,
        armLinkHover: Bool = false
    ) -> ghostty_input_mods_e {
        let base = modifiers(flags)
        if mouseCaptured, flags.contains(.command) {
            return ghostty_input_mods_e(base.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
        }
        if armLinkHover {
            return ghostty_input_mods_e(base.rawValue | GHOSTTY_MODS_SUPER.rawValue)
        }
        return base
    }

    /// Identifies a `flagsChanged` event as the Cmd (Super) key
    /// specifically, left or right side — matches the keycodes already used
    /// in `flagsChangedAction`'s own switch.
    static func isCommandKeyCode(_ keyCode: UInt16) -> Bool {
        keyCode == 0x37 || keyCode == 0x36
    }

    static func modifierFlags(
        original: NSEvent.ModifierFlags,
        translatedGhosttyMods: ghostty_input_mods_e
    ) -> NSEvent.ModifierFlags {
        var translated = original
        let translatedFlags = eventModifierFlags(mods: translatedGhosttyMods)

        for flag in [
            NSEvent.ModifierFlags.shift,
            .control,
            .option,
            .command,
        ] {
            if translatedFlags.contains(flag) {
                translated.insert(flag)
            } else {
                translated.remove(flag)
            }
        }

        return translated
    }

    private static func eventModifierFlags(
        mods: ghostty_input_mods_e
    ) -> NSEvent.ModifierFlags {
        var flags = NSEvent.ModifierFlags(rawValue: 0)
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
        return flags
    }

    /// Decides the press/release action `flagsChanged` should send for a
    /// modifier-key event, distinguishing left vs. right side via the
    /// `NX_DEVICE*KEYMASK` flags. Returns `nil` when `keyCode` isn't a
    /// modifier key at all (caller should ignore the event).
    ///
    /// Ported from Ghostty's `SurfaceView_AppKit.flagsChanged`
    /// (`SurfaceView_AppKit.swift:1399-1444`). The generic modifier flag
    /// (e.g. `.shift`) stays set in `modifierFlags` as long as EITHER side is
    /// held, so on its own it can't tell a right-shift release (while left
    /// shift is still down) apart from a press. The `NX_DEVICE*KEYMASK` bits
    /// disambiguate for the right-side keycodes; left-side keycodes (and
    /// caps lock, which has no side) fall through to "pressed" whenever the
    /// generic flag is set — this is Ghostty's own behavior, not an awesoMux
    /// addition, so it's ported as-is rather than "fixed."
    static func flagsChangedAction(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> ghostty_input_action_e? {
        guard let changedModifier = modifierMask(for: keyCode) else { return nil }

        let mods = modifiers(modifierFlags)
        guard mods.rawValue & changedModifier != 0 else {
            return GHOSTTY_ACTION_RELEASE
        }

        let rawFlags = modifierFlags.rawValue
        let sidePressed: Bool
        switch keyCode {
        case 0x3C:
            sidePressed = rawFlags & UInt(NX_DEVICERSHIFTKEYMASK) != 0
        case 0x3E:
            sidePressed = rawFlags & UInt(NX_DEVICERCTLKEYMASK) != 0
        case 0x3D:
            sidePressed = rawFlags & UInt(NX_DEVICERALTKEYMASK) != 0
        case 0x36:
            sidePressed = rawFlags & UInt(NX_DEVICERCMDKEYMASK) != 0
        default:
            sidePressed = true
        }

        return sidePressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
    }

    private static func modifierMask(for keyCode: UInt16) -> UInt32? {
        switch keyCode {
        case 0x39:
            return GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C:
            return GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E:
            return GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D:
            return GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36:
            return GHOSTTY_MODS_SUPER.rawValue
        default:
            return nil
        }
    }

    private static let buttons: [ghostty_input_mouse_button_e] = [
        GHOSTTY_MOUSE_LEFT,
        GHOSTTY_MOUSE_RIGHT,
        GHOSTTY_MOUSE_MIDDLE,
        GHOSTTY_MOUSE_EIGHT,
        GHOSTTY_MOUSE_NINE,
        GHOSTTY_MOUSE_SIX,
        GHOSTTY_MOUSE_SEVEN,
        GHOSTTY_MOUSE_FOUR,
        GHOSTTY_MOUSE_FIVE,
        GHOSTTY_MOUSE_TEN,
        GHOSTTY_MOUSE_ELEVEN,
    ]

    static func mouseButton(_ buttonNumber: Int) -> ghostty_input_mouse_button_e {
        guard buttons.indices.contains(buttonNumber) else { return GHOSTTY_MOUSE_UNKNOWN }
        return buttons[buttonNumber]
    }

    static func scrollMods(_ event: NSEvent) -> ghostty_input_scroll_mods_t {
        scrollMods(
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            momentumPhase: event.momentumPhase
        )
    }

    static func scrollMods(
        hasPreciseScrollingDeltas: Bool,
        momentumPhase: NSEvent.Phase
    ) -> ghostty_input_scroll_mods_t {
        var value: Int32 = hasPreciseScrollingDeltas ? 1 : 0
        value |= Int32(momentum(momentumPhase).rawValue) << 1
        return value
    }

    static func momentum(_ phase: NSEvent.Phase) -> ghostty_input_mouse_momentum_e {
        switch phase {
        case .began:
            GHOSTTY_MOUSE_MOMENTUM_BEGAN
        case .stationary:
            GHOSTTY_MOUSE_MOMENTUM_STATIONARY
        case .changed:
            GHOSTTY_MOUSE_MOMENTUM_CHANGED
        case .ended:
            GHOSTTY_MOUSE_MOMENTUM_ENDED
        case .cancelled:
            GHOSTTY_MOUSE_MOMENTUM_CANCELLED
        case .mayBegin:
            GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN
        default:
            GHOSTTY_MOUSE_MOMENTUM_NONE
        }
    }
}
