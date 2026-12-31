import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - AnnotationNoteTextView

/// Multiline AppKit editor shared by the annotation and document-note forms.
struct AnnotationNoteTextView: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    let accessibilityLabel: String
    let onSave: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            AnnotationNoteTextViewRepresentable(
                text: $text,
                isFocused: $isFocused,
                accessibilityLabel: accessibilityLabel,
                accessibilityHint: placeholder,
                onSave: onSave
            )

            if text.isEmpty {
                Text(placeholder)
                    .awFont(AwFont.Interface.body)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// NSTextView that treats the shared keyboard-accept chord (⌘Return /
/// ⌘-keypad-Enter, `AwKeyboardAcceptChord`) as "save". The chord has no entry
/// in the standard key-binding table, so it never reaches the delegate's
/// `doCommandBy insertNewline` path — it must be claimed at the
/// key-equivalent stage instead.
final class AnnotationAcceptChordTextView: NSTextView {
    var onAcceptChord: () -> Void = {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
            !event.isARepeat,
            isEditable,
            !hasMarkedText(),
            AwKeyboardAcceptChord.isKeyboardAcceptKeyDown(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags
            )
        {
            onAcceptChord()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct AnnotationNoteTextViewRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let accessibilityLabel: String
    // The fixed accessibility label ("Annotation note") identifies the field;
    // intent-specific guidance belongs in its hint instead.
    let accessibilityHint: String
    let onSave: () -> Void
    // The ancestor VStack's `.disabled(submission.isInFlight)` does not reach
    // an NSViewRepresentable automatically. Read the environment so the editor
    // stays disabled alongside Cancel, Save, and the intent picker.
    @Environment(\.isEnabled) var isEnabled

    @Environment(\.awTextScale) private var textScale
    @Environment(\.awUIFont) private var uiFont

    private var editorFont: NSFont {
        let size = AwFont.spec(AwFont.Interface.body).baseSize * textScale
        return uiFont.family.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: $isFocused, onSave: onSave)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = AnnotationAcceptChordTextView()
        // Route through the coordinator, whose onSave updateNSView keeps
        // fresh — capturing self.onSave here would freeze the make-time copy.
        textView.onAcceptChord = { [weak coordinator = context.coordinator] in
            coordinator?.onSave()
        }
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.font = editorFont
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 5)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.string = text
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.setAccessibilityHelp(accessibilityHint)

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        context.coordinator.isFocused = $isFocused
        context.coordinator.onSave = onSave
        if textView.font != editorFont { textView.font = editorFont }

        if textView.string != text {
            textView.string = text
        }
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.setAccessibilityHelp(accessibilityHint)
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled

        if isFocused, isEnabled, textView.window?.firstResponder !== textView {
            // Re-check state inside the dispatched closure,
            // not just at schedule time — isFocused can change before the next
            // runloop tick (Binding reads live); isEditable reflects the AppKit
            // side's own current truth, which any intervening updateNSView call
            // already applied, so it's fresher than re-reading the environment
            // value this closure captured by copy.
            DispatchQueue.main.async { [weak textView] in
                guard let textView, self.isFocused, textView.isEditable else { return }
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isFocused: Binding<Bool>
        var onSave: () -> Void

        init(text: Binding<String>, isFocused: Binding<Bool>, onSave: @escaping () -> Void) {
            self.text = text
            self.isFocused = isFocused
            self.onSave = onSave
        }

        func textDidBeginEditing(_ notification: Notification) {
            isFocused.wrappedValue = true
        }

        func textDidEndEditing(_ notification: Notification) {
            isFocused.wrappedValue = false
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}

// MARK: - Single-line reply

private final class AnnotationReplyTextFieldCell: NSTextFieldCell {
    let acceptEditor = AnnotationAcceptChordTextView()

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        acceptEditor.isFieldEditor = true
        return acceptEditor
    }
}

private final class AnnotationReplyControl: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.isARepeat, isEnabled, isEditable,
            AwKeyboardAcceptChord.isKeyboardAcceptKeyDown(keyCode: event.keyCode, modifiers: event.modifierFlags),
            let cell = cell as? AnnotationReplyTextFieldCell, let window
        else { return super.performKeyEquivalent(with: event) }
        let activeEditor = window.firstResponder as? NSTextView
        guard activeEditor?.hasMarkedText() != true else { return false }
        if let activeEditor, activeEditor !== cell.acceptEditor { return false }
        // The field editor leaves the responder tree on blur; keep the form's
        // chord without restoring a composition-blind SwiftUI button shortcut.
        cell.acceptEditor.onAcceptChord()
        return true
    }
}

struct AnnotationReplyTextField: NSViewRepresentable {
    @Binding var text: String
    let onSubmit: () -> Void
    @Environment(\.isEnabled) var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSubmit: onSubmit) }

    func makeNSView(context: Context) -> NSTextField {
        let field = AnnotationReplyControl()
        let cell = AnnotationReplyTextFieldCell(textCell: "")
        cell.usesSingleLineMode = true
        cell.isScrollable = true
        cell.wraps = false
        field.cell = cell
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 12)
        field.placeholderString = String(localized: "Reply…", comment: "Placeholder for the annotation reply field")
        field.setAccessibilityLabel(String(localized: "Reply to annotation", comment: "Accessibility label for the annotation reply field"))
        field.delegate = context.coordinator
        cell.acceptEditor.onAcceptChord = { [weak field, weak coordinator = context.coordinator] in
            guard field?.isEnabled == true else { return }
            coordinator?.onSubmit()
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        field.isEnabled = isEnabled
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void

        init(text: Binding<String>, onSubmit: @escaping () -> Void) {
            self.text = text
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
            guard control.isEnabled, !textView.hasMarkedText() else { return false }
            if let event = NSApp.currentEvent, event.type == .keyDown {
                let held = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function, .numericPad])
                guard !event.isARepeat, held.isEmpty else { return true }
            }
            onSubmit()
            return true
        }
    }
}
