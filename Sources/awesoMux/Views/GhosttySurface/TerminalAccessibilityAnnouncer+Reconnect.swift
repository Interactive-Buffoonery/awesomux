import AppKit
import AwesoMuxCore

extension TerminalAccessibilityAnnouncer {
    /// Spoken when a remote pane's bridge dies and the reconnect overlay
    /// appears. `host` names the dropped host; `paneDescriptor`
    /// disambiguates a split. The single voice for the disconnect transition —
    /// `markError` suppresses its generic "Session error." for this case.
    /// `isRemoteOwned` must track the overlay's own branch. A sighted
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

    /// Spoken when a manual remote reconnect lands its `attached` confirmation,
    /// the recovery counterpart to the disconnect announcement.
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

    /// Compact the raw pane title here so a long or multiline title cannot
    /// overwhelm any VoiceOver announcement that includes the descriptor.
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
}
