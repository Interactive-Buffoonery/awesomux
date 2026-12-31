import AppKit
import AwesoMuxConfig
import Darwin
import DesignSystem
import GhosttyKit
import UnicodeHygiene
import os

extension GhosttyRuntime {
    // Hostile-input backstop, not a UX cap: legitimate oversize writes (multi-
    // MB remote yanks) prompt like any other (INT-482), but ghostty's OSC
    // parser accepts arbitrarily large OSC 52 payloads, and everything past
    // this point is synchronous MainActor work on the decoded bytes. Applies
    // to confirmed writes only — the Allow path arrives confirm=false,
    // indistinguishable from a local copy.
    static let maximumConfirmedClipboardWriteBytes = 32 * 1024 * 1024
    static let clipboardPreviewScalarLimit = 512
    static let clipboardPreviewDisplayLimit = 160

    private static let selectionPasteboard = NSPasteboard.withUniqueName()

    static func clipboardPasteboard(for location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD:
            return .general
        case GHOSTTY_CLIPBOARD_SELECTION:
            return selectionPasteboard
        default:
            return nil
        }
    }

    // Diagnostics only. Every message here is payload-free (counts/policy, never
    // clipboard text) so it is safe to leave at a level Console captures —
    // these breadcrumbs are the only way a user debugging "my remote copy
    // silently does nothing" can tell awesoMux dropped the write on purpose.
    static let clipboardWriteLog = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "clipboard-write"
    )

    // Sibling to clipboardWriteLog above — same pattern, read-path category
    // so Console filtering doesn't conflate read and write clipboard events.
    // `nonisolated` because it's read from `confirmReadClipboard`'s
    // nil-userdata branch, which runs before any hop onto the main actor.
    nonisolated static let clipboardReadLog = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "clipboard-read"
    )

    enum ClipboardRequestKind: Equatable {
        case paste
        case osc52Read
        case osc52Write
        case unknown

        init(_ request: ghostty_clipboard_request_e) {
            switch request {
            case GHOSTTY_CLIPBOARD_REQUEST_PASTE:
                self = .paste
            case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ:
                self = .osc52Read
            case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE:
                self = .osc52Write
            default:
                self = .unknown
            }
        }
    }

    enum ClipboardConfirmationDecision: Equatable {
        case confirmed
        case cancelled
        case dismissed
    }

    /// Pure message for the nil-userdata anomaly, extracted so it's
    /// unit-testable without triggering the DEBUG assertion.
    nonisolated static func describeNilUserdataReadConfirm() -> String {
        "confirmReadClipboard called with nil userdata — pending libghostty read request cannot be completed (no surface handle available)"
    }

    /// Pure message for the read-start nil-userdata anomaly, extracted so it's
    /// unit-testable without triggering the DEBUG assertion.
    nonisolated static func describeNilUserdataReadClipboard() -> String {
        "readClipboard called with nil userdata — libghostty invoked the callback without a registered surface view (request cannot start)"
    }

    nonisolated static func readClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?,
        mimes: UnsafePointer<UnsafePointer<CChar>>?,
        mimesLen: Int,
        list: Bool = false
    ) -> ghostty_clipboard_read_result_e {
        guard location == GHOSTTY_CLIPBOARD_STANDARD || location == GHOSTTY_CLIPBOARD_SELECTION else {
            return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
        }
        guard let userdata else {
            // Nil userdata means libghostty invoked this callback without a
            // registered surface view. A non-`.started` result makes libghostty
            // destroy the request state it allocated for this read (see
            // Surface.clipboardRequest in vendor/ghostty's embedded.zig), so
            // nothing is left pending — this traps
            // the lifetime bug in DEBUG and logs it in RELEASE instead of a
            // silent drop.
            assertionFailure(describeNilUserdataReadClipboard())
            clipboardReadLog.error("\(describeNilUserdataReadClipboard(), privacy: .public)")
            return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
        }

        let userdataAddress = UInt(bitPattern: userdata)
        let stateAddress = state.map(UInt.init(bitPattern:))

        // LOAD-BEARING INVARIANT: `mimes` is libghostty-owned stack memory,
        // valid only for the synchronous duration of this callback. Decode it
        // HERE, before any closure capture, so no @MainActor closure ever
        // holds the raw pointer.
        let requestedMimes = decodeRequestedMimes(mimes, mimesLen: mimesLen)
        return onMainThreadSynchronously {
            guard let userdata = UnsafeMutableRawPointer(bitPattern: userdataAddress) else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }

            let view = Unmanaged<GhosttySurfaceNSView>
                .fromOpaque(userdata)
                .takeUnretainedValue()

            guard let pasteboard = clipboardPasteboard(for: location) else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }
            let pasteboardContent = TerminalPasteboardString.content(from: pasteboard)

            if RemoteHandoff.target(for: view.pane.executionPlan) != nil,
                let pasteboardContent,
                let candidate = TerminalPasteboardString.remoteHandoffCandidate(from: pasteboardContent)
            {
                view.beginRemoteHandoff(candidate)
                return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
            }

            // awesoMux serves exactly one representation: text/plain, sourced
            // through the same pasteboard-content ladder paste uses (file URLs
            // escaped as text, strings, materialized images).
            let servableText = pasteboardContent.flatMap { TerminalPasteboardString.string(from: $0) }
            let delivery = Self.planClipboardRead(
                requestedMimes: requestedMimes,
                list: list,
                servableText: servableText
            )

            // With nothing to serve and no listing requested there is
            // nothing to complete the read with.
            guard delivery.deliverable else {
                // Payload-free detail: which mimes were asked for, so a
                // wrong-mime rejection isn't mistaken for an empty clipboard.
                clipboardReadLog.debug(
                    "Clipboard read unavailable: no servable representation (requested: \(requestedMimes.joined(separator: ", "), privacy: .public))"
                )
                return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
            }

            // Propagate completion failure (surface already torn down):
            // libghostty frees the request state it allocated only when this
            // callback returns a non-started result or the completion call
            // actually lands, so an unconditional `.started` here would strand
            // the native request.
            let completed = view.completeReadRequest(
                contents: delivery.contents,
                available: delivery.available,
                state: stateAddress.flatMap(UnsafeMutableRawPointer.init(bitPattern:))
            )
            return completed
                ? GHOSTTY_CLIPBOARD_READ_STARTED
                : GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
        }
    }

    /// What a clipboard READ should hand back to libghostty. Produced by the
    /// pure routing decision in `planClipboardRead`.
    struct ClipboardReadDelivery {
        /// Representations to deliver, in serve order.
        let contents: [(mime: String, data: Data)]
        /// Available-type listing for listing requests.
        let available: [String]
        /// False when nothing can be served AND no listing was requested —
        /// libghostty must receive a non-started result instead of an empty
        /// completion.
        let deliverable: Bool
    }

    /// Pure mime/list routing decision for a clipboard READ, split from
    /// `readClipboard` so the requested-mime matrix is unit-testable without
    /// a live pasteboard. Requested mimes awesoMux cannot serve are skipped
    /// rather than failing the whole read; a pure listing request passes no
    /// mimes at all, so the listing must be independent of whether any
    /// representation was actually read.
    nonisolated static func planClipboardRead(
        requestedMimes: [String],
        list: Bool,
        servableText: String?
    ) -> ClipboardReadDelivery {
        var contents: [(mime: String, data: Data)] = []
        if requestedMimes.contains("text/plain"), let servableText {
            contents.append(("text/plain", Data(servableText.utf8)))
        }
        let available: [String] =
            list && servableText != nil ? ["text/plain"] : []
        return ClipboardReadDelivery(
            contents: contents,
            available: available,
            deliverable: !contents.isEmpty || list
        )
    }

    nonisolated static func confirmReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        confirm: UnsafePointer<ghostty_clipboard_confirm_s>?,
        state: UnsafeMutableRawPointer?,
        request: ghostty_clipboard_request_e
    ) {
        let requestKind = ClipboardRequestKind(request)

        guard let userdata else {
            // Nil userdata means libghostty invoked this callback without a
            // registered surface view. There is no completion API that
            // doesn't require a `ghostty_surface_t` (verified against
            // vendor/ghostty's embedded.zig/Surface.zig), so the pending
            // request cannot be resolved here — this traps the lifetime
            // bug in DEBUG and logs it in RELEASE instead of a silent drop.
            assertionFailure(describeNilUserdataReadConfirm())
            clipboardReadLog.error("\(describeNilUserdataReadConfirm(), privacy: .public)")
            return
        }

        let userdataAddress = UInt(bitPattern: userdata)
        let stateAddress = state.map(UInt.init(bitPattern:))
        let confirmAddress = confirm.map(UInt.init(bitPattern:))

        onMainThreadSynchronously {
            guard let userdata = UnsafeMutableRawPointer(bitPattern: userdataAddress) else {
                return
            }

            let view = Unmanaged<GhosttySurfaceNSView>
                .fromOpaque(userdata)
                .takeUnretainedValue()

            let confirmClipboardRead = view.runtime.shouldConfirmClipboardRead

            // Peek at whether a dialog will actually be presented so the C
            // payload decode below can be skipped on the discard paths
            // (unknown/write kind, the toggle-disabled early-out, the
            // nested-request dedup guard). `resolveClipboardConfirmationRequest`
            // remains the single source of truth for whether to actually
            // present a dialog — if this peek ever drifts from its guards the
            // worst case is one wasted decode, never a missed confirmation.
            let willPresentDialog: Bool
            switch requestKind {
            case .paste:
                willPresentDialog = !isUnsafePasteAlertPresented
            case .osc52Read:
                willPresentDialog = confirmClipboardRead && !isClipboardReadAlertPresented
            case .osc52Write, .unknown:
                willPresentDialog = false
            }

            // LOAD-BEARING INVARIANT: `confirm` and everything it points to are
            // owned by libghostty and only valid for the synchronous duration
            // of this callback — same ownership shape as `writeClipboard`'s
            // `content` pointer below. The `Task { @MainActor in }` this feeds
            // does NOT run synchronously with this call (Task{} schedules, it
            // doesn't block), so the payload must be copied to Swift values
            // before entering the Task, never inside it.
            // Nil off the discard paths (unknown/write kind, toggle-disabled,
            // nested-request dedup): they never present a dialog and never
            // reach a confirmed delivery.
            let confirmPayload: ClipboardConfirmPayload?
            if willPresentDialog,
                let confirmAddress,
                let confirm = UnsafePointer<ghostty_clipboard_confirm_s>(bitPattern: confirmAddress)
            {
                confirmPayload = Self.decodeClipboardConfirmPayload(from: confirm.pointee)
            } else {
                confirmPayload = nil
            }
            let requestData = confirmPayload?.preview ?? ""

            Task { @MainActor in
                await resolveClipboardConfirmationRequest(
                    data: requestData,
                    requestKind: requestKind,
                    // The LIVE title, not the cached `pane`: this dialog asks the
                    // user to authorise a clipboard read *for a named pane*, and
                    // `pane` is only refreshed by `updateNSView`, which a
                    // display-only title write no longer triggers (issue #311).
                    // Naming a title the user can no longer see on screen makes
                    // the permission decision unjudgeable.
                    paneTitle: view.liveTitle,
                    parentWindow: view.window,
                    confirmClipboardRead: confirmClipboardRead && view.runtime.shouldConfirmClipboardRead
                ) { _, confirmed in
                    return completeReadConfirmation(
                        confirmed: confirmed, confirmPayload: confirmPayload, view: view, stateAddress: stateAddress)
                }
            }
        }
    }

    nonisolated private static func decodeRequestedMimes(_ mimes: UnsafePointer<UnsafePointer<CChar>>?, mimesLen: Int) -> [String] {
        var requestedMimes: [String] = []
        if let mimes {
            for index in 0..<mimesLen {
                let mimePtr = mimes[index]
                let mime = String(cString: mimePtr)
                guard !requestedMimes.contains(mime) else { continue }
                requestedMimes.append(mime)
            }
        }

        return requestedMimes
    }
    private static func completeReadConfirmation(
        confirmed: Bool, confirmPayload: ClipboardConfirmPayload?, view: GhosttySurfaceNSView, stateAddress: UInt?
    ) -> Bool {
        guard confirmed else {
            // A dropped or cancelled confirmation denies the native
            // request outright — completing it unconfirmed is only
            // meaningful for read completions, never prompts.
            return view.denyClipboardRequest(
                state: stateAddress.flatMap(UnsafeMutableRawPointer.init(bitPattern:))
            )
        }
        guard let deliverableText = confirmPayload?.deliverableText else {
            // The preview was a byte-summary fallback (binary or
            // undecodable payload): awesoMux serves text only, so
            // confirming denies instead of pasting the summary as
            // clipboard content.
            clipboardReadLog.debug(
                "Clipboard read-confirm denied: payload carries no decodable text/plain representation"
            )
            return view.denyClipboardRequest(
                state: stateAddress.flatMap(UnsafeMutableRawPointer.init(bitPattern:))
            )
        }
        return view.completeClipboardRequest(
            data: deliverableText,
            state: stateAddress.flatMap(UnsafeMutableRawPointer.init(bitPattern:)),
            confirmed: true
        )
    }
}
