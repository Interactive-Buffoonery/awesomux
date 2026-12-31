import AppKit
import AwesoMuxConfig
import Darwin
import DesignSystem
import GhosttyKit
import UnicodeHygiene
import os

extension GhosttyRuntime {
    /// Decoded view of a borrowed confirmation payload.
    struct ClipboardConfirmPayload {
        /// Text shown in the permission dialog: the decodable text/plain
        /// representation when there is one, otherwise a per-representation
        /// byte summary.
        let preview: String
        /// The text to deliver when the user confirms, or nil when the payload
        /// carries no decodable text/plain representation — such requests must
        /// be denied rather than completing with the preview summary itself.
        let deliverableText: String?
    }

    /// Decodes a borrowed confirmation payload. Mirrors upstream's
    /// Ghostty.App.confirmReadClipboard decoding for the preview, and keeps
    /// the summary strictly preview-only so confirming can never paste the
    /// byte summary into the terminal as clipboard content.
    nonisolated static func decodeClipboardConfirmPayload(
        from confirm: ghostty_clipboard_confirm_s
    ) -> ClipboardConfirmPayload {
        var representations: [(mime: String, data: Data)] = []
        if let contents = confirm.contents {
            for index in 0..<confirm.contents_len {
                let content = contents[index]
                let mimePtr = content.mime
                let mime = String(cString: mimePtr)
                let data = Data(bytes: content.data, count: content.len)
                representations.append((mime, data))
            }
        }

        if let textRepresentation = representations.first(where: { $0.mime == "text/plain" }),
            let text = String(data: textRepresentation.data, encoding: .utf8)
        {
            return ClipboardConfirmPayload(preview: text, deliverableText: text)
        }
        return ClipboardConfirmPayload(
            preview:
                representations
                .map { "\($0.mime) (\($0.data.count) bytes)" }
                .joined(separator: "\n"),
            deliverableText: nil
        )
    }

    @MainActor
    static var clipboardReadConfirmationProvider:
        @MainActor (
            _ paneTitle: String,
            _ parentWindow: NSWindow?
        ) async -> ClipboardConfirmationDecision = {
            await presentClipboardReadConfirmation(paneTitle: $0, parentWindow: $1)
        }

    @MainActor
    static var unsafePasteConfirmationProvider:
        @MainActor (
            _ data: String,
            _ parentWindow: NSWindow?
        ) async -> ClipboardConfirmationDecision = {
            await presentUnsafePasteConfirmation(data: $0, parentWindow: $1)
        }

    // Both flags below are intentionally global (app-wide), not per-pane:
    // awesoMux allows only one clipboard confirmation dialog on screen at a
    // time across the whole app. A second, unrelated request from a
    // different pane that arrives while one is showing is denied outright
    // rather than queued — existing, tested behavior (see
    // "read confirmation drops nested requests while alert is presented").
    @MainActor
    private(set) static var isClipboardReadAlertPresented = false

    @MainActor
    private(set) static var isUnsafePasteAlertPresented = false

    @MainActor
    static func resolveClipboardConfirmationRequest(
        data: String,
        requestKind: ClipboardRequestKind,
        paneTitle: String,
        parentWindow: NSWindow? = nil,
        confirmClipboardRead: @autoclosure () -> Bool,
        complete: @escaping @MainActor (_ data: String, _ confirmed: Bool) -> Bool
    ) async {
        let completion = ClipboardRequestCompletion(complete)

        switch requestKind {
        case .paste:
            guard !isUnsafePasteAlertPresented else {
                clipboardReadLog.debug("Unsafe paste request dropped: a confirmation dialog is already open")
                completion.finish(data: "", confirmed: false)
                return
            }

            isUnsafePasteAlertPresented = true
            defer { isUnsafePasteAlertPresented = false }

            let decision = await unsafePasteConfirmationProvider(data, parentWindow)
            completeUnsafePasteDecision(decision, data: data, completion: completion)

        case .osc52Read:
            // Deny is also enforced upstream: when the ghostty `clipboard-read`
            // override (set from this same toggle) is `deny`, libghostty drops
            // the OSC 52 read and never invokes this callback (see
            // `writeClipboard`'s matching backstop comment above for the write
            // side). This branch is the app-side backstop for the window where
            // the override and the live provider could disagree (e.g. mid
            // `applyTerminalSettings`) — logged for the same reason the write
            // side logs its policy-deny drop, so a user debugging "my agent's
            // clipboard read does nothing" has the same trail for reads as
            // for writes.
            guard confirmClipboardRead() else {
                clipboardReadLog.debug("OSC 52 clipboard read dropped: confirm-clipboard-read is disabled")
                completion.finish(data: "", confirmed: false)
                return
            }
            guard !isClipboardReadAlertPresented else {
                clipboardReadLog.debug("OSC 52 clipboard read request dropped: a confirmation dialog is already open")
                completion.finish(data: "", confirmed: false)
                return
            }

            isClipboardReadAlertPresented = true
            defer { isClipboardReadAlertPresented = false }

            // Settings can change while another sheet owns the window or while the prompt is open.
            let parent = parentWindow ?? AppDialog.primary
            guard await AppDialog.waitForSheetSlot(on: parent), confirmClipboardRead() else {
                completion.finish(data: "", confirmed: false)
                return
            }
            let decision = await clipboardReadConfirmationProvider(paneTitle, parent)
            completeClipboardReadDecision(
                confirmClipboardRead() ? decision : .dismissed,
                data: data,
                paneTitle: paneTitle,
                completion: completion
            )

        case .osc52Write, .unknown:
            // No debug log here either: these request kinds are never routed
            // to a confirmation dialog in the first place (see `willPresentDialog`
            // in `confirmReadClipboard` above), so reaching this branch is the
            // expected no-op, not a lost request.
            completion.finish(data: "", confirmed: false)
        }
    }

    @MainActor
    static func resetClipboardConfirmationProvidersForTesting() {
        clipboardReadConfirmationProvider = {
            await presentClipboardReadConfirmation(paneTitle: $0, parentWindow: $1)
        }
        unsafePasteConfirmationProvider = {
            await presentUnsafePasteConfirmation(data: $0, parentWindow: $1)
        }
        isClipboardReadAlertPresented = false
        isUnsafePasteAlertPresented = false
    }

    @MainActor
    private static func completeClipboardReadDecision(
        _ decision: ClipboardConfirmationDecision,
        data: String,
        paneTitle: String,
        completion: ClipboardRequestCompletion
    ) {
        // Announce success/cancellation only when `completion` confirms the
        // decision actually reached libghostty (`ghostty_surface_complete_
        // clipboard_request`). If the pane was torn down while the dialog was
        // up, `completion.finish` returns false and VoiceOver stays silent
        // rather than announcing an outcome that never happened.
        switch decision {
        case .confirmed:
            if completion.finish(data: data, confirmed: true) {
                announceClipboardReadAllowed(paneTitle: paneTitle)
            }
        case .cancelled:
            if completion.finish(data: "", confirmed: false) {
                announceClipboardReadCancelled(paneTitle: paneTitle)
            }
        case .dismissed:
            completion.finish(data: "", confirmed: false)
        }
    }

    @MainActor
    private static func completeUnsafePasteDecision(
        _ decision: ClipboardConfirmationDecision,
        data: String,
        completion: ClipboardRequestCompletion
    ) {
        // See completeClipboardReadDecision above: only announce when the
        // completion reached libghostty.
        switch decision {
        case .confirmed:
            if completion.finish(data: data, confirmed: true) {
                announceUnsafePasteAllowed()
            }
        case .cancelled:
            if completion.finish(data: "", confirmed: false) {
                announceUnsafePasteCancelled()
            }
        case .dismissed:
            completion.finish(data: "", confirmed: false)
        }
    }

    @MainActor
    private static func presentClipboardReadConfirmation(
        paneTitle: String,
        parentWindow: NSWindow?
    ) async -> ClipboardConfirmationDecision {
        // `paneTitle` is sourced from OSC 0/2 escape sequences — the same
        // channel a hostile program controls, so it can spoof its own title
        // (e.g. to "Finder") right before requesting a clipboard read. Treat
        // this as a best-effort hint for "who's asking," never as a verified
        // identity claim or a trust boundary.
        let displayTitle = sanitizedAlertTitle(paneTitle)
        let configuration = AwModalConfiguration(
            title: String(localized: "Allow clipboard access?"),
            body: String(localized: "A terminal program wants to read your clipboard. Reported pane title: \(displayTitle)"),
            confirmTitle: String(localized: "Allow"), cancelTitle: String(localized: "Cancel"),
            confirmAccessibilityLabel: String(localized: "Allow terminal program to read the clipboard"),
            keyboardHint: String(localized: "Press ⌘Return to allow. Return or Esc cancels."))
        return clipboardDecision(for: await AppDialog.confirm(configuration, on: parentWindow))
    }

    @MainActor
    private static func presentUnsafePasteConfirmation(
        data: String,
        parentWindow: NSWindow?
    ) async -> ClipboardConfirmationDecision {
        let configuration = AwModalConfiguration(
            title: String(localized: "This paste could run a command before you finish pasting. Paste anyway?"),
            body: unsafePasteConfirmationBody(for: data),
            confirmTitle: String(localized: "Paste Anyway"), cancelTitle: String(localized: "Cancel"),
            confirmAccessibilityLabel: String(localized: "Paste anyway"),
            keyboardHint: String(localized: "Press ⌘Return to paste anyway. Return or Esc cancels."))
        return clipboardDecision(for: await AppDialog.confirm(configuration, on: parentWindow))
    }

    // Mirrors the OSC 52 write-confirm dialog's preview line exactly (same
    // sanitizer, same truncation limits — see clipboardWriteConfirmationBody)
    // so the user can see what they're about to paste instead of approving
    // blind. Not private so tests can exercise it without an NSAlert.
    @MainActor
    static func unsafePasteConfirmationBody(for text: String) -> String {
        String(
            localized: "Preview: \(sanitizedClipboardPreview(text))",
            comment:
                "Preview line in the unsafe-paste confirmation dialog. Argument is a sanitized single-line preview of the pending paste content."
        )
    }

    private static func clipboardDecision(
        for response: NSApplication.ModalResponse
    ) -> ClipboardConfirmationDecision {
        switch response {
        case .OK:
            return .confirmed
        case .cancel:
            return .cancelled
        default:
            return .dismissed
        }
    }

    private static func compactTitle(_ raw: String) -> String {
        let oneLine =
            raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return oneLine.count > 60
            ? String(oneLine.prefix(60)) + "…"
            : oneLine
    }

    // Not private so tests can exercise the empty-title fallback and bidi
    // isolation without building an NSAlert.
    static func sanitizedAlertTitle(_ raw: String) -> String {
        let compact = compactTitle(raw)
        guard !compact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // `pane.title` has no hard non-empty guarantee (see
            // TerminalPane). Without this fallback an empty title collapses
            // the dialog's subject to nothing readable ("⁨⁩ wants to read
            // your clipboard. Allow?").
            let fallback = String(
                localized: "This terminal",
                comment: "Fallback subject in clipboard confirmation dialogs when the pane has no title."
            )
            return "\u{2068}\(fallback)\u{2069}"
        }
        return "\u{2068}\(compact)\u{2069}"
    }

    @MainActor
    private static func announceClipboardReadAllowed(paneTitle: String) {
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Allowed clipboard read for \(sanitizedAlertTitle(paneTitle))",
                comment:
                    "VoiceOver announcement after the user allows a terminal program to read the clipboard. Argument is the bidi-isolated pane title."
            ))
    }

    @MainActor
    private static func announceClipboardReadCancelled(paneTitle: String) {
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Clipboard read cancelled for \(sanitizedAlertTitle(paneTitle))",
                comment:
                    "VoiceOver announcement after the user cancels a terminal clipboard read. Argument is the bidi-isolated pane title."
            ))
    }

    @MainActor
    private static func announceUnsafePasteAllowed() {
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Paste allowed.",
                comment: "VoiceOver announcement after the user allows an unsafe paste."
            ))
    }

    @MainActor
    private static func announceUnsafePasteCancelled() {
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Paste cancelled.",
                comment: "VoiceOver announcement after the user cancels an unsafe paste."
            ))
    }
}

@MainActor
private final class ClipboardRequestCompletion {
    private var didComplete = false
    private let complete: @MainActor (_ data: String, _ confirmed: Bool) -> Bool

    init(_ complete: @escaping @MainActor (_ data: String, _ confirmed: Bool) -> Bool) {
        self.complete = complete
    }

    /// Returns whether the underlying completion actually reached
    /// libghostty. Idempotent: a second call (e.g. from an already-consumed
    /// dedup guard) is a no-op and returns `false`.
    @discardableResult
    func finish(data: String, confirmed: Bool) -> Bool {
        guard !didComplete else { return false }
        didComplete = true
        return complete(data, confirmed)
    }
}
