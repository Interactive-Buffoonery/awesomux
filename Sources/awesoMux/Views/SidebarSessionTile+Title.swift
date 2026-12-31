import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension SidebarSessionTile {
    /// Title text — rendered as a highlighted AttributedString when the title
    /// was the matched haystack, plain Text otherwise. Base color is baked
    /// into the AttributedString so search-match emphasis keeps an accessible
    /// foreground instead of falling back to a lower-contrast accent token.
    /// Keep in lockstep with `accessibilityTitleOverride` below — the two must
    /// take the SAME branch, or VoiceOver names a workspace differently from the
    /// text on screen.
    var titleText: Text {
        if let match, match.field == .title, let matchedTitle = match.matchedTitle {
            // The MATCH'S OWN scored string: `match.ranges` are `String.Index`es
            // into it, `highlighted` asserts when a range doesn't map into the
            // string it's given, and BOTH the struct title and the coarse
            // mirror can be different strings by the time this renders —
            // provenance must win over freshness for the two to stay in
            // agreement (issue #327).
            Text(
                highlighted(
                    matchedTitle,
                    ranges: match.ranges,
                    base: Color.awesoMux.text
                )
            )
        } else {
            Text(liveTitles.workspaceTitle(for: session))
                .foregroundStyle(Color.awesoMux.text)
        }
    }

    /// The title the row's accessibility label must speak, branching exactly as
    /// `titleText` renders.
    ///
    /// The match's scored string on the search-match branch — the same string
    /// the highlighted text draws.
    ///
    /// `internal` so the branch pairing is testable: `titleText` returns a `Text`,
    /// whose string is not readable back, so this is the only side of the pair a
    /// test can pin.
    var accessibilityTitleOverride: String? {
        if let match, match.field == .title {
            return match.matchedTitle
        }
        return liveTitles.workspace
    }
}

// MARK: - Equatable render key
extension SidebarSessionTile: Equatable {
    // Keep the accessibility node stable across unrelated updates. Include
    // values captured by actions and settings that can stall behind .equatable()
    // on macOS 15, such as tintedHighContrast (#428).
    nonisolated static func == (lhs: SidebarSessionTile, rhs: SidebarSessionTile) -> Bool {
        guard
            lhs.session.id == rhs.session.id,
            lhs.renderedTitle == rhs.renderedTitle,
            lhs.session.emoji == rhs.session.emoji,
            lhs.session.sidebarLocation == rhs.session.sidebarLocation,
            lhs.session.notificationsMuted == rhs.session.notificationsMuted,
            // New Workspace Here captures the session directory, which can
            // change independently of the active pane.
            lhs.session.workingDirectory == rhs.session.workingDirectory,
            lhs.session.activePaneID == rhs.session.activePaneID,
            lhs.session.layout.visiblePaneIDs == rhs.session.layout.visiblePaneIDs,
            lhs.match == rhs.match,
            // The accent determines both tint colors.
            lhs.tint.accent == rhs.tint.accent,
            lhs.isActive == rhs.isActive,
            lhs.displayMode == rhs.displayMode,
            lhs.isKeyboardFocused == rhs.isKeyboardFocused,
            lhs.showsSearchFocusCue == rhs.showsSearchFocusCue,
            lhs.jumpIndex == rhs.jumpIndex,
            lhs.hasBackgroundedFloatingWork == rhs.hasBackgroundedFloatingWork,
            lhs.isPromotedInsertion == rhs.isPromotedInsertion,
            lhs.isPromotionPulseActive == rhs.isPromotionPulseActive,
            lhs.isFiltering == rhs.isFiltering,
            lhs.duplicateDisambiguation == rhs.duplicateDisambiguation,
            lhs.indexInGroup == rhs.indexInGroup,
            lhs.sessionCountInGroup == rhs.sessionCountInGroup,
            sameGroup(lhs.previousNeighborGroup, rhs.previousNeighborGroup),
            sameGroup(lhs.nextNeighborGroup, rhs.nextNeighborGroup),
            lhs.otherGroups.elementsEqual(rhs.otherGroups, by: sameGroup),
            lhs.verticalPadding == rhs.verticalPadding,
            lhs.tintedHighContrast == rhs.tintedHighContrast,
            lhs.alwaysShowJumpNumbers == rhs.alwaysShowJumpNumbers,
            lhs.canMarkSeen == rhs.canMarkSeen,
            lhs.canMakeWorkspaceManaged == rhs.canMakeWorkspaceManaged,
            lhs.canReorderWithinGroup == rhs.canReorderWithinGroup,
            lhs.isPinned == rhs.isPinned,
            lhs.originGroupPhrase == rhs.originGroupPhrase,
            lhs.isKeyboardNavigatingValue == rhs.isKeyboardNavigatingValue
        else { return false }

        // Pane order breaks ties in the agent rollup. Pane equality itself
        // omits shell activity, so compare the chrome each pane contributes.
        return lhs.session.panes.elementsEqual(rhs.session.panes) { left, right in
            left.id == right.id
                && left.effectiveChromeState == right.effectiveChromeState
                && left.agentKind == right.agentKind
                && left.unreadNotificationCount == right.unreadNotificationCount
                && left.attentionReason == right.attentionReason
                && left.progressReport == right.progressReport
                && lhs.liveTitles.paneTitle(for: left) == rhs.liveTitles.paneTitle(for: right)
                && left.remotePresentationHost == right.remotePresentationHost
                && left.workingDirectory == right.workingDirectory
        }
    }

    nonisolated private static func sameGroup(_ lhs: SessionGroup?, _ rhs: SessionGroup?) -> Bool {
        lhs?.id == rhs?.id && lhs?.name == rhs?.name
    }

    // Search highlights index the scored title even if a newer live title exists.
    nonisolated private var renderedTitle: String {
        match?.matchedTitle ?? liveTitles.workspaceTitle(for: session)
    }
}

struct SidebarCloseButton: View {
    // The close affordance stays at full strength regardless of hover so it's
    // discoverable to keyboard and VoiceOver users, not just on pointer hover
    // (INT-8). Do not reintroduce a hover-gated opacity here.
    let onClose: () -> Void

    var body: some View {
        Button(role: .destructive) {
            onClose()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                // The label frame is the Button's pointer target. Padding
                // outside the Button does not extend that hit shape.
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.awesoMux.text)
        .accessibilityLabel("Close Workspace")
        .help("Close Workspace")
    }
}

struct NotificationBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(Color.awesoMux.status.onLoud)
            .background(Color.awesoMux.status.needs, in: Capsule())
            .accessibilityHidden(true)
    }
}
