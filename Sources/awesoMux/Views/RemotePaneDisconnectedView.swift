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

/// Opaque overlay shown over a remote pane whose bridge died. Gated
/// by the caller on `pane.remoteReconnect != nil` alone; this view only picks
/// the three-way content once shown. Borrows `RuntimeUnavailableView`'s shape
/// (ContentUnavailableView + prominent button + announce-once-on-appear) but
/// is an overlay above the surface region, not a whole-pane replacement.
struct RemotePaneDisconnectedView: View {
    let state: RemoteReconnectState
    let liveTarget: RemoteTarget?
    let isRemoteOwned: Bool
    let runtime: GhosttyRuntime
    let paneID: TerminalPane.ID
    /// Tree-order pane descriptor for a split, computed by the caller (which
    /// has the session); nil in a single-pane session.
    let paneDescriptor: String?

    // Tracks the last disconnected state we announced, so a
    // `.disconnected` -> `.reconnecting` -> `.disconnected` (failed retry)
    // cycle on the SAME host re-announces (state resets to nil while
    // `.reconnecting`), mirroring `RuntimeUnavailableView.lastAnnouncedMessage`.
    @State private var lastAnnouncementID: String?

    // Pass the resolved accent into the button. Reading `Color.aw.accent`
    // inside the representable creates no SwiftUI dependency, so changing
    // the accent in Settings would never trigger `updateNSView`.
    @Environment(\.awAccent) private var accentResolver
    @Environment(AppSettingsStore.self) private var appSettingsStore

    private var capturedTarget: RemoteTarget {
        state.context.target
    }

    private var content: RemotePaneDisconnectedContent {
        .make(
            state: state,
            liveTarget: liveTarget,
            isRemoteOwned: isRemoteOwned,
            backgroundSessionsEnabled: appSettingsStore.terminal.value.commandBridgeEnabled
        )
    }

    private var isDisconnected: Bool {
        if case .disconnected = state { return true }
        return false
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.aw.surface.terminal)

            ScrollView(.vertical) {
                VStack(spacing: 18) {
                    ContentUnavailableView {
                        Label(content.title, systemImage: "wifi.slash")
                    } description: {
                        Text(content.description)
                    }
                    .foregroundStyle(.secondary)

                    RemoteReconnectButton(
                        title: content.buttonLabel,
                        isEnabled: content.buttonEnabled,
                        accent: accentResolver.accent
                    ) {
                        if liveTarget != nil, !isRemoteOwned,
                            !appSettingsStore.terminal.value.commandBridgeEnabled
                        {
                            appSettingsStore.terminal.update { $0.commandBridgeEnabled = true }
                            guard appSettingsStore.terminal.value.commandBridgeEnabled else {
                                TerminalAccessibilityAnnouncer.announceSettingsError(settingsErrorMessage)
                                return
                            }
                        }
                        runtime.reconnectRemotePane(in: paneID)
                    }
                    .frame(height: 30)
                    .fixedSize()
                    .layoutPriority(1)

                    if isDisconnected, let diagnostic = state.context.diagnosticText {
                        RemoteReconnectButton(
                            title: String(
                                localized: "Copy Output", comment: "Copies the bounded visible terminal output from a failed remote attach"),
                            isEnabled: true, accent: accentResolver.accent,
                            symbolName: "doc.on.doc", prominent: false, allowsKeyboardFocus: true
                        ) {
                            NSPasteboard.general.clearContents()
                            guard NSPasteboard.general.setString(diagnostic, forType: .string) else {
                                TerminalAccessibilityAnnouncer.announce(
                                    String(
                                        localized: "Could not copy the terminal output.",
                                        comment: "VoiceOver announcement when copying captured remote failure output to the clipboard fails"
                                    )
                                )
                                return
                            }
                        }
                        .frame(height: 30)
                        .fixedSize()
                        .layoutPriority(1)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(
                                String(
                                    localized: "Last Visible Terminal Output",
                                    comment: "Caption for best-effort screen output captured before a failed remote pane was disposed")
                            )
                            .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: diagnostic)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let settingsErrorMessage {
                        Text(settingsErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(32)
                .frame(maxWidth: .infinity)
            }
        }
        // `.contain` (not `.combine`) so the button stays independently
        // keyboard/VoiceOver reachable — only the container itself gets the
        // extra descriptive label below (§5: the button must stay reachable).
        .accessibilityElement(children: .contain)
        .accessibilityLabel(containerAccessibilityLabel)
        .task(id: announcementStateID) {
            announceDisconnectedIfNeeded()
        }
    }

    private var containerAccessibilityLabel: String {
        if needsBackgroundSessions {
            return String(
                localized: "Remote pane disconnected from \(capturedTarget.host). Background sessions are off.",
                comment: "Accessibility label for a managed SSH pane blocked because background terminal sessions are disabled"
            )
        }
        if isDisconnected {
            if isRemoteOwned {
                let failure = String(
                    localized: "Session on \(capturedTarget.host) unavailable.",
                    comment: "Accessibility label for a remote-owned pane whose session could not be reached"
                )
                let guidance = String(
                    localized: "Check that the host is reachable and has awesoMux, amx, or zmx installed.",
                    comment: "Accessibility guidance after a remote-owned session fails"
                )
                return failure + " " + guidance
            }
            let failure = String(
                localized: "SSH connection to \(capturedTarget.host) failed.",
                comment: "Accessibility label for a remote pane whose SSH connection failed"
            )
            let guidance = String(
                localized: "Check that the hostname or SSH config alias exists and is reachable.",
                comment: "Accessibility guidance after a remote pane's SSH connection fails"
            )
            return failure + " " + guidance
        }
        return String(
            localized: "Remote pane reconnecting to \(capturedTarget.host)",
            comment: "Accessibility label for the overlay container while a remote pane's manual reconnect is in flight"
        )
    }

    private var needsBackgroundSessions: Bool {
        isDisconnected
            && !isRemoteOwned
            && liveTarget != nil
            && !appSettingsStore.terminal.value.commandBridgeEnabled
    }

    private var settingsErrorMessage: String? {
        needsBackgroundSessions ? appSettingsStore.latestError?.displayText : nil
    }

    /// `isRemoteOwned` is read live off the pane's plan, exactly as volatile as
    /// `liveTarget` across a retarget-while-latched — so leaving it out of the
    /// key lets a diagnosis flip go unspoken while every other input is equal.
    private var announcementStateID: String {
        "\(capturedTarget.host)\u{0}\(isDisconnected)\u{0}\(needsBackgroundSessions)\u{0}\(isRemoteOwned)"
    }

    private func announceDisconnectedIfNeeded() {
        guard isDisconnected else {
            // `.reconnecting` (or a future non-disconnected case) clears the
            // guard so a subsequent re-latch on the SAME host announces again
            // instead of being silently deduped by stale state.
            lastAnnouncementID = nil
            return
        }

        let host = capturedTarget.host
        guard announcementStateID != lastAnnouncementID else { return }
        lastAnnouncementID = announcementStateID

        TerminalAccessibilityAnnouncer.announceRemoteDisconnected(
            host: host,
            paneDescriptor: paneDescriptor,
            isRemoteOwned: isRemoteOwned,
            backgroundSessionsEnabled: !needsBackgroundSessions
        )
    }
}

/// Reconnect refuses first responder so the sibling terminal can reclaim
/// focus. A SwiftUI button could occupy the responder slot and prevent that
/// handoff. The diagnostic Copy action opts into keyboard traversal.
private struct RemoteReconnectButton: NSViewRepresentable {
    let title: String
    let isEnabled: Bool
    /// Environment-resolved by the parent — an input (unlike the bare
    /// `Color.aw.accent` global) so an accent change re-runs `updateNSView`.
    let accent: AwAccent
    var symbolName: String = "arrow.clockwise"
    var prominent: Bool = true
    var allowsKeyboardFocus: Bool = false
    let action: () -> Void

    /// A non-bordered NSButton hugs its title with no breathing room, so the
    /// accent fill renders as a tight pill around the text. Pad the intrinsic
    /// size so the layer background gets a real button footprint.
    private final class PaddedButton: NSButton {
        override var intrinsicContentSize: NSSize {
            var size = super.intrinsicContentSize
            size.width += 48
            return size
        }
    }

    func makeNSView(context: Context) -> NSButton {
        let button = PaddedButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .noImage
        button.refusesFirstResponder = true
        button.setButtonType(.momentaryChange)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.masksToBounds = true
        button.target = context.coordinator
        button.action = #selector(Coordinator.fire)
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.action = action
        nsView.isEnabled = isEnabled
        nsView.refusesFirstResponder = !allowsKeyboardFocus
        // Prominent (filled) when actionable, muted while disabled/reconnecting.
        let accentColor = Color.aw.accent(accent)
        let accentFill = NSColor(accentColor)
        nsView.layer?.backgroundColor =
            prominent ? (isEnabled ? accentFill.cgColor : accentFill.withAlphaComponent(0.25).cgColor) : NSColor.clear.cgColor
        nsView.attributedTitle = Self.makeTitle(
            title, enabled: isEnabled, accentFill: accentColor, symbolName: symbolName, prominent: prominent)
        nsView.setAccessibilityLabel(title)
        nsView.toolTip = title
    }

    private static func makeTitle(_ text: String, enabled: Bool, accentFill: Color, symbolName: String, prominent: Bool)
        -> NSAttributedString
    {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        // Text on the accent fill picks black/white by the design system's
        // WCAG crossover — the default peach accent is LIGHT, so hardcoded
        // white text fails contrast on it.
        let onAccent: NSColor = Color.aw.backgroundIsDark(accentFill) ? .white : .black
        let color: NSColor = enabled ? (prominent ? onAccent : .labelColor) : .secondaryLabelColor
        let result = NSMutableAttributedString()

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        if let glyph = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        {
            let attachment = NSTextAttachment()
            attachment.image = glyph
            attachment.bounds = CGRect(
                x: 0,
                y: (font.capHeight - glyph.size.height) / 2,
                width: glyph.size.width,
                height: glyph.size.height
            )
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: "  "))
        }

        result.append(NSAttributedString(string: text))

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        result.addAttributes(
            [.foregroundColor: color, .font: font, .paragraphStyle: paragraph],
            range: NSRange(location: 0, length: result.length)
        )
        return result
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
}
