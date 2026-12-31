import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

// MARK: - SelectionAwareTextView

/// NSTextView subclass that notifies a coordinator when the user finalizes a
/// mouse-based selection. We override `mouseDown(with:)` rather than `mouseUp`:
///
/// NSTextView handles drag-selection entirely inside a mouse-tracking loop that
/// it starts inside `mouseDown`. `super.mouseDown(with:)` BLOCKS — it does not
/// return until the mouse button is released, having consumed the entire drag
/// (and the implicit mouseUp) internally. As a result, our `mouseUp(with:)`
/// override is frequently NEVER called for drag-selections; AppKit's own tracking
/// loop eats the event before it propagates outward.
///
/// By reading `selectedRange()` immediately AFTER `super.mouseDown(with:)` returns
/// we see the fully-committed post-drag selection synchronously — the tracking loop
/// has finished and the range is stable. We compare to the pre-call `before` range
/// so a plain click (no drag, before==after, length==0) is ignored.
@MainActor
final class SelectionAwareTextView: NSTextView {
    /// Called after mouseDown's tracking loop finalizes the selection. Args: the text view.
    var onSelectionFinished: ((NSTextView) -> Void)?
    var onWindowAttachment: (() -> Void)?
    weak var documentSearch: DocumentSearch?
    /// Copy Mode publishes only what is visibly selected, without rich-text
    /// attributes that can carry hidden review markup or local file URLs.
    var copiesPlainTextOnly = false

    override var acceptsFirstResponder: Bool { isSelectable }
    override var canBecomeKeyView: Bool {
        isSelectable && window != nil && !isHiddenOrHasHiddenAncestor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onWindowAttachment?() }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { (enclosingScrollView as? DocumentTextScrollView)?.showsDocumentFocus = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { (enclosingScrollView as? DocumentTextScrollView)?.showsDocumentFocus = false }
        return accepted
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 0x35, let documentSearch, documentSearch.state.isPresented {
            documentSearch.close()
            return
        }
        if DocumentKeyViewTraversal.handle(event, in: window) { return }
        super.keyDown(with: event)
    }

    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        copiesPlainTextOnly ? [.string] : super.writablePasteboardTypes
    }

    override func writeSelection(
        to pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType
    ) -> Bool {
        guard copiesPlainTextOnly else {
            return super.writeSelection(to: pasteboard, type: type)
        }
        guard type == .string, let selectedPlainText else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(selectedPlainText, forType: .string)
    }

    override func writeSelection(
        to pasteboard: NSPasteboard,
        types: [NSPasteboard.PasteboardType]
    ) -> Bool {
        guard copiesPlainTextOnly else {
            return super.writeSelection(to: pasteboard, types: types)
        }
        return writeSelection(to: pasteboard, type: .string)
    }

    override func mouseDown(with event: NSEvent) {
        let before = selectedRange()
        super.mouseDown(with: event)  // blocks through NSTextView's drag-tracking loop until mouse-up
        let after = selectedRange()
        guard after.length > 0, after != before else { return }
        onSelectionFinished?(self)
    }

    private var selectedPlainText: String? {
        let source = string as NSString
        let ranges = selectedRanges.compactMap { value -> NSRange? in
            let range = value.rangeValue
            guard range.location != NSNotFound,
                range.length > 0,
                NSMaxRange(range) <= source.length
            else { return nil }
            return range
        }
        guard !ranges.isEmpty else { return nil }
        return ranges.map { source.substring(with: $0) }.joined(separator: "\n")
    }
}

enum TextStorageSelectionPreservation {
    static func canPreserve(
        selection: NSRange,
        current: NSAttributedString,
        replacement: NSAttributedString
    ) -> Bool {
        guard selection.location != NSNotFound,
            selection.length > 0,
            NSMaxRange(selection) <= current.length,
            NSMaxRange(selection) <= replacement.length
        else { return false }

        let currentString = current.string as NSString
        let replacementString = replacement.string as NSString
        let chunkCapacity = min(selection.length, 4_096)
        var currentBuffer = [unichar](repeating: 0, count: chunkCapacity)
        var replacementBuffer = [unichar](repeating: 0, count: chunkCapacity)
        var comparedLength = 0

        while comparedLength < selection.length {
            let chunkLength = min(chunkCapacity, selection.length - comparedLength)
            let range = NSRange(
                location: selection.location + comparedLength,
                length: chunkLength
            )
            currentBuffer.withUnsafeMutableBufferPointer {
                currentString.getCharacters($0.baseAddress!, range: range)
            }
            replacementBuffer.withUnsafeMutableBufferPointer {
                replacementString.getCharacters($0.baseAddress!, range: range)
            }
            guard
                currentBuffer.prefix(chunkLength)
                    .elementsEqual(replacementBuffer.prefix(chunkLength))
            else { return false }
            comparedLength += chunkLength
        }

        return true
    }
}

@MainActor
final class DocumentTextScrollView: NSScrollView {
    var showsDocumentFocus = false {
        didSet {
            wantsLayer = true
            layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
            layer?.borderWidth = showsDocumentFocus ? 2 : 0
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
    }
}
