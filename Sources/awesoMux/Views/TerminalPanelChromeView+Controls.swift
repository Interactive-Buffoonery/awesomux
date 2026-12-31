import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension TerminalPanelChromeView {

    // MARK: - Shared chrome

    var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: PopUpTerminalLayout.cornerRadius)
    }

    @ViewBuilder
    var panelBackground: some View {
        if reduceTransparency {
            Color.awesoMux.surface.chrome
        } else {
            PopUpTerminalPanelGradient()
        }
    }

    var strokeColor: Color {
        focusState.isKeyWindow ? Color.awesoMux.border2 : Color.awesoMux.border
    }

    // MARK: - Accessibility

    var accessibilityLabel: String {
        if mode.hasCornerTab {
            return companionAccessibilityLabel(for: sessionStore.selectedSession)
        }
        return floatingAccessibilityLabel
    }

    var accessibilityHint: String {
        if mode.hasCornerTab {
            return String(
                localized: "Press Command-W or use Minimize to minimize. Use Close to end the terminal.",
                comment: "Accessibility hint on the expanded Terminal Companion window."
            )
        }
        return floatingAccessibilityHint
    }

    private func companionAccessibilityLabel(for session: TerminalSession?) -> String {
        guard let session else {
            return String(
                localized: "Terminal Companion unavailable",
                comment: "Accessibility label when the Terminal Companion store has no selected session."
            )
        }
        return String(
            localized: "Terminal Companion, \(session.workingDirectory), \(session.effectiveChromeState.awState.label)",
            comment: "Accessibility label containing the Terminal Companion directory and status."
        )
    }

    private var floatingAccessibilityLabel: String {
        if let parentWorkspaceTitle, !parentWorkspaceTitle.isEmpty {
            return "Floating terminal panel for \(parentWorkspaceTitle)"
        }
        return "Floating terminal panel"
    }

    private var floatingAccessibilityHint: String {
        if focusState.discardConfirmationPending {
            return
                "Running work is active. Press Escape again to discard, Command-W to hide, or Command-Return to promote into the workspace."
        }
        return "Press Escape to dismiss, Command-W to hide, or Command-Return to promote into the workspace."
    }

    // MARK: - Floating content helpers

    var headerSubtitle: String {
        if let parentWorkspaceTitle, !parentWorkspaceTitle.isEmpty {
            return parentWorkspaceTitle
        }
        return "ephemeral shell"
    }

    var floatingSession: TerminalSession {
        guard let session = sessionStore.selectedSession else {
            return TerminalSession(
                title: "floating panel",
                // Canonical home, matching ingest-canonicalized working
                // directories — a raw home here would dodge the display layer's
                // home-prefix strip under a symlinked home (INT-498).
                workingDirectory: WorkingDirectoryValidator.canonicalHomeDirectory,
                agentKind: .shell,
                agentState: AgentKind.shell.initialSessionState
            )
        }

        return session
    }

    var folderName: String {
        let directory = floatingSession.workingDirectory
        guard directory != "~" else {
            return "~"
        }

        let trimmed = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let lastComponent = trimmed.split(separator: "/").last else {
            return directory
        }

        return String(lastComponent)
    }
}

/// Children of the panel view so the accent read happens below
/// `.appearanceBridge` — an `@Environment(\.awAccent)` on the top-level view
/// resolves at the hosting root, which would pin the default resolver for the
/// window's lifetime.
private struct PopUpTerminalPanelGradient: View {
    @Environment(\.awAccent) private var accentResolver

    var body: some View {
        ZStack {
            Color.awesoMux.surface.chrome.opacity(0.96)
            LinearGradient(
                colors: [
                    Color.awesoMux.accent(accentResolver.accent).opacity(0.10),
                    .clear,
                    Color.awesoMux.teal.opacity(0.06),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

/// The matched sibling of `FloatingPanelCloseButton`: identical geometry and
/// idle color, distinguished only by hue on highlight — yellow rather than the
/// destructive red (#371).
struct PopUpTerminalMinimizeButton: View {
    /// `tintBorder(.yellow)` rather than `Color.awesoMux.yellow`: the stock Latte
    /// yellow `#df8e1d` reads 1.9:1 on this header and misses WCAG 1.4.11's
    /// 3:1 floor. This hardened `#835100` clears it at ~4.9:1 measured against
    /// the *composited* companion header (chrome2 @0.72 over the panel
    /// gradient), not the opaque `surface0` it was originally derived for.
    /// `status.needs` also clears the floor but its Latte `#ad4001` is
    /// orange-red — too near close's red to keep the pair distinguishable.
    static let highlightColor = Color.awesoMux.tintBorder(.yellow)

    let action: () -> Void

    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private var isHighlighted: Bool {
        isHovered || isFocused
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isHighlighted ? Self.highlightColor : Color.awesoMux.text3)
        .background(
            Circle()
                .fill(isHighlighted ? Self.highlightColor.opacity(0.14) : Color.clear)
        )
        .awPanelFocusRing(Circle(), color: Self.highlightColor, isFocused: $isFocused)
        .onHover { isHovered = $0 }
        .help(
            String(
                localized: "Minimize Terminal Companion",
                comment: "Tooltip on the Terminal Companion minimize button."
            )
        )
        .accessibilityLabel(
            String(
                localized: "Minimize Terminal Companion",
                comment: "Accessibility label for the Terminal Companion minimize button."
            ))
    }
}

struct PopUpTerminalPromoteButton: View {
    let action: () -> Void

    @Environment(\.awAccent) private var accentResolver
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                KBD("⌘⏎")
                Text("promote", comment: "Footer pill label for promoting the Terminal Companion to a workspace.")
            }
            .awFont(AwFont.Mono.pill)
            .foregroundStyle(Color.awesoMux.text3)
        }
        .buttonStyle(.plain)
        .awPanelFocusRing(
            Capsule(),
            color: Color.awesoMux.accent(accentResolver.accent),
            isFocused: $isFocused,
            inset: -3
        )
        .accessibilityLabel(
            String(
                localized: "Promote to workspace, Command Return",
                comment: "Accessibility label for the Terminal Companion promote button; action first, shortcut second."
            ))
    }
}

struct FloatingHintChip: View {
    let kbd: String
    let label: String
    let isPrimary: Bool

    @Environment(\.awAccent) private var accentResolver

    var body: some View {
        HStack(spacing: 6) {
            KBD(kbd)
                .opacity(isPrimary ? 1 : 0.82)

            Text(label)
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(isPrimary ? Color.awesoMux.accent(accentResolver.accent) : Color.awesoMux.text3)
        }
        .accessibilityElement(children: .combine)
    }
}
