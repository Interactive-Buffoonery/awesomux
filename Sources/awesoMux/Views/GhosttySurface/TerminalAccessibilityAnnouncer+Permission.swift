import AppKit
import AwesoMuxCore

extension TerminalAccessibilityAnnouncer {
    // MARK: - Remote permission prompts

    /// A silent badge can leave a VoiceOver user unaware of a blocking
    /// request. Name the pane when available so they can find the prompt.
    static func permissionPromptArrivedAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                String(
                    localized: "Permission requested in \(pane).",
                    comment: "VoiceOver announcement when a remote agent asks for a permission decision in a named split pane"
                )
            },
            withSession: { session in
                String(
                    localized: "Permission requested in \(session).",
                    comment: "VoiceOver announcement when a remote agent asks for a permission decision, naming the workspace"
                )
            },
            plain: String(
                localized: "Permission requested.",
                comment: "VoiceOver announcement when a remote agent asks for a permission decision"
            )
        )
    }

    /// Timeout announcement — the local deadline fired and the prompt resolved as
    /// deny. Spoken so a silently-vanishing prompt is never mistaken for one that
    /// was answered.
    static func permissionPromptTimedOutAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                String(
                    localized: "Permission request timed out in \(pane).",
                    comment: "VoiceOver announcement when a remote permission prompt expires (denied) in a named split pane"
                )
            },
            withSession: { session in
                String(
                    localized: "Permission request timed out in \(session).",
                    comment: "VoiceOver announcement when a remote permission prompt expires (denied), naming the workspace"
                )
            },
            plain: String(
                localized: "Permission request timed out.",
                comment: "VoiceOver announcement when a remote permission prompt expires and is denied"
            )
        )
    }

    /// Decision-confirmation announcement so activating Allow/Deny on the
    /// last prompt still gives a VoiceOver user an explicit outcome.
    static func permissionPromptDecidedAnnouncement(
        allowed: Bool,
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                allowed
                    ? String(
                        localized: "Permission granted in \(pane).",
                        comment: "VoiceOver announcement confirming the user allowed a remote permission request in a named split pane"
                    )
                    : String(
                        localized: "Permission denied in \(pane).",
                        comment: "VoiceOver announcement confirming the user denied a remote permission request in a named split pane"
                    )
            },
            withSession: { session in
                allowed
                    ? String(
                        localized: "Permission granted in \(session).",
                        comment: "VoiceOver announcement confirming the user allowed a remote permission request, naming the workspace"
                    )
                    : String(
                        localized: "Permission denied in \(session).",
                        comment: "VoiceOver announcement confirming the user denied a remote permission request, naming the workspace"
                    )
            },
            plain: allowed
                ? String(
                    localized: "Permission granted.",
                    comment: "VoiceOver announcement confirming the user allowed a remote permission request"
                )
                : String(
                    localized: "Permission denied.",
                    comment: "VoiceOver announcement confirming the user denied a remote permission request"
                )
        )
    }

    /// Cancellation announcement — the request reached a terminal state without
    /// a user decision (agent cancelled, connection lost, or backpressure
    /// overflow). Same silent-vanish rationale as the timeout announcement.
    static func permissionPromptCancelledAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                String(
                    localized: "Permission request cancelled in \(pane).",
                    comment: "VoiceOver announcement when a remote permission prompt is cancelled in a named split pane"
                )
            },
            withSession: { session in
                String(
                    localized: "Permission request cancelled in \(session).",
                    comment: "VoiceOver announcement when a remote permission prompt is cancelled, naming the workspace"
                )
            },
            plain: String(
                localized: "Permission request cancelled.",
                comment: "VoiceOver announcement when a remote permission prompt is cancelled"
            )
        )
    }

    /// FIFO-advancement announcement — a queued prompt just became the active
    /// one, so a keyboard/VoiceOver user knows a new prompt is now reachable.
    static func permissionPromptAdvancedAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                String(
                    localized: "Next permission request in \(pane).",
                    comment: "VoiceOver announcement when a queued remote permission prompt becomes active in a named split pane"
                )
            },
            withSession: { session in
                String(
                    localized: "Next permission request in \(session).",
                    comment: "VoiceOver announcement when a queued remote permission prompt becomes active, naming the workspace"
                )
            },
            plain: String(
                localized: "Next permission request.",
                comment: "VoiceOver announcement when a queued remote permission prompt becomes active"
            )
        )
    }

    /// Focus-move announcement — spoken when the
    /// `focusPermissionPrompt` palette command deliberately moves keyboard
    /// focus to the banner. The focus move itself is otherwise only
    /// perceivable visually (the contrasting focus ring); a VoiceOver user
    /// needs the same signal, and it also names the moment the keyboard-Allow
    /// mappings (⌘⏎ / A) become live.
    static func permissionPromptFocusedAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        permissionPromptAnnouncement(
            sessionTitle: sessionTitle,
            paneDescriptor: paneDescriptor,
            withPane: { pane in
                String(
                    localized: "Permission prompt focused in \(pane).",
                    comment:
                        "VoiceOver announcement when the focus-permission-prompt command moves keyboard focus to a named split pane's remote permission banner"
                )
            },
            withSession: { session in
                String(
                    localized: "Permission prompt focused in \(session).",
                    comment:
                        "VoiceOver announcement when the focus-permission-prompt command moves keyboard focus to the remote permission banner, naming the workspace"
                )
            },
            plain: String(
                localized: "Permission prompt focused.",
                comment:
                    "VoiceOver announcement when the focus-permission-prompt command moves keyboard focus to the remote permission banner"
            )
        )
    }

    /// Shared shape for the permission announcements above: prefer the pane
    /// descriptor (a split), fall back to the workspace title, then to the bare
    /// sentence. Mirrors `waitingForInputAnnouncement`'s empty-vs-present logic
    /// and reuses `compactTitle` so an overlong title can't dominate speech.
    private static func permissionPromptAnnouncement(
        sessionTitle: String,
        paneDescriptor: String?,
        withPane: (String) -> String,
        withSession: (String) -> String,
        plain: String
    ) -> String {
        let pane = paneDescriptor.map(compactTitle)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !pane.isEmpty {
            return withPane(pane)
        }
        let session = compactTitle(sessionTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        return session.isEmpty ? plain : withSession(session)
    }
}
