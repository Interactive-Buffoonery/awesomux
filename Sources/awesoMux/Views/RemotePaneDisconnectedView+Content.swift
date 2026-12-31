import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// The three-way overlay text/button content for `RemotePaneDisconnectedView`,
/// pulled out as a pure function so the label/enabled logic is testable
/// without standing up a view hierarchy.
struct RemotePaneDisconnectedContent {
    let title: String
    let description: String
    let buttonLabel: String
    let buttonEnabled: Bool

    private static func connectionDescription(captured: RemoteTarget, liveTarget: RemoteTarget?, isRemoteOwned: Bool, isReconnecting: Bool)
        -> String
    {
        var description =
            isRemoteOwned
            ? String(
                localized: "Could not reach \(captured.host), or the session ended.",
                comment: "Description under the remote-owned session overlay title, naming the remote host"
            )
            : String(
                localized: "Could not connect to \(captured.host), or the connection ended.",
                comment: "Description under the SSH connection failed overlay title, naming the remote host"
            )
        // If the session moved to a DIFFERENT remote host while latched, the
        // button names the live host but the description names the captured
        // one — spell out the move so the two hostnames aren't silently
        // contradictory.
        if let liveTarget, liveTarget.host != captured.host {
            description +=
                "\n"
                + String(
                    localized: "This workspace now targets \(liveTarget.host).",
                    comment:
                        "Second description line on the remote-disconnected overlay when the workspace moved to a different remote host than the one that dropped"
                )
        }
        if !isReconnecting {
            let diagnosticTarget = liveTarget ?? captured
            description +=
                "\n"
                + (isRemoteOwned
                    ? String(
                        localized:
                            "A named session is kept alive by the remote host, so check that \(diagnosticTarget.host) is reachable and has awesoMux, amx, or zmx installed.",
                        comment: "Guidance shown after a remote-owned session fails, naming both possible causes"
                    )
                    : String(
                        localized: "Check that \(diagnosticTarget.host) is a valid hostname or SSH config alias and is reachable.",
                        comment: "Guidance shown after a managed SSH connection fails"
                    ))
                + "\n"
                + String(
                    localized: "For more details, try ssh \(diagnosticTarget.sshDestination) in a local workspace.",
                    comment: "Safe ordinary SSH diagnostic shown after a managed SSH connection fails"
                )
        }
        return description
    }

    private static func connectionTitle(isReconnecting: Bool, isRemoteOwned: Bool) -> String {
        // While reconnecting, show the in-flight state rather than "Disconnected"
        // over a live retry.
        let title: String
        if isReconnecting {
            title = String(
                localized: "Reconnecting…",
                comment: "Title on the remote-pane overlay while a manual reconnect is in flight"
            )
        } else if isRemoteOwned {
            // Claiming SSH failed is a coin flip for this pane: the far host's
            // backend failing to launch reaches the same latch.
            title = String(
                localized: "Remote session unavailable",
                comment: "Title on the overlay covering a remote-owned pane whose session could not be reached"
            )
        } else {
            title = String(
                localized: "SSH connection failed",
                comment: "Title on the overlay covering a remote pane whose SSH connection failed or ended"
            )
        }
        return title
    }

    private static func reconnectButtonLabel(liveTarget: RemoteTarget?) -> String {
        let buttonLabel: String
        if let liveTarget {
            // The LIVE target wins the label — it's what the reconnect attach
            // actually dials. If the session moved groups while latched, the
            // captured (disconnect-time) host and the live host can differ.
            buttonLabel = String(
                localized: "Reconnect to \(liveTarget.host)",
                comment: "Button label to reconnect a disconnected remote pane, naming the CURRENT live target host"
            )
        } else {
            buttonLabel = String(
                localized: "Restart pane",
                comment:
                    "Button label on the remote-disconnected overlay when the pane's session has moved to a local group, so there is no remote host to reconnect to"
            )
        }
        return buttonLabel
    }

    /// - Parameters:
    ///   - state: the latched pane's `remoteReconnect` value.
    ///   - liveTarget: the pane's durable execution target read fresh at render
    ///     time. It may differ from the target captured in `state` after an
    ///     explicit pane retarget operation.
    ///   - isRemoteOwned: whether the far host owns the session. Such a pane can
    ///     land here from a second, entirely different failure — ssh connected
    ///     fine and the remote backend was missing — so pure connectivity
    ///     guidance would misdiagnose it.
    static func make(
        state: RemoteReconnectState,
        liveTarget: RemoteTarget?,
        isRemoteOwned: Bool = false,
        backgroundSessionsEnabled: Bool = true
    ) -> Self {
        let captured = state.context.target
        let buttonEnabled: Bool
        let isReconnecting: Bool
        switch state {
        case .disconnected:
            buttonEnabled = true
            isReconnecting = false
        case .reconnecting:
            buttonEnabled = false
            isReconnecting = true
        }

        // A remote-owned session runs with no local `amx` daemon in front of it,
        // so the command-bridge setting is nothing to it — the same reason the
        // connect sheet neither requires nor offers to enable it.
        if !backgroundSessionsEnabled, !isRemoteOwned, let liveTarget, !isReconnecting {
            return Self(
                title: String(
                    localized: "Background sessions are off",
                    comment: "Title on a managed SSH pane blocked because background terminal sessions are disabled"
                ),
                description: String(
                    localized: "Managed SSH requires background terminal sessions.",
                    comment: "Explanation on a managed SSH pane blocked because background terminal sessions are disabled"
                ),
                buttonLabel: String(
                    localized: "Enable and reconnect to \(liveTarget.host)",
                    comment: "Button that enables background terminal sessions and reconnects a managed SSH pane"
                ),
                buttonEnabled: true
            )
        }

        let title = connectionTitle(isReconnecting: isReconnecting, isRemoteOwned: isRemoteOwned)
        let description = connectionDescription(
            captured: captured, liveTarget: liveTarget, isRemoteOwned: isRemoteOwned, isReconnecting: isReconnecting)
        guard buttonEnabled else {
            let reconnectingLabel = String(
                localized: "Reconnecting…",
                comment: "Disabled button label shown on the remote-disconnected overlay while a manual reconnect is in flight"
            )
            return Self(title: title, description: description, buttonLabel: reconnectingLabel, buttonEnabled: false)
        }

        let buttonLabel = reconnectButtonLabel(liveTarget: liveTarget)
        return Self(title: title, description: description, buttonLabel: buttonLabel, buttonEnabled: true)
    }
}
