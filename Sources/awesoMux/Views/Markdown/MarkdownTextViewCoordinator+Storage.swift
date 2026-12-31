import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import SwiftUI

extension MarkdownTextViewCoordinator {
    func replaceTextStorage(
        _ replacement: NSAttributedString,
        in textView: NSTextView,
        preserving selectedRange: NSRange?
    ) {
        isReplacingTextStorage = true
        textView.textStorage?.setAttributedString(replacement)
        textStorageRevision &+= 1
        currentAttr =
            (replacement as? NSMutableAttributedString)
            ?? NSMutableAttributedString(attributedString: replacement)
        adoptedAttributeRevision = textStorageRevision
        if let selectedRange {
            textView.setSelectedRange(selectedRange)
        }
        isReplacingTextStorage = false
    }

    /// Applies one fold as a local TextKit edit. The replacement is still
    /// built in full because it is the coordinator's authoritative attributes,
    /// but the live storage only invalidates the section whose visibility
    /// changed. Returns false without mutating when the edit plan cannot describe
    /// the current and replacement strings, so the caller can use the ordinary
    /// whole-document replacement path.
    func replaceTextStorageForFold(
        _ replacement: NSMutableAttributedString,
        edit: MarkdownTextView.FoldTextEdit,
        in textView: NSTextView,
        preserving selectedRange: NSRange?
    ) -> Bool {
        guard let storage = textView.textStorage,
            edit.currentRange.location >= 0,
            edit.currentRange.length >= 0,
            NSMaxRange(edit.currentRange) <= storage.length,
            edit.replacementRange.location >= 0,
            edit.replacementRange.length >= 0,
            NSMaxRange(edit.replacementRange) <= replacement.length
        else { return false }
        let expectedLength =
            storage.length + edit.replacementRange.length - edit.currentRange.length
        guard expectedLength == replacement.length else { return false }
        if edit.replacementRange.length > 0, lastProseWrapWidth == nil {
            return false
        }

        isReplacingTextStorage = true
        let inserted = NSMutableAttributedString(
            attributedString: replacement.attributedSubstring(from: edit.replacementRange))
        storage.beginEditing()
        storage.replaceCharacters(in: edit.currentRange, with: inserted)
        if let width = lastProseWrapWidth {
            applyProseWrapWidth(
                to: storage, in: textView, width: width,
                editedRange: edit.replacementRange)
        }
        storage.endEditing()
        textStorageRevision &+= 1
        currentAttr = replacement
        adoptedAttributeRevision = textStorageRevision
        if let selectedRange {
            textView.setSelectedRange(selectedRange)
        }
        isReplacingTextStorage = false

        updateDocumentGeometryAfterFold(in: textView)
        return true
    }

    private func hasAdoptedCurrentAttributes(in textView: NSTextView) -> Bool {
        guard let currentAttr else { return false }
        return adoptedAttributeRevision == textStorageRevision
            && currentAttr.length == textView.textStorage?.length
    }

    /// Updates stored highlight colors without replacing the live text storage.
    /// Paragraph wrapping and selection therefore remain intact on theme changes.
    func updateBaseAnnotationHighlights(
        in textView: NSTextView,
        highlightColor: NSColor,
        resolvedIDs: Set<String>
    ) -> Bool {
        guard let currentAttr,
            let storage = textView.textStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return false }

        MarkdownAttributedStringBuilder.applyHighlights(
            currentAttr,
            highlightColor: highlightColor,
            resolvedIDs: resolvedIDs
        )
        MarkdownAttributedStringBuilder.applyHighlights(
            storage,
            highlightColor: highlightColor,
            resolvedIDs: resolvedIDs
        )
        return true
    }

    /// Hides highlights through TextKit 2 rendering overrides. These attributes
    /// sit above the backing store and do not invalidate paragraph layout.
    func installAnnotationVisibilityValidator(in textView: NSTextView) {
        guard let layoutManager = textView.textLayoutManager else { return }
        layoutManager.renderingAttributesValidator = { [weak self, weak textView] layoutManager, fragment in
            guard let self, let textView else { return }
            self.validateAnnotationVisibility(
                in: textView,
                layoutManager: layoutManager,
                fragment: fragment
            )
        }
    }

    func updateAnnotationVisibility(
        in textView: NSTextView,
        hiddenIDs: Set<String>,
        resettingExistingOverrides: Bool = false
    ) -> Bool {
        guard let currentAttr,
            let layoutManager = textView.textLayoutManager,
            let contentStorage = textView.textContentStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return false }

        let changedIDs: Set<String>
        if resettingExistingOverrides {
            layoutManager.removeRenderingAttribute(
                .backgroundColor,
                for: layoutManager.documentRange
            )
            changedIDs = hiddenIDs
        } else {
            changedIDs = lastHiddenAnnotationIDs.symmetricDifference(hiddenIDs)
        }
        lastHiddenAnnotationIDs = hiddenIDs
        guard !changedIDs.isEmpty else { return true }

        currentAttr.enumerateAttribute(
            .markID,
            in: NSRange(location: 0, length: currentAttr.length),
            options: []
        ) { value, range, _ in
            guard let markID = value as? String,
                changedIDs.contains(markID),
                let start = contentStorage.location(
                    contentStorage.documentRange.location,
                    offsetBy: range.location
                ),
                let end = contentStorage.location(start, offsetBy: range.length),
                let textRange = NSTextRange(location: start, end: end)
            else { return }
            if hiddenIDs.contains(markID) {
                layoutManager.setRenderingAttributes(
                    [.backgroundColor: NSNull()],
                    for: textRange
                )
            } else {
                layoutManager.removeRenderingAttribute(
                    .backgroundColor,
                    for: textRange
                )
            }
        }
        return true
    }

    private func validateAnnotationVisibility(
        in textView: NSTextView,
        layoutManager: NSTextLayoutManager,
        fragment: NSTextLayoutFragment
    ) {
        guard !lastHiddenAnnotationIDs.isEmpty,
            let currentAttr,
            let contentStorage = textView.textContentStorage,
            hasAdoptedCurrentAttributes(in: textView)
        else { return }

        let documentStart = contentStorage.documentRange.location
        let start = contentStorage.offset(
            from: documentStart,
            to: fragment.rangeInElement.location
        )
        let end = contentStorage.offset(
            from: documentStart,
            to: fragment.rangeInElement.endLocation
        )
        guard start >= 0, end > start, start < currentAttr.length else { return }
        let fragmentRange = NSRange(
            location: start,
            length: min(end, currentAttr.length) - start
        )

        currentAttr.enumerateAttribute(.markID, in: fragmentRange, options: []) { value, range, _ in
            guard let markID = value as? String,
                self.lastHiddenAnnotationIDs.contains(markID),
                let rangeStart = contentStorage.location(documentStart, offsetBy: range.location),
                let rangeEnd = contentStorage.location(rangeStart, offsetBy: range.length),
                let textRange = NSTextRange(location: rangeStart, end: rangeEnd)
            else { return }
            layoutManager.setRenderingAttributes(
                [.backgroundColor: NSNull()],
                for: textRange
            )
        }
    }

    func publishSourceUpdateDeferred() {
        guard !hasPublishedDeferredSourceUpdate else { return }
        hasPublishedDeferredSourceUpdate = true
        let callback = onSourceUpdateDeferred
        DispatchQueue.main.async {
            callback?()
        }
    }

    func sourceUpdateDidApply() {
        hasPublishedDeferredSourceUpdate = false
    }

    /// Call after every `textStorage.setAttributedString`: rewraps prose and
    /// resizes the text view for the new content.
    func noteStorageReplaced() {
        lastProseWrapWidth = nil
        updateDocumentGeometry()
    }

}
