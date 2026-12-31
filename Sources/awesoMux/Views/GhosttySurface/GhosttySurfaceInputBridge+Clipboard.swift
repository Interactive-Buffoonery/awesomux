import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    @IBAction func copy(_ sender: Any?) {
        performBindingAction("copy_to_clipboard")
    }

    @IBAction func paste(_ sender: Any?) {
        performBindingAction("paste_from_clipboard")
    }

    // Ghostty (`SurfaceView_AppKit.swift:1627-1633`) triggers the same
    // `paste_from_clipboard` binding action as `paste(_:)` — libghostty's
    // clipboard-paste handling already strips formatting, so there's no
    // separate "plain text" binding action to call.
    @IBAction func pasteAsPlainText(_ sender: Any?) {
        performBindingAction("paste_from_clipboard")
    }

    // Ghostty: `SurfaceView_AppKit.swift:1635-1641`.
    @IBAction func pasteSelection(_ sender: Any?) {
        performBindingAction("paste_from_selection")
    }

    @IBAction override func selectAll(_ sender: Any?) {
        performBindingAction("select_all")
    }

    // Ghostty: `SurfaceView_AppKit.swift:1659-1665`.
    @IBAction func selectionForFind(_ sender: Any?) {
        performBindingAction("search_selection")
    }

    /// The Edit menu's Copy/Paste/Select All items (nil-target,
    /// Cmd-C/V/A) validate against this view when it's the menu's resolved
    /// target. Enabling them here — instead of the old `performKeyEquivalent`
    /// keyCode dispatch — lets AppKit route the shortcuts through the menu
    /// item, which restores VoiceOver's "Copy, Edit menu" announcement and
    /// delegates keyboard-layout translation to the menu's own key-equivalent
    /// matching. When another responder (sidebar field, findbar) is first
    /// responder, the menu resolves to *that* responder, so this view yields
    /// structurally. And if resolution walks the responder chain up to this
    /// view while the surface itself is not first responder (e.g. an internal
    /// child is focused), the `isFirstResponder` gate disables the terminal
    /// edit actions — that fallthrough is intentional, not a gap.
    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(openTerminalBrowserBeside(_:)) {
            return runtime.terminalBrowserSettings?.canOpen(from: sessionStore) == true
        }
        // Both trailing arguments are `@autoclosure`: AppKit revalidates every
        // Edit-menu item on every Cmd-modified keystroke, and neither the
        // render-mutex lock behind `ghostty_surface_has_selection` nor the
        // pasteboard IPC behind `declaresSupportedContent` may run for an
        // action that does not consult it.
        //
        // The pasteboard check reads metadata only — see
        // `declaresSupportedContent`. Reading its contents here would trip
        // macOS 15's paste-permission alert every time a menu opens.
        return Self.terminalEditActionValidation(
            action: item.action,
            hasSurface: surface != nil,
            isFirstResponder: window?.firstResponder === self,
            hasSelection: surface.map { ghostty_surface_has_selection($0) } ?? false,
            pasteboardHasSupportedContent:
                TerminalPasteboardString
                .declaresSupportedContent(NSPasteboard.general)
        ) ?? true
    }

    /// Pure decision for `validateUserInterfaceItem`. `nil` means "not one of
    /// the gated terminal edit actions" — the caller falls back to AppKit's
    /// default of auto-enabling any action the target responds to, so a dead
    /// surface only disables the gated actions, not everything else routed at
    /// this view. Every gated action funnels into `performBindingAction`,
    /// which silently no-ops on a dead surface, and a menu item that can't do
    /// anything should say so.
    ///
    /// `hasSelection` and `pasteboardHasSupportedContent` have no defaults on
    /// purpose. There is exactly one production call site, and a default that
    /// preserved the old answer would leave the added gates dead there while
    /// tests still passed. They are `@autoclosure` so each `case` forces only
    /// the one it needs — both are expensive at the call site, and this runs
    /// per Edit-menu item on every Cmd-modified keystroke. `&&` already
    /// short-circuits, so the cheap gates still come first.
    static func terminalEditActionValidation(
        action: Selector?,
        hasSurface: Bool,
        isFirstResponder: Bool,
        hasSelection: @autoclosure () -> Bool,
        pasteboardHasSupportedContent: @autoclosure () -> Bool
    ) -> Bool? {
        switch action {
        case #selector(GhosttySurfaceNSView.copy(_:)),
            #selector(GhosttySurfaceNSView.selectionForFind(_:)):
            return hasSurface && isFirstResponder && hasSelection()
        case #selector(GhosttySurfaceNSView.paste(_:)),
            #selector(GhosttySurfaceNSView.pasteAsPlainText(_:)):
            return hasSurface && isFirstResponder && pasteboardHasSupportedContent()
        // `pasteSelection` reads the terminal's own selection clipboard, not
        // the general pasteboard, and `selectAll` needs neither input.
        case #selector(GhosttySurfaceNSView.selectAll(_:)),
            #selector(GhosttySurfaceNSView.pasteSelection(_:)):
            return hasSurface && isFirstResponder
        default:
            return nil
        }
    }

    /// Returns whether the completion actually reached libghostty. `false`
    /// means the surface was torn down (process exited, view disposed)
    /// while its confirm dialog was still up — callers must not treat that
    /// as a real outcome (e.g. announcing success/cancellation to VoiceOver
    /// for a completion that silently no-opped).
    ///
    /// A `confirmed` completion delivers the data as a single text/plain
    /// representation; an unconfirmed one denies the native request — the
    /// prompt path's cancel/drop shapes both route here, while raw read
    /// completions use `completeReadRequest` (an unconfirmed read delivery
    /// is not a denial).
    @discardableResult
    func completeClipboardRequest(
        data: String,
        state: UnsafeMutableRawPointer?,
        confirmed: Bool
    ) -> Bool {
        guard let surface, let state else {
            return false
        }
        guard confirmed else {
            ghostty_surface_deny_clipboard_request(surface, state)
            return true
        }

        return data.withCString { cData in
            "text/plain".withCString { mime in
                var content = ghostty_clipboard_content_s(
                    mime: mime,
                    data: cData,
                    len: data.utf8.count
                )
                // The completion struct borrows `content` for the duration of
                // the completion call below; take the pointer explicitly so
                // the borrow outlives both statements.
                withUnsafeMutablePointer(to: &content) { contentPointer in
                    var complete = ghostty_clipboard_complete_s(
                        contents: contentPointer,
                        contents_len: 1,
                        available: nil,
                        available_len: 0,
                        confirmed: true,
                        remember: false
                    )
                    ghostty_surface_complete_clipboard_request(surface, &complete, state)
                }
                return true
            }
        }
    }

    /// Completes a clipboard READ started by the runtime callback: the served
    /// representations plus, for listing requests, the available-type listing.
    /// Returns whether the completion actually reached libghostty (see
    /// `completeClipboardRequest` above).
    @discardableResult
    func completeReadRequest(
        contents: [(mime: String, data: Data)],
        available: [String],
        state: UnsafeMutableRawPointer?
    ) -> Bool {
        guard let surface, let state else {
            return false
        }

        // Copy everything into C memory for the duration of the call.
        var cStrings: [UnsafeMutablePointer<CChar>] = []
        var cDatas: [UnsafeMutableRawPointer] = []
        defer {
            cStrings.forEach { free($0) }
            cDatas.forEach { $0.deallocate() }
        }

        var cContents: [ghostty_clipboard_content_s] = []
        for entry in contents {
            guard let mime = strdup(entry.mime) else { continue }
            cStrings.append(mime)
            let buffer = UnsafeMutableRawPointer.allocate(
                byteCount: max(entry.data.count, 1),
                alignment: 1
            )
            cDatas.append(buffer)
            entry.data.withUnsafeBytes { source in
                if let base = source.baseAddress {
                    buffer.copyMemory(from: base, byteCount: source.count)
                }
            }
            cContents.append(
                ghostty_clipboard_content_s(
                    mime: mime,
                    data: buffer.assumingMemoryBound(to: CChar.self),
                    len: entry.data.count
                )
            )
        }

        let cAvailable: [UnsafePointer<CChar>] = available.compactMap { mime in
            guard let copied = strdup(mime) else { return nil }
            cStrings.append(copied)
            return UnsafePointer(copied)
        }

        cContents.withUnsafeBufferPointer { contentsBuffer in
            cAvailable.withUnsafeBufferPointer { availableBuffer in
                var complete = ghostty_clipboard_complete_s(
                    contents: contentsBuffer.baseAddress,
                    contents_len: contentsBuffer.count,
                    available: availableBuffer.baseAddress,
                    available_len: availableBuffer.count,
                    confirmed: false,
                    remember: false
                )
                ghostty_surface_complete_clipboard_request(surface, &complete, state)
            }
        }
        return true
    }

    /// Denies a pending clipboard request outright. Returns whether the
    /// request actually reached libghostty (surface still alive).
    @discardableResult
    func denyClipboardRequest(state: UnsafeMutableRawPointer?) -> Bool {
        guard let surface, let state else {
            return false
        }
        ghostty_surface_deny_clipboard_request(surface, state)
        return true
    }
}
