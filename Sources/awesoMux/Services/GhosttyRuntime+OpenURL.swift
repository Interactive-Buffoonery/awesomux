import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import os
import SwiftUI

struct OpenURLAction {
    let value: String

    init(_ action: ghostty_action_open_url_s) {
        guard action.len > 0 else {
            value = ""
            return
        }

        let data = Data(bytes: action.url, count: Int(action.len))
        value = String(data: data, encoding: .utf8) ?? ""
    }

    /// Plain-click link activation. libghostty's own release-time
    /// activation (`processLinks` → `linkAtPos`) requires the click's real mods
    /// to equal ⌘ exactly, so a plain click over a hovered link never fires
    /// `GHOSTTY_ACTION_OPEN_URL` — the app opens those itself from the link
    /// string it already received via `MOUSE_OVER_LINK`, through this same
    /// struct so the resolve/classify/confirm path is byte-identical.
    init(_ value: String) {
        self.value = value
    }

    static let allowedSchemes: Set<String> = ["http", "https", "mailto", "file"]

    var url: URL? {
        Self.resolve(value)
    }

    /// Pure resolution logic, split out from `url` so the scheme-allowlist +
    /// markdown gate + schemeless-path branch can be unit tested directly
    /// against plain strings — no `ghostty_action_open_url_s` C struct needed.
    static func resolve(_ value: String) -> URL? {
        guard !value.isEmpty else {
            return nil
        }

        // `candidate` only supplies the scheme check below; the schemeless
        // branch re-derives everything from raw `value`, never from
        // `candidate`. This guard still gates entry into that branch, so a
        // syntactically-invalid `URL(string:)` parse (not expected in
        // practice — Foundation's parser is very lenient) would reject an
        // otherwise-valid absolute path before it's ever considered.
        guard let candidate = URL(string: value) else {
            return nil
        }

        guard let scheme = candidate.scheme?.lowercased() else {
            // Schemeless payload: libghostty's default link regex matches bare
            // filesystem paths (not just OSC 8 file:// URIs) and hands them to
            // us with no scheme prefix at all (INT-622). Route through the
            // same markdown-only, unsafe-codepoint-gated check as the file://
            // branch below — no new capability, just a second entry point
            // into the identical gate.
            return MarkdownLinkIntercept.documentURL(forSchemelessPath: value)
        }

        // Allowlist safe schemes only. Intentionally narrower than upstream
        // Ghostty (which falls back to expanding schemeless payloads as file
        // paths and opens any schemed URL via NSWorkspace). Even with a
        // scheme, file:// can read arbitrary local files; javascript:/data:
        // execute script in the default browser; custom handlers like
        // vscode://, slack://, obsidian:// take side-effecting actions on
        // attacker-controlled payloads.
        // Only allowlisted schemes may reach the external opener.
        guard Self.allowedSchemes.contains(scheme) else {
            return nil
        }

        // Admit only Markdown files here. Passing an OSC 8 file link to
        // NSWorkspace.open could launch a local executable without confirmation.
        if scheme == "file" {
            return MarkdownLinkIntercept.documentURL(forFileURL: candidate)
        }

        return candidate
    }
}

extension GhosttyRuntime {
    @MainActor
    static var recentLinkRemoteSnapshotProvider:
        (@MainActor (RemoteMarkdownReference, UUID) -> RemoteMarkdownFetchCoordinator.PreparedAttempt)?

    @MainActor
    static func resetRecentLinkRemoteSnapshotProviderForTesting() {
        recentLinkRemoteSnapshotProvider = nil
    }

    @MainActor
    static var remoteMarkdownRoutingFailurePresenter: @MainActor (NSView?) -> Void = {
        presentRemoteMarkdownRoutingFailure(from: $0)
    }

    @MainActor
    static func resetRemoteMarkdownRoutingFailurePresenterForTesting() {
        remoteMarkdownRoutingFailurePresenter = {
            presentRemoteMarkdownRoutingFailure(from: $0)
        }
    }

    /// Presented when a remote Markdown *fetch* produced nothing to show — in
    /// practice a failed local cache/failure-page write, not a rejected path.
    /// Kept separate from `remoteMarkdownRoutingFailurePresenter` so the
    /// boundary-violation copy is never shown for an ordinary save failure, and
    /// presented in the initiating window so it does not block the run loop
    /// while the send bar's busy latch is still held.
    @MainActor
    static var remoteMarkdownFetchFailurePresenter: @MainActor (NSView?) -> Void = {
        presentRemoteMarkdownFetchFailure(from: $0)
    }

    @MainActor
    static func resetRemoteMarkdownFetchFailurePresenterForTesting() {
        remoteMarkdownFetchFailurePresenter = {
            presentRemoteMarkdownFetchFailure(from: $0)
        }
    }

    @MainActor
    static var terminalLinkOpenFailurePresenter: @MainActor (NSView?) -> Void = {
        presentTerminalLinkOpenFailure(from: $0)
    }

    @MainActor
    static func resetTerminalLinkOpenFailurePresenterForTesting() {
        terminalLinkOpenFailurePresenter = {
            presentTerminalLinkOpenFailure(from: $0)
        }
    }

    /// Opens an externally-sourced URL through `URLClassifier` — used by OSC 8
    /// hyperlink click-through and by chrome (the Path Bar PR chip). Direct open
    /// for plain ASCII http/https, non-confusable single-script IDN hosts, and
    /// bare `mailto:`; block-confirm modal for confusable-script hosts (TR39
    /// homograph risk — mixed-script or whole-script) or undecodable punycode,
    /// embedded userinfo (the classic
    /// `user@host` phishing trick), `mailto:` with attacker-controllable
    /// prefill parameters
    /// (`to`/`body`/`cc`/`bcc`/`subject` per RFC 6068), malformed http(s) URLs
    /// missing a host, URL paths containing invisible/bidi/RTL-override
    /// codepoints, and any scheme outside the allowlist (defense-in-depth;
    /// `OpenURLAction.url` should drop most of these earlier).
    ///
    /// Modal follows INT-22's button-order + reentry-guard conventions:
    /// Cancel is the default (Return) and Esc also cancels — both wired
    /// by the native warning. Command-Return explicitly opens the URL.
    /// Concurrent requests are dropped while a
    /// confirm is already on screen.
    @MainActor
    static func openURL(_ url: URL) {
        // `awesomux-remote-md:` links are an app-internal document-link
        // encoding for remote snapshot tabs. They must only ever be handled
        // by the document-link sink — never by this generic terminal/OSC
        // surface, and never by the OS or the URL classifier. Drop them here
        // so a crafted terminal hyperlink cannot arrive with our own scheme.
        guard url.scheme?.lowercased() != RemoteMarkdownReference.remoteMarkdownLinkScheme else {
            return
        }
        // Intercept local Markdown links before URLClassifier (which would
        // pass them straight to NSWorkspace). An injected handler routes the
        // URL into the active session's document pane.
        // Non-markdown file:// URLs never reach here — OpenURLAction.url
        // drops them at the source, so this check is both sufficient and
        // complete for all file URLs that openURL will ever receive.
        if let documentURL = MarkdownLinkIntercept.documentURL(forFileURL: url) {
            // Fail closed: if no handler is configured (startup window, teardown),
            // do nothing: local Markdown must never fall through to the OS opener.
            routeDocumentURL(documentURL)
            return
        }

        switch URLClassifier.classify(url) {
        case .openDirect:
            NSWorkspace.shared.open(url)
        case let .blockConfirm(reason, displayHost, punycodeHost):
            guard !isURLConfirmAlertPresented else { return }
            // Flip the guard before the async hop so a burst of OSC 8 opens
            // arriving while the sheet is up is dropped, not queued; it only
            // resets once the confirmation resolves.
            isURLConfirmAlertPresented = true
            Task { @MainActor in
                defer { isURLConfirmAlertPresented = false }
                if await urlOpenConfirmationProvider(url, reason, displayHost, punycodeHost) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    @MainActor
    private static func presentRemoteMarkdownRoutingFailure(from view: NSView?) {
        AppDialog.notice(
            String(
                localized: "Cannot Open Remote Markdown",
                comment: "Title for a remote Markdown path that cannot be resolved safely"
            ),
            String(
                localized: "awesoMux could not establish a trusted remote path for this link.",
                comment: "Explanation for rejecting an unsafe or unresolved remote Markdown path"
            ), in: view?.window)
    }

    /// A fetch that returns nothing to show is a local write failure — the
    /// downloaded copy could not be saved — so the copy names that, not path
    /// trust. Prefer the key window so the alert sheets rather than blocking.
    @MainActor
    private static func presentRemoteMarkdownFetchFailure(from view: NSView?) {
        AppDialog.notice(
            String(
                localized: "Couldn’t Open Remote Markdown",
                comment: "Title when a remote Markdown fetch completed but nothing could be saved to show"
            ),
            String(
                localized:
                    "awesoMux fetched the file but could not save it locally. Check available disk space and permissions, then try again.",
                comment: "Explanation for a remote Markdown cache write failure"
            ), in: view?.window)
    }

    @MainActor
    private static func presentTerminalLinkOpenFailure(from view: NSView?) {
        AppDialog.notice(
            String(
                localized: "Cannot Open This Terminal Link",
                comment: "Title for a terminal link that awesoMux rejected or could not resolve"
            ),
            String(
                localized:
                    "From terminal output, awesoMux opens safe web and email links plus existing Markdown files. Other local files and unsafe links stay blocked.",
                comment: "Explanation of the terminal link-opening security boundary"
            ), in: view?.window)
    }
}

extension GhosttyRuntime {
    /// Reentry guard for the OSC 8 block-confirm. OSC 8 actions arrive via
    /// `Task { @MainActor in openURL(url) }` from a nonisolated C
    /// callback; without this flag, a terminal program emitting
    /// hyperlinks in a tight loop (or a hostile remote spraying OSC 8)
    /// can stack multiple confirmation sheets. Mirrors INT-22's
    /// `isCloseConfirmAlertPresented` pattern in
    /// `AwesoMuxApp.confirmCloseIfNeeded`.
    @MainActor
    private(set) static var isURLConfirmAlertPresented = false

    /// Injectable confirmation seam mirroring
    /// `clipboardWriteConfirmationProvider` so tests can drive the
    /// block-confirm flow without presenting UI.
    @MainActor
    static var urlOpenConfirmationProvider: @MainActor (URL, URLClassifier.BlockReason, String?, String?) async -> Bool = {
        await confirmBlockedURL($0, reason: $1, displayHost: $2, punycodeHost: $3)
    }

    @MainActor
    static func alertBodyForBlockedURL(
        _ url: URL,
        reason: URLClassifier.BlockReason,
        displayHost: String?,
        punycodeHost: String?
    ) -> String {
        blockConfirmBody(
            for: url,
            reason: reason,
            displayHost: displayHost,
            punycodeHost: punycodeHost
        )
    }
}
