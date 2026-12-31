import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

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

    // Pass the resolved accent into the button. Reading `Color.awesoMux.accent`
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
                .fill(Color.awesoMux.surface.terminal)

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
    /// `Color.awesoMux.accent` global) so an accent change re-runs `updateNSView`.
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
        let accentColor = Color.awesoMux.accent(accent)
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
        let onAccent: NSColor = Color.awesoMux.backgroundIsDark(accentFill) ? .white : .black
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
