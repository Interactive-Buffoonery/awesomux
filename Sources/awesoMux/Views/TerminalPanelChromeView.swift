import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

/// Unified chrome for both terminal-panel modes. The header and footer adapt to
/// `mode`: companion shows minimize + close and a promote/⌘W footer; floating
/// shows a folder + subtitle and an esc/⌘W/⌘⏎ footer. Both host `TerminalPaneView`
/// and fill the resizable window.
@MainActor
struct TerminalPanelChromeView: View {
    let mode: TerminalPanelMode
    let sessionStore: SessionStore
    let ghosttyRuntime: GhosttyRuntime
    let appSettingsStore: AppSettingsStore
    let focusState: FloatingPanelFocusState
    let parentWorkspaceTitle: String?  // floating mode only
    let onMinimize: () -> Void  // companion
    let onClose: () -> Void  // companion
    let onDismiss: () -> Void  // floating
    let onMakeWorkspace: () -> Void

    @State private var documentTabActions = DocumentComposeTabActionHandler()
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        // Promotion compression is floating-only; companion never leaves
        // `.idle`, so this is a no-op there.
        .scaleEffect(focusState.promotionPhase == .compressing ? 0.96 : 1)
        .opacity(focusState.promotionPhase == .compressing ? 0.6 : 1)
        .frame(minWidth: mode.minimumSize.width, minHeight: mode.minimumSize.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity)  // fill the resizable window in both modes
        .background(panelBackground)
        .clipShape(panelShape)
        .overlay {
            panelShape
                .stroke(strokeColor, lineWidth: focusState.isKeyWindow ? 1 : 0.5)
                .allowsHitTesting(false)
        }
        .environment(appSettingsStore)
        .environment(documentTabActions)
        .appearanceBridge(appSettingsStore)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        if mode.hasCornerTab {
            companionHeader(session: sessionStore.selectedSession)
        } else {
            floatingHeader
        }
    }

    private func companionHeader(session: TerminalSession?) -> some View {
        let directoryText =
            session?.workingDirectory
            ?? String(
                localized: "Terminal unavailable",
                comment: "Fallback header shown when the Terminal Companion store has no selected session."
            )

        return HStack(spacing: 10) {
            Text(directoryText)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text3)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            PopUpTerminalMinimizeButton(action: onMinimize)
            FloatingPanelCloseButton(
                accessibilityLabel: String(
                    localized: "Close Terminal Companion",
                    comment: "Accessibility label for the Terminal Companion close button."
                ),
                action: onClose
            )
        }
        .foregroundStyle(Color.awesoMux.text)
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Color.awesoMux.surface.chrome2.opacity(0.72))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.awesoMux.border2).frame(height: 0.5)
        }
    }

    private var floatingHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(folderName)
                    .awFont(AwFont.Interface.title)
                    .foregroundStyle(Color.awesoMux.text)
                    .lineLimit(1)

                Text(headerSubtitle)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .background(Color.awesoMux.surface.chrome2.opacity(0.50))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.awesoMux.border2)
                .frame(height: 0.5)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if mode.hasCornerTab {
            if let session = sessionStore.selectedSession {
                TerminalPaneView(
                    session: session,
                    sessionStore: sessionStore,
                    ghosttyRuntime: ghosttyRuntime,
                    // The panel header draws its own bottom hairline; a tab-edge
                    // line here would double it (#82).
                    abutsWindowTop: false
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.awesoMux.surface.terminal)
                companionFooter(session: session)
            } else {
                unavailablePlaceholder
            }
        } else {
            TerminalPaneView(
                session: floatingSession,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                abutsWindowTop: false
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.awesoMux.surface.terminal)
            floatingFooter
        }
    }

    private func companionFooter(session: TerminalSession) -> some View {
        let status = session.effectiveChromeState.awState

        return HStack(spacing: 10) {
            StatusDot(status)
            Text(status.label)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text2)
            Spacer(minLength: 8)
            PopUpTerminalPromoteButton(action: onMakeWorkspace)
            minimizeHint
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Color.awesoMux.surface.chrome2.opacity(0.82))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.awesoMux.border2).frame(height: 0.5)
        }
    }

    private var floatingFooter: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 12)

            FloatingHintChip(
                kbd: "esc",
                label: focusState.discardConfirmationPending ? "again to discard" : "dismiss",
                isPrimary: true
            )
            FloatingHintChip(kbd: "⌘W", label: "hide", isPrimary: false)
            FloatingHintChip(kbd: "⌘⏎", label: "promote", isPrimary: false)
        }
        .padding(.horizontal, AwSpacing.panelPadding)
        .frame(height: 48)
        .background(Color.awesoMux.surface.chrome2.opacity(0.70))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.awesoMux.border2)
                .frame(height: 0.5)
        }
    }

    private var unavailablePlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 18, weight: .medium))
            Text("Terminal session unavailable", comment: "Placeholder title in the Terminal Companion when no session exists.")
                .awFont(AwFont.Interface.body)
            Text(
                "Close and reopen Terminal Companion to start a new session.",
                comment: "Placeholder guidance in the Terminal Companion when no session exists."
            )
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text3)
        }
        .foregroundStyle(Color.awesoMux.text2)
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.awesoMux.surface.terminal)
        .accessibilityElement(children: .combine)
    }

    private var minimizeHint: some View {
        HStack(spacing: 5) {
            KBD("⌘W")
            Text("minimize", comment: "Footer pill label for the Terminal Companion minimize shortcut hint.")
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.awesoMux.text3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            String(
                localized: "Command W minimizes the Terminal Companion",
                comment: "Accessibility label for the Terminal Companion minimize shortcut hint."
            ))
    }
}
