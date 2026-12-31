import AppKit
import Carbon.HIToolbox
import DesignSystem
import SwiftUI

struct CommandPaletteResultRow: View {
    let result: PaletteResult
    let isSelected: Bool

    var body: some View {
        // Align the leading icon (and trailing shortcut) to the title's baseline
        // so they sit on the bold line, not floating at the row's vertical center
        // on two-line rows.
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            icon
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(isSelected ? Color.awesoMux.accent : Color.awesoMux.text)
                    .lineLimit(2)

                if let subtitle {
                    Text(subtitle)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.text3)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 10)

            if let shortcut {
                KBD(shortcut.displaySymbol)
                    .accessibilityLabel(shortcut.spokenForm)
            }
        }
        .paletteRowStyle(isSelected: isSelected)
    }

    private var icon: some View {
        Text(iconText)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(isSelected ? Color.awesoMux.accent : Color.awesoMux.text3)
    }

    private var iconText: String {
        switch result {
        case .session:
            "▸"
        case .command:
            "⌘"
        case .quickRun:
            "›"
        }
    }

    private var title: String {
        switch result {
        case .session(let session):
            session.title
        case .command(let command):
            command.title
        case .quickRun(let quickRun):
            quickRun.title
        }
    }

    private var subtitle: String? {
        switch result {
        case .session(let session):
            if let subtitle = session.subtitle {
                "\(session.groupName) · \(subtitle)"
            } else {
                session.groupName
            }
        case .command(let command):
            command.subtitle
        case .quickRun(let quickRun):
            quickRun.subtitle
        }
    }

    private var shortcut: KeyBinding? {
        switch result {
        case .session:
            nil
        case .command(let command):
            command.shortcut
        case .quickRun:
            nil
        }
    }
}

struct IndexedPaletteResultGroup: Identifiable {
    let group: PaletteResultGroup
    let results: [IndexedPaletteResult]

    var id: String { group.id }
}

struct IndexedPaletteResult: Identifiable {
    let index: Int
    let result: PaletteResult

    var id: String { result.id }
}

struct CommandPaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMoveSelection: (Int) -> Void
    let onSubmit: (PaletteQuickRunCommitSurface) -> Void
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> PaletteSearchField {
        let field = PaletteSearchField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        // Plain text input, not a system search field: NSSearchField always
        // renders its magnifier + cancel button cells (independent of bezel),
        // and the palette already shows its own `›` mode badge. Kill the system
        // focus ring too — the panel chrome draws its own focus treatment, and
        // macOS otherwise stacks a second blue ring (see the two-focus-rings
        // gotcha).
        field.focusRingType = .none
        field.font = NSFont.preferredFont(forTextStyle: .body)
        field.textColor = NSColor.labelColor
        field.placeholderString = "Search workspaces and actions..."
        field.delegate = context.coordinator
        field.onMoveSelection = onMoveSelection
        field.onSubmit = onSubmit
        field.onDismiss = onDismiss
        // First-responder is claimed in updateNSView (which SwiftUI calls
        // immediately after makeNSView, once the field is in a window). Doing it
        // here too races: at make time `field.window` is usually still nil.
        return field
    }

    func updateNSView(_ nsView: PaletteSearchField, context: Context) {
        context.coordinator.update(text: $text)

        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.onMoveSelection = onMoveSelection
        nsView.onSubmit = onSubmit
        nsView.onDismiss = onDismiss
        guard nsView.currentEditor() == nil else {
            return
        }
        DispatchQueue.main.async { [weak nsView] in
            guard let nsView, nsView.currentEditor() == nil else {
                return
            }
            nsView.window?.makeFirstResponder(nsView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        private var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func update(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else {
                return
            }
            text.wrappedValue = field.stringValue
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            guard let field = control as? PaletteSearchField,
                let command = CommandPaletteSearchCommand.command(
                    for: commandSelector,
                    modifiers: field.currentModifierFlags
                )
            else {
                return false
            }

            field.perform(command)
            return true
        }
    }
}

final class PaletteSearchField: NSTextField {
    var onMoveSelection: ((Int) -> Void)?
    var onSubmit: ((PaletteQuickRunCommitSurface) -> Void)?
    var onDismiss: (() -> Void)?

    var currentModifierFlags: NSEvent.ModifierFlags {
        NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
    }

    override func keyDown(with event: NSEvent) {
        guard let command = CommandPaletteSearchCommand.command(for: event) else {
            super.keyDown(with: event)
            return
        }
        perform(command)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let command = CommandPaletteSearchCommand.modifiedReturnCommand(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        perform(command)
        return true
    }

    func perform(_ command: CommandPaletteSearchCommand) {
        switch command {
        case .move(let delta):
            onMoveSelection?(delta)
        case .submit(let surface):
            onSubmit?(surface)
        case .dismiss:
            onDismiss?()
        }
    }
}

enum CommandPaletteSearchCommand: Equatable {
    case move(Int)
    case submit(PaletteQuickRunCommitSurface)
    case dismiss

    static func command(
        for selector: Selector,
        modifiers: NSEvent.ModifierFlags = []
    ) -> CommandPaletteSearchCommand? {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            .move(1)
        case #selector(NSResponder.moveUp(_:)):
            .move(-1)
        case #selector(NSResponder.insertNewline(_:)),
            #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            .submit(CommandPaletteFocusState.quickRunCommitSurface(for: modifiers))
        case #selector(NSResponder.cancelOperation(_:)):
            .dismiss
        default:
            nil
        }
    }

    static func command(for event: NSEvent) -> CommandPaletteSearchCommand? {
        command(forKeyCode: event.keyCode, modifiers: event.modifierFlags)
    }

    static func modifiedReturnCommand(for event: NSEvent) -> CommandPaletteSearchCommand? {
        let normalized = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .function])
        guard normalized.contains(.command) else {
            return nil
        }
        return command(forKeyCode: event.keyCode, modifiers: event.modifierFlags)
    }

    static func command(
        forKeyCode keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = []
    ) -> CommandPaletteSearchCommand? {
        switch Int(keyCode) {
        case kVK_DownArrow:
            .move(1)
        case kVK_UpArrow:
            .move(-1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            .submit(CommandPaletteFocusState.quickRunCommitSurface(for: modifiers))
        case kVK_Escape:
            .dismiss
        default:
            nil
        }
    }
}
