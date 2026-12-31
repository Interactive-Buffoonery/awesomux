import AppKit
import AwesoMuxCore

@MainActor
enum TerminalAccessibilityAnnouncer {
    static func announceNewTerminalOutput() {
        post(
            String(localized: "New terminal output.", comment: "VoiceOver cue after new lines arrive in the focused terminal."),
            priority: .low
        )
    }

    /// Shared loading sentence for remote Markdown fetches (OSC, recent-link,
    /// Md→Md, typed path) and the matching spinner accessibility label. Builders
    /// and both post timings (async hop vs immediate) share this one
    /// `String(localized:)` so wording cannot drift (ADR-0014).
    static let remoteMarkdownLoadingAnnouncement = String(
        localized: "Loading remote Markdown.",
        comment: "Progress status and VoiceOver announcement while fetching a remote Markdown snapshot"
    )

    /// Default loading announcement — hops to the next main-runloop tick via
    /// `announce(_:)`. Prefer `announceRemoteMarkdownLoadingImmediately()` when
    /// the announcing UI is still presented and about to dismiss (typed-path
    /// sheet submit); the hop exists so *teardown* does not swallow speech.
    static func announceRemoteMarkdownLoading() {
        announce(remoteMarkdownLoadingAnnouncement)
    }

    /// Posts the loading announcement on the current turn. Use while a sheet
    /// (or other presenting UI) is still up and about to dismiss — posting
    /// through `announce(_:)`'s async hop can lose or reorder the cue once
    /// dismiss starts on this turn. Does not change the global hop used by
    /// menu/drag callers.
    static func announceRemoteMarkdownLoadingImmediately() {
        post(remoteMarkdownLoadingAnnouncement, priority: .medium)
    }

    /// Posted after a Markdown→Markdown open whose destination carried a
    /// `#fragment`. Fragment scroll is deferred, so
    /// the document opens at the top — VoiceOver says so instead of leaving
    /// the user hunting for the section.
    static func announceRemoteMarkdownOpenedAtTop() {
        announce(
            String(
                localized: "Opened at the top of the document. Section jumps are not supported yet.",
                comment: "VoiceOver announcement when a Markdown link with a section anchor opens at the document top"
            ))
    }

    static func announceRemoteMarkdown(_ outcome: RemoteMarkdownFetchOutcome) {
        announce(remoteMarkdownAnnouncement(for: outcome))
    }

    /// Same VoiceOver sentence as a `.cached` outcome: the tab still shows the
    /// last copy that arrived, and the attempt itself failed. Used when fetch
    /// returns `nil` (cache/failure-page write miss) so Refresh does not invent
    /// a second translation unit for the same fact.
    static func announceRemoteMarkdownRefreshUnavailable() {
        announce(remoteMarkdownRefreshFailedAnnouncement)
    }

    static func remoteMarkdownAnnouncement(for outcome: RemoteMarkdownFetchOutcome) -> String {
        switch outcome {
        case .fresh:
            String(localized: "Remote Markdown loaded.", comment: "VoiceOver announcement after a fresh remote Markdown document loads")
        // One string for every reason, unlike `.failureDocument` below. An
        // over-cap refresh failure now also raises `DocumentOversizeBanner`
        // over the retained copy, and that row IS a single labelled AX element
        // carrying the full explanation — so a second, more specific
        // announcement here would say the same thing twice to the only user
        // who hears it.
        case .cached:
            remoteMarkdownRefreshFailedAnnouncement
        // Per reason, not one string for the case: the generated page's heading
        // renders inside a `.staticText` body, so it is not reachable as an AX
        // heading. This announcement is the only place a VoiceOver user learns
        // *why* — and "fetch failed" invites a retry that, for an oversize or
        // missing file, buys another eight-second SSH round trip and the same
        // page.
        case .failureDocument(_, .oversize):
            String(
                localized: "Remote Markdown is too large to open. Opening an explanation instead.",
                comment: "VoiceOver announcement when a remote Markdown file exceeds the size cap"
            )
        case .failureDocument(_, .notFound):
            String(
                localized: "Remote Markdown file not found on the host. Opening an explanation instead.",
                comment: "VoiceOver announcement when a remote Markdown file is missing or unreadable"
            )
        case .failureDocument(_, .connection):
            String(
                localized: "Remote Markdown fetch failed. Opening the failure document.",
                comment: "VoiceOver announcement when an initial remote Markdown fetch fails"
            )
        }
    }

    /// Shared by `.cached` outcomes and a nil fetch result from Refresh/restore.
    private static let remoteMarkdownRefreshFailedAnnouncement = String(
        localized: "Remote Markdown refresh failed. Showing the saved cached copy, which may be stale.",
        comment: "VoiceOver announcement when a failed refresh falls back to cached remote Markdown"
    )

    static func announceSettingsError(
        _ message: String?,
        announce: (String) -> Void = {
            TerminalAccessibilityAnnouncer.announce($0, priority: .high)
        }
    ) {
        guard let message else { return }
        announce(message)
    }

    static func paneDescriptor(
        for paneID: TerminalPane.ID,
        in session: TerminalSession?
    ) -> String? {
        guard let session, let pane = session.layout.pane(id: paneID) else { return nil }
        guard let number = session.layout.visiblePaneNumber(for: paneID) else {
            let title = PaneTitleBarView.displayTitle(title: pane.title, workingDirectory: pane.workingDirectory)
            return String(
                localized: "tab \(title)",
                comment: "Spoken name of a shell tab, used inside a longer VoiceOver announcement."
            )
        }
        guard session.layout.paneCount > 1 else { return nil }
        let title = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty
            ? String(
                localized: "pane \(number)",
                comment: "Spoken name of an untitled pane, used inside a longer VoiceOver announcement."
            )
            : String(
                localized: "pane \(number), \(title)",
                comment: "Spoken pane number and title, used inside a longer VoiceOver announcement."
            )
    }

    /// Newline-strip + truncate to 60 characters with ellipsis, mirroring
    /// `AwesoMuxApp.compactTitle`. This helper only compacts for speech; it is
    /// NOT the bidi/control-character defense. Titles reaching the announcer
    /// come from the session store, which sanitizes at ingress via
    /// `SessionStoreText.sanitizedTitle` → `UnicodeHygiene.sanitize` (bidi
    /// overrides/isolates and control scalars stripped — pinned by
    /// `SessionStoreSanitizationTests.stripsBidiOverrides`). Kept here anyway
    /// so an overlong or multi-line title can't dominate a spoken string.
    static func compactTitle(_ raw: String) -> String {
        let oneLine =
            raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return oneLine.count > 60
            ? String(oneLine.prefix(60)) + "…"
            : oneLine
    }

    static func siblingPaneExitErrorAnnouncement(sessionTitle: String) -> String {
        let trimmed = compactTitle(sessionTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Pane ended with an error."
        }
        return "Pane in \(trimmed) ended with an error."
    }

    static func workspaceClosedAfterProcessExitAnnouncement(
        exitedWithError: Bool
    ) -> String {
        if exitedWithError {
            return "Workspace closed. Terminal process ended with an error."
        }
        return "Workspace closed. Terminal process exited."
    }

    static func announceSiblingPaneExitError(sessionTitle: String) {
        post(
            siblingPaneExitErrorAnnouncement(sessionTitle: sessionTitle),
            priority: .medium
        )
    }

    static func announceWorkspaceClosedAfterProcessExit(exitedWithError: Bool) {
        // Route through `announce(...)` so the documented next-runloop-tick hop
        // (which keeps the announcement from being swallowed while a menu/drag is
        // tearing down) lives in exactly one place.
        announce(
            workspaceClosedAfterProcessExitAnnouncement(exitedWithError: exitedWithError),
            priority: .high
        )
    }

    static func announceShellRecycled() {
        post("New shell started.", priority: .high)
    }

    static func announceSessionRespawnedFresh(workspace: String, paneDescriptor: String?) {
        let workspace = compactTitle(workspace)
        let paneDescriptor = paneDescriptor.map(compactTitle)
        let message =
            if let paneDescriptor {
                String(
                    localized:
                        "In \(workspace), \(paneDescriptor): This saved pane started a fresh shell instead of reconnecting to its previous session.",
                    comment: "Restart notice announcement naming the workspace and split pane"
                )
            } else {
                String(
                    localized: "In \(workspace): This saved pane started a fresh shell instead of reconnecting to its previous session.",
                    comment: "Restart notice announcement naming the workspace"
                )
            }
        post(message, priority: .medium)
    }

    /// `paneDescriptor` (e.g. `"pane 2, web"`) is passed only when the session
    /// is a split — two panes in one session would otherwise speak identical
    /// strings and a VoiceOver user couldn't tell which pane is ready. The
    /// descriptor carries a tree-order ordinal because pane titles can be
    /// duplicated (split clones the seed title) or blank by design.
    static func waitingForInputAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        let session = compactTitle(sessionTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        let pane = paneDescriptor.map(compactTitle)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (session.isEmpty, pane.isEmpty) {
        case (true, true):
            return "Agent waiting for your input."
        case (false, true):
            return "Agent waiting for your input in \(session)."
        case (true, false):
            return "Agent waiting for your input in \(pane)."
        case (false, false):
            return "Agent waiting for your input in \(session), \(pane)."
        }
    }

    static func errorClearedAndWaitingForInputAnnouncement(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) -> String {
        "Session error cleared. "
            + waitingForInputAnnouncement(
                sessionTitle: sessionTitle,
                paneDescriptor: paneDescriptor
            )
    }

    /// `.high` priority is deliberate: "agent ready for your input" is
    /// the transition the user is actively waiting on, unlike the passive
    /// error-entered/cleared signals which stay at `.medium`.
    static func announceWaitingForInput(sessionTitle: String, paneDescriptor: String? = nil) {
        post(
            waitingForInputAnnouncement(
                sessionTitle: sessionTitle,
                paneDescriptor: paneDescriptor
            ),
            priority: .high
        )
    }

    static func announceErrorClearedAndWaitingForInput(
        sessionTitle: String,
        paneDescriptor: String? = nil
    ) {
        post(
            errorClearedAndWaitingForInputAnnouncement(
                sessionTitle: sessionTitle,
                paneDescriptor: paneDescriptor
            ),
            priority: .high
        )
    }

    static func announceErrorEntered() {
        post("Session error.", priority: .medium)
    }

    static func announceErrorCleared() {
        post("Session error cleared.", priority: .medium)
    }

    static func announceErrorClearedAndShellRecycled() {
        post("Session error cleared. New shell started.", priority: .high)
    }

    // MARK: - Agent transcript resume

    /// Spoken when Resume is invoked while a session-log probe for the same
    /// document is already in flight. Not a denial — nothing is wrong — but
    /// silence would be a dead command on either route: the menu driver never
    /// sees the button's busy state, and the button's local busy state never
    /// sees the menu route's probe (the shared in-flight set lives in
    /// `AgentTranscriptResumeStaging`, which no view observes). The probe can
    /// take seconds on a cold directory walk, so both routes say so instead.
    /// Not `.high`: no terminal contents changed, so nothing competes for a
    /// screen reader.
    static func resumeAlreadyCheckingAnnouncement() -> String {
        String(
            localized: "Already checking this session's log.",
            comment:
                "VoiceOver announcement when Resume is invoked while a session-log probe is already in flight"
        )
    }

    static func announceResumeAlreadyChecking() {
        // Through `announce(...)`, not `post`: Resume can be driven from a
        // menu item or palette row, and the next-runloop-tick hop keeps the
        // announcement from being swallowed while that menu dismisses.
        announce(resumeAlreadyCheckingAnnouncement())
    }

    /// Post a VoiceOver announcement, deferred to the next main-runloop tick.
    ///
    /// The async hop is load-bearing for menu- and drop-driven announcements:
    /// posting synchronously while a menu is still dismissing (or a drag session
    /// is tearing down) lets the announcement get swallowed by the system's own
    /// AX traffic. The single shared implementation used by the app commands and
    /// the pane drag/drop path so the two can't drift.
    ///
    /// Callers that still have presenting UI up (typed-path sheet submit) should
    /// use `post` / `announceRemoteMarkdownLoadingImmediately()` instead so the
    /// cue lands before dismiss starts on this turn.
    static func announce(_ message: String, priority: NSAccessibilityPriorityLevel = .medium) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                post(message, priority: priority)
            }
        }
    }

    /// Test seam + production poster. Tests replace this to observe whether a
    /// cue posts on the current turn (immediate) or only after a main-queue
    /// drain (async hop). Production default posts through AppKit AX.
    /// Production code must never reassign this; tests use
    /// `setAnnouncementPosterForTesting` (debug builds only).
    private(set) static var announcementPoster: (String, NSAccessibilityPriorityLevel) -> Void = {
        message,
        priority in
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue,
            ]
        )
    }

    #if DEBUG
        static func setAnnouncementPosterForTesting(
            _ poster: @escaping (String, NSAccessibilityPriorityLevel) -> Void
        ) {
            announcementPoster = poster
        }
    #endif

    static func post(_ message: String, priority: NSAccessibilityPriorityLevel) {
        announcementPoster(message, priority)
    }
}
