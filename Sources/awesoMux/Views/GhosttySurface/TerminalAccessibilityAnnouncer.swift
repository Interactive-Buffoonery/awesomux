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
    /// `#fragment`. Fragment scroll is deferred (same as local INT-758), so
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

    /// Tree-order pane descriptor (e.g. `"pane 2, web"`), spoken only when the
    /// session has multiple terminal panes so a VoiceOver user can tell which
    /// pane an announcement is about. The ordinal is the guaranteed
    /// discriminator (pane titles can be duplicated or blank by design); the
    /// title is appended when present. Mirrors the view-side
    /// `livePaneDescriptorForAnnouncement`, shared so the reconnect/disconnect
    /// announcements (which fire from the enactor and overlay, not that view
    /// extension) use the identical form (INT-697 fix #8).
    static func paneDescriptor(
        for paneID: TerminalPane.ID,
        in session: TerminalSession?
    ) -> String? {
        guard let session else { return nil }
        let panes = session.panes
        guard panes.count > 1,
            let index = panes.firstIndex(where: { $0.id == paneID })
        else {
            return nil
        }
        let title = panes[index].title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "pane \(index + 1)" : "pane \(index + 1), \(title)"
    }
    /// Newline-strip + truncate to 60 characters with ellipsis, mirroring
    /// `AwesoMuxApp.compactTitle`. This helper only compacts for speech; it is
    /// NOT the bidi/control-character defense. Titles reaching the announcer
    /// come from the session store, which sanitizes at ingress via
    /// `SessionStoreText.sanitizedTitle` → `UnicodeHygiene.sanitize` (bidi
    /// overrides/isolates and control scalars stripped — pinned by
    /// `SessionStoreSanitizationTests.stripsBidiOverrides`). Kept here anyway
    /// so an overlong or multi-line title can't dominate a spoken string
    /// (INT-668).
    private static func compactTitle(_ raw: String) -> String {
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

    /// Spoken when a remote pane's bridge dies and the reconnect overlay
    /// appears (INT-697). `host` names the dropped host; `paneDescriptor`
    /// disambiguates a split. The single voice for the disconnect transition —
    /// `markError` suppresses its generic "Session error." for this case.
    /// `isRemoteOwned` must track the overlay's own branch (#238). A sighted
    /// user can read the corrected copy and self-correct; this announcement is
    /// the only signal a VoiceOver user gets when focus is elsewhere, so it is
    /// the LAST place that can afford to keep asserting a connectivity cause.
    static func remoteDisconnectedAnnouncement(
        host: String,
        paneDescriptor: String? = nil,
        isRemoteOwned: Bool = false,
        backgroundSessionsEnabled: Bool = true
    ) -> String {
        let pane = trimmedPaneDescriptor(paneDescriptor)
        if isRemoteOwned {
            let recovery = String(
                localized: "Check that the host is reachable and has awesoMux, amx, or zmx installed. Reconnect available.",
                comment: "VoiceOver recovery guidance after a remote-owned session fails, naming both possible causes"
            )
            if let pane {
                return String(
                    localized: "Session on \(host) in \(pane) unavailable.",
                    comment: "VoiceOver announcement when a remote-owned pane's session in a split could not be reached"
                ) + " " + recovery
            }
            return String(
                localized: "Session on \(host) unavailable.",
                comment: "VoiceOver announcement when a remote-owned pane's session could not be reached"
            ) + " " + recovery
        }
        // A remote-owned pane never reaches the background-sessions arm: it runs
        // independently of the bridge toggle, including its local carrier.
        if !backgroundSessionsEnabled {
            if let pane {
                return String(
                    localized: "Disconnected from \(host) in \(pane). Background sessions are off. Enable them to reconnect.",
                    comment:
                        "VoiceOver announcement when a managed SSH pane in a split is blocked because background terminal sessions are disabled"
                )
            }
            return String(
                localized: "Disconnected from \(host). Background sessions are off. Enable them to reconnect.",
                comment: "VoiceOver announcement when a managed SSH pane is blocked because background terminal sessions are disabled"
            )
        }
        let reconnectHelp = String(
            localized: "Check that the hostname or SSH config alias exists and is reachable. Reconnect available.",
            comment: "VoiceOver recovery guidance after an SSH connection fails"
        )
        if let pane {
            let failure = String(
                localized: "SSH connection to \(host) in \(pane) failed.",
                comment: "VoiceOver announcement when a remote pane's SSH connection fails in a split"
            )
            return failure + " " + reconnectHelp
        }
        let failure = String(
            localized: "SSH connection to \(host) failed.",
            comment: "VoiceOver announcement when a remote pane's SSH connection fails"
        )
        return failure + " " + reconnectHelp
    }

    static func announceRemoteDisconnected(
        host: String,
        paneDescriptor: String? = nil,
        isRemoteOwned: Bool = false,
        backgroundSessionsEnabled: Bool = true
    ) {
        post(
            remoteDisconnectedAnnouncement(
                host: host,
                paneDescriptor: paneDescriptor,
                isRemoteOwned: isRemoteOwned,
                backgroundSessionsEnabled: backgroundSessionsEnabled
            ),
            priority: .medium
        )
    }

    /// Spoken when a manual remote reconnect lands its `attached` confirmation
    /// (INT-697), the recovery counterpart to the disconnect announcement.
    /// `host` is nil when the pane had moved to a local group (a plain restart,
    /// no host to name) — success is still announced so it's never silent.
    ///
    /// Only for panes with a status side channel, where `attached` is real
    /// evidence the session is back. A remote-owned pane has no such channel and
    /// must use `announceRemoteReconnectStarted` instead.
    static func announceRemoteReconnected(host: String?, paneDescriptor: String? = nil) {
        let pane = trimmedPaneDescriptor(paneDescriptor)
        let message: String
        switch (host, pane) {
        case let (host?, pane?):
            message = String(
                localized: "Reconnected to \(host) in \(pane).",
                comment: "VoiceOver announcement when a remote pane in a split reconnects, naming the host and pane"
            )
        case let (host?, nil):
            message = String(
                localized: "Reconnected to \(host).",
                comment: "VoiceOver announcement when a remote pane's SSH connection is re-established after a manual reconnect"
            )
        case let (nil, pane?):
            message = String(
                localized: "Reconnected in \(pane).",
                comment: "VoiceOver announcement when a moved-to-local pane in a split reconnects, with no host to name"
            )
        case (nil, nil):
            message = String(
                localized: "Reconnected.",
                comment: "VoiceOver announcement when a moved-to-local pane reconnects, with no host to name"
            )
        }
        post(message, priority: .medium)
    }

    /// Spoken when a remote-OWNED pane's reconnect has been dialed but not yet
    /// confirmed. That pane has no local status side channel, so a spawned ssh
    /// child is the only signal available and it proves nothing about the far
    /// host — an unreachable host, a pending authentication prompt, or a missing
    /// `zmx` all spawn just as successfully. Speaking "Reconnected to X" there
    /// told a VoiceOver user the session was back when it may not be, so this
    /// names only what actually happened. The outcome still gets its own voice:
    /// a failure re-latches and the disconnected overlay announces it.
    static func remoteReconnectStartedAnnouncement(
        host: String?,
        paneDescriptor: String? = nil
    ) -> String {
        let pane = trimmedPaneDescriptor(paneDescriptor)
        switch (host, pane) {
        case let (host?, pane?):
            return String(
                localized: "Reconnecting to \(host) in \(pane).",
                comment: "VoiceOver announcement when a reconnect attempt starts for a remote pane in a split, naming the host and pane"
            )
        case let (host?, nil):
            return String(
                localized: "Reconnecting to \(host).",
                comment: "VoiceOver announcement when a reconnect attempt starts for a remote pane, naming the host"
            )
        case let (nil, pane?):
            return String(
                localized: "Reconnecting in \(pane).",
                comment: "VoiceOver announcement when a reconnect attempt starts for a moved-to-local pane in a split, with no host to name"
            )
        case (nil, nil):
            return String(
                localized: "Reconnecting.",
                comment: "VoiceOver announcement when a reconnect attempt starts for a moved-to-local pane, with no host to name"
            )
        }
    }

    static func announceRemoteReconnectStarted(host: String?, paneDescriptor: String? = nil) {
        post(
            remoteReconnectStartedAnnouncement(host: host, paneDescriptor: paneDescriptor),
            priority: .medium
        )
    }

    /// Compacts before trimming: `paneDescriptor(for:in:)` embeds the pane's
    /// raw title, so without this an overlong or multi-line title would
    /// dominate the spoken string — the case `compactTitle` exists to prevent
    /// (INT-668). Applied here rather than at each announcement so a new
    /// caller inherits the bound instead of having to remember it.
    private static func trimmedPaneDescriptor(_ descriptor: String?) -> String? {
        guard
            let trimmed = descriptor.map(compactTitle)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    /// `paneDescriptor` (e.g. `"pane 2, web"`) is passed only when the session
    /// is a split — two panes in one session would otherwise speak identical
    /// strings and a VoiceOver user couldn't tell which pane is ready. The
    /// descriptor carries a tree-order ordinal because pane titles can be
    /// duplicated (split clones the seed title) or blank by design
    /// (cross-model review, INT-419).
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

    /// `.high` priority is deliberate (INT-419): "agent ready for your input" is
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

    // MARK: - Remote permission prompts (INT-698)

    /// Prompt-arrival announcement — a remote agent is asking for authorization.
    /// Names the pane so a VoiceOver user knows *where*, and (per the spec's
    /// accessibility contract) is spoken because a prompt that surfaces silently
    /// as an attention badge is indistinguishable from one that never arrived.
    /// Pure builder; the caller posts it (or a test asserts on it) so the
    /// announcement seam stays injectable, matching `waitingForInputAnnouncement`.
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

    /// Decision-confirmation announcement — the user's Allow/Deny went through
    /// (review finding: every other terminal state was announced except the
    /// success path, so a VoiceOver user activating Allow on the last prompt
    /// got total silence and had to guess whether it registered).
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

    /// Focus-move announcement (INT-698 addendum) — spoken when the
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

    private static func post(_ message: String, priority: NSAccessibilityPriorityLevel) {
        announcementPoster(message, priority)
    }
}
