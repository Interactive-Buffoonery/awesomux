import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension CommentBadgeOverlay {
    func pillAccessibilityChildren() -> [NSAccessibilityElement] {
        return pills.map { pill in
            let element = PillAccessibilityElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.button)
            element.setAccessibilityEnabled(annotationsInteractive)
            element.setAccessibilityLabel(
                Self.pillAccessibilityLabel(
                    displayNumber: pill.displayNumber,
                    isAddPill: pill.markID == nil
                )
            )
            // Compute the screen frame LIVE from the pill's (scroll-stable) doc-space
            // rect through this overlay — pill rects only recompute on layout, so a
            // snapshot frame would go stale (and mis-announce positions to VoiceOver)
            // the moment the user scrolls. The overlay scrolls with the document, so
            // converting through it always reflects the current scroll offset.
            let pillRect = pill.rect
            element.frameProvider = { [weak self] in
                guard let self, let window = self.window else { return .zero }
                return window.convertToScreen(self.convert(pillRect, to: nil))
            }
            element.onPress = { [weak self] in
                guard let self else { return }
                if let markID = pill.markID {
                    self.onPillClicked?(markID, pill.rect, self)
                } else {
                    self.onAddPillClicked?(pill.rect, self)
                }
            }
            return element
        }
    }

    static func pillAccessibilityLabel(displayNumber: Int?, isAddPill: Bool) -> String {
        if isAddPill { return "Add comment" }
        return displayNumber.map { "Comment \($0)" } ?? "Comment"
    }

    func sectionAccessibilityChildren() -> [NSAccessibilityElement] {
        let elements: [NSAccessibilityElement]
        if let builtSectionElements {
            elements = builtSectionElements
        } else {
            let built = sectionChrome.enumerated().map { position, chrome -> PillAccessibilityElement in
                let element = PillAccessibilityElement()
                element.setAccessibilityParent(self)
                // A fence-less section has nothing to fold, so it is announced as
                // static text rather than a disabled button: "dimmed" would imply a
                // fold that is momentarily unavailable, when there is none at all.
                element.setAccessibilityRole(chrome.foldable ? .button : .staticText)
                // Deliberately not gated on `annotationsInteractive`: folding is not
                // an annotation action and stays operable on a cached remount.
                element.setAccessibilityEnabled(true)
                element.setAccessibilityLabel(
                    Self.sectionAccessibilityLabel(
                        title: chrome.title, added: chrome.added, removed: chrome.removed))
                element.frameProvider = { [weak self] in
                    guard let self, let window = self.window,
                        position < self.sectionChrome.count
                    else { return .zero }
                    let current = self.sectionChrome[position]
                    return window.convertToScreen(self.convert(current.rowRect, to: nil))
                }
                if chrome.foldable {
                    element.valueProvider = { [weak self] in
                        guard let self, position < self.sectionChrome.count else { return nil }
                        return self.sectionChrome[position].collapsed
                            ? String(
                                localized: "collapsed",
                                comment: "VoiceOver value for a collapsed branch-changes file section")
                            : String(
                                localized: "expanded",
                                comment: "VoiceOver value for an expanded branch-changes file section")
                    }
                    let key = chrome.key
                    element.onPress = { [weak self] in self?.onSectionToggled?(key) }
                }
                return element
            }
            builtSectionElements = built
            elements = built
        }
        guard let pinnedSectionKey else { return elements }
        return zip(sectionChrome, elements).compactMap { chrome, element in
            chrome.key == pinnedSectionKey ? nil : element
        }
    }

    /// `title` is the section's DISPLAY title, never its opaque key. "added" and
    /// "removed" trail a number as labels, not as pluralized nouns, so this
    /// needs no stringsdict entry.
    static func sectionAccessibilityLabel(title: String, added: Int, removed: Int) -> String {
        String(
            localized: "\(title), \(added) added, \(removed) removed",
            comment: "VoiceOver label for a branch-changes file section: path, added lines, removed lines")
    }

}

// MARK: - PillAccessibilityElement

/// Accessibility proxy for a single drawn pill. VoiceOver lands on it as a button;
/// pressing it runs the same handler a mouse click would (open/compose/edit popover).
final class PillAccessibilityElement: NSAccessibilityElement {
    /// Computes the pill's current screen frame on demand (converts the pill's
    /// scroll-stable doc-space rect through the live overlay, so the frame tracks
    /// scrolling — a snapshot would mis-announce button positions after a scroll).
    /// `frameProvider`/`onPress` are typed `@MainActor` so the nonisolated overrides
    /// can only invoke them inside an `assumeIsolated` block — AppKit delivers both
    /// accessibility queries and presses on the main thread. Storing closures (not the
    /// NSView) keeps a non-Sendable view from crossing the isolation boundary.
    var frameProvider: (@MainActor () -> NSRect)?
    var onPress: (@MainActor () -> Void)?
    /// Resolved at query time for the same reason the frame is: a section
    /// button's expanded/collapsed value changes under a held element, and a
    /// snapshot taken at build time announces the state before the fold. Nil
    /// falls back to whatever `setAccessibilityValue` stored (the pills, which
    /// have no value).
    var valueProvider: (@MainActor () -> String?)?

    override func accessibilityFrame() -> NSRect {
        guard let frameProvider else { return .zero }
        return MainActor.assumeIsolated { frameProvider() }
    }

    override func accessibilityValue() -> Any? {
        guard let valueProvider else { return super.accessibilityValue() }
        return MainActor.assumeIsolated { valueProvider() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isAccessibilityEnabled(), let onPress else { return false }
        MainActor.assumeIsolated { onPress() }
        return true
    }
}

// MARK: - TableCellAccessibilityElement

/// Accessibility proxy for one node of a table's AXTable tree — the table
/// itself, a row, a column, or a cell (role set by the overlay). Read-only —
/// none are pressable. Frame is computed live (a `tableAXFrames` lookup through
/// the overlay) so it tracks both scrolling and reflow, mirroring
/// `PillAccessibilityElement`.
final class TableCellAccessibilityElement: NSAccessibilityElement {
    var frameProvider: (@MainActor () -> NSRect)?

    override func accessibilityFrame() -> NSRect {
        guard let frameProvider else { return .zero }
        return MainActor.assumeIsolated { frameProvider() }
    }
}
