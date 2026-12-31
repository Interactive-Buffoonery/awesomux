import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import UnicodeHygiene
import os

extension GhosttyRuntime {
    /// Closure wired by `AppDelegate.bind` to route `file://*.md` clicks into
    /// the active session's document pane. Kept as a `static` because `openURL`
    /// is a `static @MainActor func` with no access to an instance. `@MainActor`
    /// isolation matches `openURL` and `AppDelegate.bind`, so no additional
    /// synchronisation is needed.
    @MainActor
    private static var openDocumentHandler: ((URL) -> Void)?

    @MainActor
    static func setOpenDocumentHandler(_ handler: ((URL) -> Void)?) {
        openDocumentHandler = handler
    }

    @MainActor
    static func routeDocumentURL(_ url: URL) {
        openDocumentHandler?(url)
    }

    /// Sanitizes a user-controllable substring before interpolation
    /// into the alert details. Replaces every codepoint that
    /// could forge a line-break, line-direction flip, or invisible
    /// gap in the dialog body with a single space — Foundation's
    /// percent-decoding of URL components turns `%0A` (LF),
    /// `%E2%80%A8` (LINE SEPARATOR `U+2028`), `%E2%80%A9` (PARAGRAPH
    /// SEPARATOR `U+2029`), `%E2%80%AE` (RTL OVERRIDE), etc. into
    /// their literal codepoints, any of which would render as a fake
    /// line break or directional flip in the dialog and let an
    /// attacker forge a "Full URL: https://safe.example" line that
    /// hides the real resolved host.
    private static func sanitizedForAlertBody(_ value: String) -> String {
        let scrubbed = value.unicodeScalars.map { scalar -> Character in
            if UnicodeHygiene.isUnsafeAlertBodyScalar(scalar) {
                return " "
            }
            return Character(scalar)
        }
        return String(scrubbed)
    }

    @MainActor
    static func confirmBlockedURL(
        _ url: URL,
        reason: URLClassifier.BlockReason,
        displayHost: String?,
        punycodeHost: String?
    ) async -> Bool {
        // When the Unicode and punycode forms of an IDN host differ, the
        // pair moves out of the body into a dedicated comparison view so
        // the spoofable form and the resolved form sit side by side.
        let hostComparison: (display: String, punycode: String)? = {
            guard reason == .nonAsciiHost,
                let display = displayHost,
                let puny = punycodeHost,
                display != puny
            else { return nil }
            return (sanitizedForAlertBody(display), sanitizedForAlertBody(puny))
        }()

        let body = blockConfirmBody(
            for: url,
            reason: reason,
            displayHost: displayHost,
            punycodeHost: punycodeHost,
            includeHostLines: hostComparison == nil
        )
        let accessoryView = blockedURLAccessory(body: body, hostComparison: hostComparison)
        // Presented through NSAlert.confirmDestructive — the same dialog as
        // every other destructive confirm in the app (live-smoke direction:
        // no bespoke chrome for this surface). That path already wires
        // Cancel as the default button (Return and Esc both cancel), marks
        // Open destructive, and installs the scoped ⌘Return accept monitor
        // (NSAlert.layout() strips Return-family keyEquivalents from
        // destructive buttons, so the monitor stays load-bearing). Title
        // keeps the "Security warning:" prefix so VoiceOver gets an audible
        // cue this is a security gate even when the punycode hostname is
        // pronounced fluently by TTS.
        return NSAlert.confirmDestructive(
            title: String(
                localized: "Security warning: \(blockConfirmTitle(for: reason))",
                comment: "Outer wrapper for the OSC 8 confirmation dialog title. Inner argument is the reason-specific question."
            ),
            body: "",
            keyboardHint: String(
                localized: "Press ⌘Return to open. Return or Esc cancels.",
                comment: "Keyboard hint line on the OSC 8 hyperlink confirmation dialog."
            ),
            destructiveTitle: String(
                localized: "Open",
                comment: "Destructive button on the OSC 8 hyperlink confirmation dialog. Opens the URL in the default handler."
            ),
            cancelTitle: String(
                localized: "Cancel",
                comment: "Default button on the OSC 8 hyperlink confirmation dialog. Cancels the open."
            ),
            destructiveAccessibilityLabel: String(
                localized: "Open URL anyway",
                comment:
                    "VoiceOver label for the destructive Open button on the OSC 8 hyperlink confirmation dialog. More descriptive than the visual 'Open' so a user who tabs to the button still has context."
            ),
            cancelAccessibilityLabel: String(
                localized: "Cancel and do not open URL",
                comment:
                    "VoiceOver label for the Cancel button on the OSC 8 hyperlink confirmation dialog. More descriptive than the visual 'Cancel' so a user who tabs to the button still has context."
            ),
            accessoryView: accessoryView
        )
    }

    private static func blockedURLAccessory(body: String, hostComparison: (display: String, punycode: String)?) -> NSView {
        // The scroll area shows the full URL with no display length cap; that
        // cap's removal must never drop the `sanitizedForAlertBody` anti-spoofing scrub.
        let accessoryView = NSHostingView(
            rootView: ConsentScrollView(maximumHeight: 280) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(body)
                        .awFont(AwFont.Interface.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if let pair = hostComparison {
                        BlockedURLHostComparisonView(
                            displayHost: pair.display,
                            punycodeHost: pair.punycode
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 400, height: 280, alignment: .top)
            .dialogAppearance()
        )
        accessoryView.setFrameSize(NSSize(width: 400, height: 280))

        return accessoryView
    }

    private static func blockConfirmTitle(for reason: URLClassifier.BlockReason) -> String {
        switch reason {
        case .nonAsciiHost:
            String(
                localized: "Open URL with an unverified host?",
                comment:
                    "OSC 8 dialog title segment when the URL's host mixes confusable scripts, is a whole-script confusable, or has undecodable punycode."
            )
        case .embeddedUserInfo:
            String(
                localized: "Open URL with embedded login info?",
                comment: "OSC 8 confirmation dialog title segment when the URL has a `user@host` prefix that may disguise the real host."
            )
        case .missingHost:
            String(
                localized: "Open malformed URL?",
                comment: "OSC 8 confirmation dialog title segment when the URL parsed but has no host component."
            )
        case .pathHasUnsafeCodepoints:
            String(
                localized: "Open URL with hidden characters?",
                comment:
                    "OSC 8 confirmation dialog title segment when the URL path contains bidi-override / zero-width / control codepoints."
            )
        case .mailtoWithParameters:
            String(
                localized: "Open prefilled email?",
                comment: "OSC 8 confirmation dialog title segment when a mailto URL has prefill parameters."
            )
        case .disallowedScheme:
            String(
                localized: "Open URL with non-standard scheme?",
                comment: "OSC 8 confirmation dialog title segment when the URL's scheme is outside http/https/mailto."
            )
        }
    }

    static func blockConfirmBody(
        for url: URL,
        reason: URLClassifier.BlockReason,
        displayHost: String?,
        punycodeHost: String?,
        includeHostLines: Bool = true
    ) -> String {
        var lines: [String] = []
        switch reason {
        case .nonAsciiHost:
            lines += hostWarningLines(displayHost: displayHost, punycodeHost: punycodeHost, includeHostLines: includeHostLines)
        case .embeddedUserInfo:
            lines += userInfoWarningLines(url: url, displayHost: displayHost)
        case .missingHost:
            lines.append(
                String(
                    localized: "This URL parses but has no host. Likely malformed.",
                    comment: "Body of the OSC 8 confirmation dialog for an http(s) URL with no host component."
                ))
        case .pathHasUnsafeCodepoints:
            lines.append(
                String(
                    localized:
                        "This URL's path contains invisible or direction-flipping characters that may disguise the file extension or target.",
                    comment:
                        "Body of the OSC 8 confirmation dialog for a URL whose path contains bidi-override, zero-width, or control codepoints."
                ))
            if let host = displayHost {
                lines.append(
                    String(
                        localized: "Host: \u{2068}\(Self.sanitizedForAlertBody(host))\u{2069}",
                        comment:
                            "Line of the OSC 8 confirmation dialog body showing the bidi-isolated host of a URL flagged for path-content issues."
                    ))
            }
        case .mailtoWithParameters:
            lines += mailWarningLines(url: url)
        case .disallowedScheme:
            lines.append(
                String(
                    localized: "Scheme: \(url.scheme ?? "unknown")",
                    comment: "Line of the OSC 8 confirmation dialog body explicitly calling out the non-standard scheme name."
                ))
            lines.append(
                String(
                    localized: "This URL uses a scheme outside the standard web/mail allowlist.",
                    comment: "Body summary of the OSC 8 confirmation dialog for a non-standard scheme."
                ))
        }
        lines.append("")
        lines.append(
            String(
                localized: "Full URL: \(fullURLString(for: url))",
                comment: "Line of the OSC 8 confirmation dialog body showing the full URL. Argument is the URL string."
            ))
        return lines.joined(separator: "\n")
    }

    /// Preserves the full URL while replacing unsafe alert-body scalars with spaces.
    private static func fullURLString(for url: URL) -> String {
        let raw = url.absoluteString.unicodeScalars.map { scalar -> Character in
            UnicodeHygiene.isUnsafeAlertBodyScalar(scalar) ? " " : Character(scalar)
        }
        return String(raw)
    }

    private static func hostWarningLines(displayHost: String?, punycodeHost: String?, includeHostLines: Bool) -> [String] {
        var lines: [String] = []
        if let display = displayHost,
            let puny = punycodeHost,
            display != puny
        {
            // Skipped when the modal shows the dedicated host
            // comparison view instead of these text lines.
            if includeHostLines {
                lines.append(
                    String(
                        localized: "Display: \u{2068}\(Self.sanitizedForAlertBody(display))\u{2069}",
                        comment:
                            "Line of the OSC 8 confirmation dialog body showing the Unicode form of an IDN host. Argument is bidi-isolated."
                    ))
                lines.append(
                    String(
                        localized: "Resolves to: \(Self.sanitizedForAlertBody(puny))",
                        comment:
                            "Line of the OSC 8 confirmation dialog body showing the punycode form an IDN host actually resolves to."
                    ))
            }
        } else if let display = displayHost ?? punycodeHost {
            lines.append("\u{2068}\(Self.sanitizedForAlertBody(display))\u{2069}")
        } else {
            // Unreachable from URLClassifier (both-nil hosts return
            // .missingHost before .nonAsciiHost) — defensive copy for
            // direct callers only.
            lines.append(
                String(
                    localized: "This URL's host could not be verified.",
                    comment: "Fallback body line when host accessors are unavailable but the URL's host was flagged as suspicious."
                ))
        }
        return lines
    }

    private static func userInfoWarningLines(url: URL, displayHost: String?) -> [String] {
        var lines: [String] = []
        // Surface BOTH the deceptive prefix (userinfo) AND the
        // actual host. `URLComponents.user` / `.password` are
        // percent-decoded, so `%0A` becomes a literal newline that
        // would otherwise inject forged lines into this dialog —
        // `sanitizedForAlertBody` strips controls before
        // interpolation. Bidi isolates wrap the result so a
        // non-ASCII userinfo can't reorder the surrounding template.
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let user = components?.user ?? ""
        let password = components?.password ?? ""
        let visiblePrefix: String
        if !password.isEmpty {
            visiblePrefix = user.isEmpty ? ":\(password)" : "\(user):\(password)"
        } else {
            visiblePrefix = user
        }
        lines.append(
            String(
                localized: "Visible prefix: \u{2068}\(Self.sanitizedForAlertBody(visiblePrefix))\u{2069}",
                comment:
                    "Line of the OSC 8 confirmation dialog body showing the bidi-isolated `user@` prefix that disguises the real host."
            ))
        if let host = displayHost {
            lines.append(
                String(
                    localized: "Actual host: \u{2068}\(Self.sanitizedForAlertBody(host))\u{2069}",
                    comment:
                        "Line of the OSC 8 confirmation dialog body showing the bidi-isolated real host that NSWorkspace would open."
                ))
        }
        return lines
    }

    private static func mailWarningLines(url: URL) -> [String] {
        var lines: [String] = []
        // Surface the recipient (in URL path OR `to` query param
        // per RFC 6068) and any prefilled subject explicitly —
        // buried in the absoluteString below they're easy to miss.
        // Both `path` and the decoded query values are percent-
        // decoded by Foundation, so `%0A` becomes a literal newline
        // that would otherwise inject forged "Full URL:" / "Host:"
        // lines into this dialog. Sanitize before interpolation.
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let toParams =
            components?
            .queryItems?
            .filter { $0.name.lowercased() == "to" }
            .compactMap(\.value)
            .filter { !$0.isEmpty } ?? []
        let recipients = ([url.path].filter { !$0.isEmpty } + toParams)
            .joined(separator: ", ")
        let subject = components?
            .queryItems?
            .first(where: { $0.name.lowercased() == "subject" })?
            .value
        if !recipients.isEmpty {
            lines.append(
                String(
                    localized: "To: \u{2068}\(Self.sanitizedForAlertBody(recipients))\u{2069}",
                    comment: "Line of the OSC 8 confirmation dialog body showing the bidi-isolated mailto recipients."
                ))
        }
        if let subject, !subject.isEmpty {
            lines.append(
                String(
                    localized: "Subject: \u{2068}\(Self.sanitizedForAlertBody(subject))\u{2069}",
                    comment: "Line of the OSC 8 confirmation dialog body showing the bidi-isolated mailto subject prefill."
                ))
        }
        lines.append(
            String(
                localized: "This link prefills the recipient, body, or subject. Verify before opening.",
                comment: "Body summary of the OSC 8 confirmation dialog for a mailto with attacker-controlled prefill parameters."
            ))
        return lines
    }
}
