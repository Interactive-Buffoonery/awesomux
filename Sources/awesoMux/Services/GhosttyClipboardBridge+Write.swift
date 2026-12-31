import AppKit
import AwesoMuxConfig
import Darwin
import DesignSystem
import GhosttyKit
import UnicodeHygiene
import os

extension GhosttyRuntime {
    nonisolated static func writeClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        content: UnsafePointer<ghostty_clipboard_content_s>?,
        len: Int,
        confirm: Bool
    ) {
        guard location == GHOSTTY_CLIPBOARD_STANDARD || location == GHOSTTY_CLIPBOARD_SELECTION,
            let userdata, let content, len > 0
        else {
            return
        }

        let userdataAddress = UInt(bitPattern: userdata)
        let contentAddress = UInt(bitPattern: content)
        // LOAD-BEARING INVARIANT: `content` (and the `mime`/`data` it points to)
        // is owned by libghostty and freed the instant this callback returns —
        // see the stack-scoped `defer alloc.free(...)` in setClipboard /
        // Surface.clipboardWrite in vendor/ghostty. `onMainThreadSynchronously` runs the
        // closure SYNCHRONOUSLY (inline `assumeIsolated` on the main thread, or
        // `DispatchQueue.main.sync` otherwise), so every dereference below — up
        // to and including the bounded String copy in `textPlainContent` —
        // completes before we return into Zig and the buffer is freed. If
        // `onMainThreadSynchronously` is ever made async, or an `await`/`Task {}` is inserted
        // between here and the read, this becomes a use-after-free that copies
        // freed (potentially attacker-influenced) heap bytes onto the clipboard.
        // Copy `text` out before any suspension if that ever changes.
        onMainThreadSynchronously {
            guard let userdata = UnsafeMutableRawPointer(bitPattern: userdataAddress) else {
                return
            }
            guard let content = UnsafePointer<ghostty_clipboard_content_s>(bitPattern: contentAddress) else {
                return
            }

            let view = Unmanaged<GhosttySurfaceNSView>
                .fromOpaque(userdata)
                .takeUnretainedValue()
            let runtime = view.runtime
            guard let pasteboard = clipboardPasteboard(for: location) else { return }

            // Deny is also enforced upstream: when the ghostty `clipboard-write`
            // override (set from this same policy) is `deny`, libghostty drops
            // the OSC 52 write and never invokes this callback. This branch is
            // the app-side backstop for the window where the override and the
            // live provider could disagree (e.g. mid `applyTerminalSettings`).
            if confirm, runtime.clipboardWritePolicy == .deny {
                clipboardWriteLog.debug("OSC 52 clipboard write dropped: policy is deny")
                return
            }

            let text = textPlainContent(
                from: content,
                count: len,
                maximumBytes: confirm ? maximumConfirmedClipboardWriteBytes : nil
            )
            guard let text else {
                // No text/plain item, or a confirmed write past the hostile-
                // input backstop. Either way nothing reaches the clipboard and
                // no dialog shows; log so the silent drop is diagnosable.
                clipboardWriteLog.debug(
                    "OSC 52 clipboard write dropped: no usable text/plain payload or exceeded \(maximumConfirmedClipboardWriteBytes) bytes")
                return
            }

            // `text` is a copied String, so hopping into a Task here does not
            // violate the buffer-lifetime invariant above — nothing after this
            // point touches libghostty-owned memory. The confirmation sheet is
            // async, so the pasteboard write lands a turn later; the old
            // runModal path already deferred it behind a nested run loop.
            let sourceDescription = view.clipboardWriteSourceDescription
            let parentWindow = view.window
            Task { @MainActor in
                let allowed = await shouldWriteClipboard(
                    text,
                    policy: runtime.clipboardWritePolicy,
                    confirm: confirm,
                    location: location,
                    sourceDescription: sourceDescription,
                    parentWindow: parentWindow
                )
                guard allowed else { return }

                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            }
        }
    }

    @MainActor
    static var clipboardWriteConfirmationProvider: @MainActor (String, String?, NSWindow?) async -> Bool = {
        await confirmClipboardWrite(text: $0, sourceDescription: $1, anchorWindow: $2)
    }

    @MainActor
    private(set) static var isClipboardWriteAlertPresented = false

    /// Text and destination of the write showing its confirmation dialog, so
    /// redraw-spam duplicates can be dropped without losing another clipboard's write.
    @MainActor
    private static var activeClipboardWritePrompt: ClipboardWriteIdentity?

    /// The single waiting slot behind the open confirmation dialog. Depth is
    /// deliberately one: a newer distinct write supersedes an older waiting
    /// one (which resolves false), so a hostile or chatty program can never
    /// stack dialogs or grow an unbounded queue.
    @MainActor
    private static var pendingClipboardWrite: PendingClipboardWrite?

    private struct ClipboardWriteIdentity: Equatable {
        let text: String
        let location: ghostty_clipboard_e
    }

    private struct PendingClipboardWrite {
        let identity: ClipboardWriteIdentity
        let continuation: CheckedContinuation<Bool, Never>
    }

    /// Bumped by the test reset. A `shouldWriteClipboard` call that was
    /// suspended across a reset would otherwise run its deferred cleanup
    /// against state the reset already rebuilt (clearing a flag a newer call
    /// now owns); the stale generation makes that cleanup a no-op instead.
    @MainActor
    private static var clipboardWriteGateGeneration = 0

    @MainActor
    static func shouldWriteClipboard(
        _ text: String,
        policy: @autoclosure () -> TerminalConfig.ClipboardWritePolicy,
        confirm: Bool,
        location: ghostty_clipboard_e = GHOSTTY_CLIPBOARD_STANDARD,
        sourceDescription: String? = nil,
        parentWindow: NSWindow? = nil
    ) async -> Bool {
        // libghostty marks OSC 52 writes as `confirm` when clipboard-write is
        // configured to ask. Local copy actions also reach this callback, but
        // they use confirm=false and should preserve normal user copy behavior.
        guard confirm else { return true }
        let identity = ClipboardWriteIdentity(text: text, location: location)

        switch policy() {
        case .allow:
            return true
        case .deny:
            return false
        case .ask:
            if isClipboardWriteAlertPresented {
                // A TUI re-emitting OSC 52 on every redraw sends the same
                // payload each time; dropping duplicates keeps redraw spam
                // from re-prompting after the user answers once.
                guard identity != activeClipboardWritePrompt,
                    identity != pendingClipboardWrite?.identity
                else {
                    clipboardWriteLog.debug("OSC 52 clipboard write dropped: duplicate of a write already awaiting confirmation")
                    return false
                }
                if let superseded = pendingClipboardWrite {
                    pendingClipboardWrite = nil
                    clipboardWriteLog.debug(
                        "OSC 52 clipboard write dropped: superseded by a newer write while a confirmation dialog is open")
                    superseded.continuation.resume(returning: false)
                }
                let mayPresent = await withCheckedContinuation { continuation in
                    pendingClipboardWrite = PendingClipboardWrite(identity: identity, continuation: continuation)
                }
                guard mayPresent else { return false }
                // Resumed true: the closing dialog handed
                // `isClipboardWriteAlertPresented` ownership to this write
                // without ever clearing the flag, so no third write can slip
                // past during the handoff.
            } else {
                isClipboardWriteAlertPresented = true
            }

            activeClipboardWritePrompt = identity
            let generation = clipboardWriteGateGeneration
            defer {
                finishWritePrompt(generation: generation)
            }
            let parent = parentWindow ?? AppDialog.primary
            guard await AppDialog.waitForSheetSlot(on: parent), policy() != .deny else { return false }
            let approved = await clipboardWriteConfirmationProvider(text, sourceDescription, parent)
            return approved && policy() != .deny
        }
    }

    /// Observability for tests that need to know a burst write has parked in
    /// the waiting slot before firing the next one.
    @MainActor
    static var pendingClipboardWriteTextForTesting: String? {
        pendingClipboardWrite?.identity.text
    }

    @MainActor
    static func resetClipboardWriteConfirmationProviderForTesting() {
        clipboardWriteConfirmationProvider = {
            await confirmClipboardWrite(text: $0, sourceDescription: $1, anchorWindow: $2)
        }
        clipboardWriteGateGeneration += 1
        isClipboardWriteAlertPresented = false
        activeClipboardWritePrompt = nil
        if let pending = pendingClipboardWrite {
            pendingClipboardWrite = nil
            pending.continuation.resume(returning: false)
        }
    }

    @MainActor
    private static func confirmClipboardWrite(
        text: String,
        sourceDescription: String?,
        anchorWindow: NSWindow?
    ) async -> Bool {
        // Cancel stays the default (Return) so a reflexive Return keeps the
        // current clipboard rather than approving the terminal-origin write;
        // AwModal wires Return and Esc to Cancel. Same button-order convention
        // as the OSC 8 confirmation (see INT-22's confirmCloseIfNeeded).
        let configuration = AwModalConfiguration(
            title: String(
                localized: "Update clipboard from terminal escape sequence?",
                comment: "Title of the confirmation dialog for OSC 52 clipboard writes."
            ),
            body: clipboardWriteConfirmationBody(
                for: text,
                sourceDescription: sourceDescription
            ),
            confirmTitle: String(
                localized: "Update Clipboard",
                comment: "Destructive button on the terminal-origin clipboard write confirmation dialog."
            ),
            cancelTitle: String(
                localized: "Cancel",
                comment: "Default button on the OSC 52 clipboard write confirmation dialog."
            ),
            confirmAccessibilityLabel: String(
                localized: "Update clipboard from terminal escape sequence",
                comment: "VoiceOver label for approving an OSC 52 clipboard write."
            ),
            cancelAccessibilityLabel: String(
                localized: "Cancel and keep the current clipboard",
                comment: "VoiceOver label for cancelling an OSC 52 clipboard write."
            ),
            keyboardHint: String(
                localized: "Press ⌘Return to update clipboard. Return or Esc cancels.",
                comment: "Keyboard hint line on the OSC 52 clipboard-write confirmation dialog."
            )
        )
        return await AppDialog.confirm(configuration, on: anchorWindow) == .OK
    }

    @MainActor
    static func clipboardWriteConfirmationBody(
        for text: String,
        sourceDescription: String? = nil
    ) -> String {
        let byteCount = text.utf8.count
        let characterCount = text.count
        var body = String(
            localized: """
                Terminal output wants to replace the macOS clipboard with \
                \(characterCount) characters (\(byteCount) bytes).
                """,
            comment: "Body of the OSC 52 clipboard write confirmation dialog. Arguments are character count and byte count."
        )
        if let sourceDescription, !sourceDescription.isEmpty {
            body +=
                "\n\n"
                + String(
                    localized: "Source: \(sanitizedClipboardPreview(sourceDescription))",
                    comment:
                        "Source line in the OSC 52 clipboard write confirmation dialog. Argument is a sanitized workspace or pane description."
                )
        }
        body +=
            "\n\n"
            + String(
                localized: "Preview: \(sanitizedClipboardPreview(text))",
                comment: "Preview line in the OSC 52 clipboard write confirmation dialog. Argument is a sanitized single-line preview."
            )
        return body
    }

    static func sanitizedClipboardPreview(_ text: String) -> String {
        var oneLine = ""
        var previousWasSpace = false
        var wasTruncated = false

        for (index, scalar) in text.unicodeScalars.enumerated() {
            if index >= clipboardPreviewScalarLimit {
                wasTruncated = true
                break
            }

            let replacement = sanitizedClipboardPreviewScalar(scalar)
            if replacement == " " {
                guard !oneLine.isEmpty, !previousWasSpace else { continue }
                previousWasSpace = true
            } else {
                previousWasSpace = false
            }

            oneLine.append(replacement)
            if oneLine.count >= clipboardPreviewDisplayLimit {
                wasTruncated = true
                break
            }
        }

        oneLine = oneLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oneLine.isEmpty else {
            return String(
                localized: "(empty after sanitizing control characters)",
                comment: "Clipboard preview fallback when terminal-origin clipboard text contains only unsafe/control characters."
            )
        }
        // The scan loop above already caps `oneLine` at clipboardPreviewDisplayLimit
        // graphemes and sets `wasTruncated` when it does; trimming only shrinks it,
        // so no second prefix is needed here.
        return wasTruncated ? oneLine + "…" : oneLine
    }

    /// Replaces unsafe display scalars with a space using the shared alert-body policy.
    static func sanitizedClipboardPreviewScalar(_ scalar: Unicode.Scalar) -> Character {
        UnicodeHygiene.isUnsafeAlertBodyScalar(scalar) ? " " : Character(scalar)
    }

    nonisolated static func textPlainContent(
        from content: UnsafePointer<ghostty_clipboard_content_s>,
        count: Int,
        maximumBytes: Int? = nil
    ) -> String? {
        for index in 0..<count {
            let item = content[index]
            guard String(cString: item.mime) == "text/plain" else {
                continue
            }

            if let maximumBytes, item.len > maximumBytes { return nil }
            // Copy the borrowed bytes before the callback returns. This initializer
            // repairs invalid UTF-8 and preserves embedded nulls in terminal output.
            guard item.len > 0 else { return "" }
            let source = UnsafeRawPointer(item.data).assumingMemoryBound(to: UInt8.self)
            return String(unsafeUninitializedCapacity: item.len) { buffer in
                guard let destination = buffer.baseAddress else { return 0 }
                destination.initialize(from: source, count: item.len)
                return item.len
            }
        }

        return nil
    }

    private static func finishWritePrompt(generation: Int) {
        if generation != clipboardWriteGateGeneration {
            // A reset ran while this dialog was up; it already
            // resumed any pending write and rebuilt the gate state.
        } else if let next = pendingClipboardWrite {
            pendingClipboardWrite = nil
            activeClipboardWritePrompt = next.identity
            next.continuation.resume(returning: true)
        } else {
            isClipboardWriteAlertPresented = false
            activeClipboardWritePrompt = nil
        }
    }
}
