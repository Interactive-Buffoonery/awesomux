import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    /// Whether a libghostty binding action puts USER-authored text into the
    /// pane, which answers a pending prompt exactly as typing does. Paste never
    /// passes through `keyDown` — ⌘V and the Edit menu both route straight to
    /// the `paste*` IBActions — so `performBindingAction` is the one shared
    /// choke point all three paste variants funnel through. Copy, select-all
    /// and search share that funnel and must NOT count: they move nothing into
    /// the terminal.
    static func bindingActionDeliversUserText(_ action: String) -> Bool {
        action.hasPrefix("paste_")
    }

    /// A paste with nothing behind it answers no prompt. `paste_from_clipboard`
    /// reads the general pasteboard; `paste_from_selection` reads Ghostty's own
    /// selection buffer, which has no AppKit seam here, so only the clipboard
    /// variant can be pre-checked.
    private static func pasteActionHasContent(_ action: String) -> Bool {
        guard action == "paste_from_clipboard" else { return true }
        return NSPasteboard.general.string(forType: .string)?.isEmpty == false
    }

    @discardableResult
    func performBindingAction(_ action: String) -> Bool {
        if inputState.surfaceInputDiscarded
            && (Self.bindingActionDeliversUserText(action) || action.hasPrefix("text:"))
        {
            NSSound.beep()
            return false
        }
        guard let surface else {
            return false
        }

        let accepted = action.withCString { cAction in
            ghostty_surface_binding_action(
                surface,
                cAction,
                UInt(action.lengthOfBytes(using: .utf8))
            )
        }

        // Mark the prompt answered only once libghostty has ACCEPTED a paste
        // that had something to deliver — marking on mere action recognition
        // cleared the prompt for an empty clipboard or a rejected binding,
        // dropping the row out of Needs Input with zero bytes sent.
        // Ghostty's unsafe-paste confirmation resolves asynchronously inside
        // libghostty with no callback out to us, so a paste the user cancels at
        // that sheet still marks answered; the next real prompt re-raises it.
        observeBindingAction(action, accepted: accepted, hasContent: Self.pasteActionHasContent(action))

        return accepted
    }

    func observeBindingAction(_ action: String, accepted: Bool, hasContent: Bool) {
        guard accepted, Self.bindingActionDeliversUserText(action) else { return }
        inputState.disableSubmittedSSHCommandCapture()
        if hasContent { markNeedsAttentionPromptAnswered() }
    }

    @discardableResult
    func writeFromChrome(_ text: String) -> Bool {
        guard sendText(text) else { return false }
        window?.makeFirstResponder(self)
        return true
    }

    @discardableResult
    func sendText(_ text: String) -> Bool {
        guard !inputState.surfaceInputDiscarded else {
            NSSound.beep()
            return false
        }
        guard let surface, !text.isEmpty else {
            return false
        }

        inputState.disableSubmittedSSHCommandCapture()

        // The other non-`keyDown` way user text reaches the agent: a text drop
        // (`performDragOperation` → `insertText`), dictation / the character
        // viewer (`insertText` outside any keyDown cycle), and chrome-driven
        // sends (path bar, palette, remote handoff) via `writeFromChrome`. All
        // of them answer a pending prompt just as typing would.
        markNeedsAttentionPromptAnswered()

        let shouldRefreshShellActivity =
            isShellPane
            && text.contains(where: { $0 == "\n" || $0 == "\r" })
        prepareShellActivityCommandSubmit(
            shouldRefreshShellActivity: shouldRefreshShellActivity
        )

        text.withCString { cText in
            ghostty_surface_text(
                surface,
                cText,
                UInt(text.lengthOfBytes(using: .utf8))
            )
        }

        if shouldRefreshShellActivity {
            runtime.scheduleShellActivityRefreshAfterCommandSubmit(for: paneID, in: sessionStore)
        }
        return true
    }

    func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else {
            return
        }

        if inputState.markedText.length > 0 {
            let text = inputState.markedText.string
            text.withCString { cText in
                ghostty_surface_preedit(
                    surface,
                    cText,
                    UInt(text.lengthOfBytes(using: .utf8))
                )
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}
