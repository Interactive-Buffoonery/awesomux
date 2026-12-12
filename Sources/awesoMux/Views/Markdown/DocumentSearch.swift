import AppKit
import SwiftUI

/// Search the mounted TextKit storage, including any folds, rather than
/// Markdown source or an agent's on-disk history.
@MainActor
final class DocumentSearch {
    let state = SurfaceSearchState()
    private(set) weak var textView: SelectionAwareTextView?
    private weak var overlay: CommentBadgeOverlay?
    private static weak var focusedFieldOwner: DocumentSearch?
    private var searchTask: Task<Void, Never>?
    private var anchor: (snapshot: String, range: NSRange)?
    private var matches: [NSRange] = []

    deinit { searchTask?.cancel() }

    func attach(to textView: SelectionAwareTextView, overlay: CommentBadgeOverlay) {
        self.textView = textView
        self.overlay = overlay
        textView.documentSearch = self
    }

    func fieldFocusChanged(_ focused: Bool) {
        if focused {
            Self.focusedFieldOwner = self
        } else if Self.focusedFieldOwner === self {
            Self.focusedFieldOwner = nil
        }
    }

    static func focused(in window: NSWindow?) -> DocumentSearch? {
        guard let window, let responder = window.firstResponder else { return nil }
        if let editor = responder as? NSTextView, editor.isFieldEditor,
            let owner = focusedFieldOwner, owner.textView?.window === window
        {
            return owner
        }
        if let text = responder as? SelectionAwareTextView { return text.documentSearch }
        let scroll =
            responder as? DocumentTextScrollView
            ?? (responder as? BranchDiffStickyHeaderView)?.superview as? DocumentTextScrollView
        return (scroll?.documentView as? SelectionAwareTextView)?.documentSearch
    }

    func close() {
        searchTask?.cancel()
        fieldFocusChanged(false)
        anchor = nil
        matches = []
        overlay?.findMatch = nil
        state.hide()
        textView?.window?.makeFirstResponder(textView)
    }

    func updateNeedle(_ needle: String) {
        state.clearMatches()
        search(needle, revealingFirst: true)
    }

    func documentChanged() {
        guard state.isPresented, !state.needle.isEmpty else { return }
        // A reload or fold owns the scroll anchor. Recount without yanking
        // the user back to the first occurrence on every transcript append.
        search(state.needle, revealingFirst: false)
    }

    private func search(_ needle: String, revealingFirst: Bool) {
        searchTask?.cancel()
        if revealingFirst { anchor = nil }
        let previous = anchor
        overlay?.findMatch = nil
        matches = []
        guard state.isPresented, !needle.isEmpty, let snapshot = textView?.string else { return }
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            let text = snapshot as NSString
            var ranges: [NSRange] = []
            var start = 0
            while start < text.length {
                guard !Task.isCancelled else { return }
                let range = text.range(
                    of: needle, options: .caseInsensitive,
                    range: NSRange(location: start, length: text.length - start))
                guard range.location != NSNotFound, range.length > 0 else { break }
                ranges.append(range)
                start = NSMaxRange(range)
            }
            let selected: Int?
            if let previous {
                // Reloads and folds can shift every later UTF-16 offset. Keep a
                // match in the unchanged prefix or suffix, even across rapid edits.
                let old = previous.snapshot as NSString
                let range = previous.range
                let shifted = range.location + text.length - old.length
                if NSMaxRange(range) <= text.length,
                    text.substring(to: NSMaxRange(range)).utf16.elementsEqual(old.substring(to: NSMaxRange(range)).utf16)
                {
                    selected = ranges.firstIndex(of: range)
                } else if shifted >= 0,
                    text.substring(from: shifted).utf16.elementsEqual(old.substring(from: range.location).utf16)
                {
                    selected = ranges.firstIndex(of: NSRange(location: shifted, length: range.length))
                } else {
                    selected = ranges.firstIndex(of: range)
                }
            } else {
                selected = revealingFirst ? ranges.indices.first : nil
            }
            await self?.install(ranges, needle: needle, selected: selected, reveal: revealingFirst)
        }
    }

    private func install(_ ranges: [NSRange], needle: String, selected: Int?, reveal: Bool) {
        guard !Task.isCancelled, state.isPresented, state.needle == needle else { return }
        matches = ranges
        state.updateTotal(ranges.count)
        anchor = nil
        state.selected = selected
        if let selected { highlight(selected, reveal: reveal) }
    }

    func navigate(_ direction: SurfaceSearchNavigationDirection) {
        guard !matches.isEmpty else { return }
        let index: Int
        switch direction {
        case .next: index = ((state.selected ?? -1) + 1) % matches.count
        case .previous: index = ((state.selected ?? 0) + matches.count - 1) % matches.count
        }
        state.updateSelected(index)
        highlight(index, reveal: true)
    }

    private func highlight(_ index: Int, reveal: Bool) {
        let match = matches[index]
        if let snapshot = textView?.string { anchor = (snapshot, match) }
        overlay?.findMatch = match
        guard reveal, let textView else { return }
        textView.scrollRangeToVisible(match)
        if let header = (textView.delegate as? MarkdownTextViewCoordinator)?.stickyHeader,
            let cell = CommentBadgeOverlay.cellRectInTextView(range: match, in: textView)
        {
            _ = textView.scrollToVisible(cell.rect.insetBy(dx: 0, dy: header.frame.height))
        }
    }
}

struct DocumentFindBar: View {
    let search: DocumentSearch
    let isTranscript: Bool

    var body: some View {
        if search.state.isPresented, let textView = search.textView {
            PaneSearchBar(
                contentView: textView, searchState: search.state,
                updateNeedle: search.updateNeedle, navigate: search.navigate, close: search.close,
                scope: isTranscript
                    ? String(localized: "Loaded transcript only", comment: "Find excludes earlier turns omitted from this transcript.")
                    : nil,
                fieldFocusChanged: search.fieldFocusChanged
            )
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
