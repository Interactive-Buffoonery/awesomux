import AppKit
import CoreText
import GhosttyKit

extension GhosttySurfaceNSView {
    override func accessibilityRole() -> NSAccessibility.Role? {
        // The terminal surface is an editable-looking text area: the user
        // reads output and types commands into the same view.
        .textArea
    }

    override func accessibilityHelp() -> String? {
        String(localized: "Terminal content area", comment: "VoiceOver help for the terminal content area.")
    }

    private var accessibilitySnapshot: TerminalAccessibilitySnapshot {
        guard let surface else { return .empty }
        return terminalAccessibilityScreenContentsCache.get(surface: surface)
    }

    override func accessibilityValue() -> Any? {
        accessibilitySnapshot.text
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        accessibilitySnapshot.selection
    }

    override func accessibilitySelectedTextRanges() -> [NSValue]? {
        let range = accessibilitySnapshot.selection
        return range.length == 0 ? [] : [NSValue(range: range)]
    }

    override func accessibilitySelectedText() -> String? {
        let snapshot = accessibilitySnapshot
        guard snapshot.selection.length > 0 else { return nil }
        return GhosttySurfaceAccessibilityPolicy.substring(for: snapshot.selection, in: snapshot.text)
    }

    override func accessibilityNumberOfCharacters() -> Int {
        accessibilitySnapshot.text.utf16.count
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: accessibilityNumberOfCharacters())
    }

    override func accessibilityLine(for index: Int) -> Int {
        GhosttySurfaceAccessibilityPolicy.lineIndex(forCharacterIndex: index, in: accessibilitySnapshot.text)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        GhosttySurfaceAccessibilityPolicy.range(forLine: line, in: accessibilitySnapshot.text)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        GhosttySurfaceAccessibilityPolicy.substring(for: range, in: accessibilitySnapshot.text)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(
                name: String(localized: "Read previous page", comment: "VoiceOver action to scroll one terminal page into history.")
            ) { [weak self] in self?.scrollAccessibilityViewport("scroll_page_up") ?? false },
            NSAccessibilityCustomAction(
                name: String(localized: "Read next page", comment: "VoiceOver action to scroll one terminal page toward live output.")
            ) { [weak self] in self?.scrollAccessibilityViewport("scroll_page_down") ?? false },
            NSAccessibilityCustomAction(
                name: String(localized: "Follow terminal output", comment: "VoiceOver action to return to the bottom of the terminal.")
            ) { [weak self] in self?.scrollAccessibilityViewport("scroll_to_bottom") ?? false },
        ]
    }

    private func scrollAccessibilityViewport(_ action: String) -> Bool {
        guard performBindingAction(action) else { return false }
        terminalAccessibilityScreenContentsCache.invalidate()
        return true
    }

    /// Styling here is font-only, matching Ghostty's own note at
    /// `SurfaceView_AppKit.swift:2349-2351`: libghostty doesn't expose
    /// per-cell style (bold/color/etc.) to the embedder yet, so that's the
    /// ceiling until core grows that API.
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let surface,
              let plainString = accessibilityString(for: range) else {
            return nil
        }

        var attributes: [NSAttributedString.Key: Any] = [:]

        // ghostty_surface_quicklook_font hands back a retained CTFont copy;
        // Swift auto-retains the unretained value stashed in the attributes
        // dict, so release the original here rather than leaking it. Mirrors
        // Ghostty's identical comment/pattern at `SurfaceView_AppKit.swift:2361-2365`.
        if let fontRaw = ghostty_surface_quicklook_font(surface) {
            let font = Unmanaged<CTFont>.fromOpaque(fontRaw)
            attributes[.font] = font.takeUnretainedValue()
            // Balances the +1 the C call above handed back — not redundant,
            // don't delete: `takeUnretainedValue()` didn't consume that
            // reference, it only added Swift's own ARC retain on top of it.
            font.release()
        }

        return NSAttributedString(string: plainString, attributes: attributes)
    }

    /// Debounced VoiceOver `.selectedTextChanged` announcement, driven by
    /// libghostty's `GHOSTTY_ACTION_SELECTION_CHANGED` (wired in
    /// `GhosttyRuntime.action`). Mirrors Ghostty's own 100ms debounce
    /// (`SurfaceView_AppKit.swift:292-300`) so a drag selection settles
    /// before VoiceOver announces once, instead of once per intermediate
    /// selection tick.
    @MainActor
    func scheduleAccessibilitySelectionChangeAnnouncement() {
        // Matches every other accessor in this file: don't do surface work
        // (or schedule a work item that outlives it) once the surface is
        // gone. The 100ms dispatch below hops through `Task { @MainActor
        // in ... }` at the call site, so real time passes and teardown
        // (`disposeNativeSurface()`) can beat a stray call here.
        guard surface != nil else {
            return
        }

        terminalAccessibilityScreenContentsCache.invalidate()

        accessibilitySelectionChangeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.accessibilitySelectionChangeWorkItem = nil
                NSAccessibility.post(element: self, notification: .selectedTextChanged)
            }
        }
        accessibilitySelectionChangeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: workItem)
    }

    /// Debounced VoiceOver `.valueChanged` announcement, driven by the
    /// passive visible-state sampler (`sampleAgentStateFromVisibleText()`,
    /// `GhosttySurfaceTerminalEvents.swift`) noticing that the visible
    /// terminal content changed since the last sample. This is the only
    /// signal awesoMux has for "new PTY output arrived" — a command
    /// finishing, an agent streaming a response — without it a VoiceOver
    /// user has no proactive cue to re-navigate to the terminal.
    ///
    /// Caller-side scoping: `sampleAgentStateFromVisibleText()` only calls
    /// this for the FOCUSED pane (see its `terminalIsFocused` guard) — a
    /// background pane streaming output must not interrupt VoiceOver
    /// reading a different, focused pane.
    ///
    /// Uses the cancel-then-reschedule `DispatchWorkItem` pattern from
    /// `scheduleAccessibilitySelectionChangeAnnouncement()` above, but with
    /// `accessibilityValueChangeDebounceWindow` (900ms) instead of that
    /// method's 100ms: PTY output can stream continuously for as long as a
    /// command runs, and 100ms is shorter than the gap between sampler
    /// ticks, so it wouldn't debounce a sustained stream at all — every
    /// tick would fire its own notification instead of collapsing into one.
    /// See `accessibilityValueChangeDebounceWindow`'s doc comment for the
    /// derivation.
    @MainActor
    func scheduleAccessibilityValueChangeAnnouncement() {
        // Matches scheduleAccessibilitySelectionChangeAnnouncement(): don't
        // do surface work, or schedule a work item that outlives it, once
        // the surface is gone.
        guard surface != nil else {
            return
        }

        // Invalidate immediately so any accessor calls that land before the
        // debounced post still see fresh content — same reasoning as the
        // selection-change path above.
        terminalAccessibilityScreenContentsCache.invalidate()

        terminalEventState.accessibilityValueChangeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.terminalEventState.accessibilityValueChangeWorkItem = nil
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        }
        terminalEventState.accessibilityValueChangeWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.accessibilityValueChangeDebounceWindow,
            execute: workItem
        )
    }

}
