import AwesoMuxConfig
import AwesoMuxCore
import AppKit
import DesignSystem
import SwiftUI

enum EmptyWorkspaceMode: Equatable {
    case firstLaunch
    case noSelection
    case recovered

    /// Split out of `SessionDetailView` so it is reachable from a test: this
    /// is where a user lands after closing their last workspace group, and
    /// that being a designed empty state rather than a blank pane is the whole
    /// reason closing the last group is allowed.
    ///
    /// A truly empty tree is a genuine cold launch / all-closed state; a
    /// non-empty tree with no selection is a returning user between
    /// workspaces, so don't greet them as new.
    static func resolve(hasRecoveryWarning: Bool, hasAnyGroup: Bool) -> EmptyWorkspaceMode {
        if hasRecoveryWarning { return .recovered }
        return hasAnyGroup ? .noSelection : .firstLaunch
    }
}

/// Empty-state body copy in two renderings, matching the setup wizard's beats:
/// `visible` carries the glyph chord, `spoken` carries the spelled-out one for
/// VoiceOver. Both interpolate the *resolved* binding — a literal chord here
/// would keep teaching the old key after a rebind.
enum EmptyWorkspaceCopy {
    typealias Body = (visible: String, spoken: String)

    static func body(mode: EmptyWorkspaceMode, canReopen: Bool, newWorkspace: KeyBinding) -> Body {
        switch mode {
        case .recovered:
            return (
                visible: String(
                    localized:
                        "We found a problem with your saved session and set it aside safely. Create a workspace with \(newWorkspace.displaySymbol) to start fresh.",
                    comment:
                        "Recovery explanation shown after an invalid saved session was quarantined. Argument is the New Workspace keyboard shortcut as symbols, e.g. ⌘N."
                ),
                spoken: String(
                    localized:
                        "We found a problem with your saved session and set it aside safely. Create a workspace with \(newWorkspace.spokenForm) to start fresh.",
                    comment:
                        "Spoken form of the recovery explanation. Argument is the New Workspace shortcut spelled out, e.g. Command N."
                )
            )
        case .firstLaunch, .noSelection:
            // Reopen is offered as a button, not a shortcut, so the copy only
            // names the New Workspace chord to match the actual bound keys.
            if canReopen {
                return (
                    visible: String(
                        localized:
                            "Create a workspace with \(newWorkspace.displaySymbol), or reopen the last one you closed.",
                        comment:
                            "Empty-state guidance when a recently closed workspace can be reopened. Argument is the New Workspace keyboard shortcut as symbols, e.g. ⌘N."
                    ),
                    spoken: String(
                        localized:
                            "Create a workspace with \(newWorkspace.spokenForm), or reopen the last one you closed.",
                        comment:
                            "Spoken form of the empty-state guidance with reopen offered. Argument is the New Workspace shortcut spelled out, e.g. Command N."
                    )
                )
            }
            return (
                visible: String(
                    localized:
                        "Create a workspace with \(newWorkspace.displaySymbol).",
                    comment:
                        "Empty-state guidance when no recently closed workspace can be reopened. Argument is the New Workspace keyboard shortcut as symbols, e.g. ⌘N."
                ),
                spoken: String(
                    localized:
                        "Create a workspace with \(newWorkspace.spokenForm).",
                    comment:
                        "Spoken form of the empty-state guidance with no reopen offered. Argument is the New Workspace shortcut spelled out, e.g. Command N."
                )
            )
        }
    }
}

@MainActor
struct EmptyWorkspaceView: View {
    let mode: EmptyWorkspaceMode
    let onNewWorkspace: () -> Void
    let onOpenRecent: () -> Void
    let canReopenWorkspace: Bool
    let newWorkspace: KeyBinding

    @Environment(\.awAccent) private var accentResolver
    @State private var initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest

    init(
        mode: EmptyWorkspaceMode,
        onNewWorkspace: @escaping () -> Void,
        onOpenRecent: @escaping () -> Void,
        canReopenWorkspace: Bool,
        newWorkspace: KeyBinding,
        initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest =
            EmptyWorkspaceInitialFocusRequest()
    ) {
        self.mode = mode
        self.onNewWorkspace = onNewWorkspace
        self.onOpenRecent = onOpenRecent
        self.canReopenWorkspace = canReopenWorkspace
        self.newWorkspace = newWorkspace
        _initialAccessibilityFocusRequest = State(
            initialValue: initialAccessibilityFocusRequest)
    }

    private var heading: LocalizedStringResource {
        switch mode {
        case .firstLaunch:
            return LocalizedStringResource(
                "welcome to awesoMux",
                comment: "Heading shown when the app has no workspaces on first launch."
            )
        case .noSelection:
            return LocalizedStringResource(
                "no workspace selected",
                comment: "Heading shown when workspaces exist but none is selected."
            )
        case .recovered:
            return LocalizedStringResource(
                "session set aside safely",
                comment: "Heading shown after an invalid saved session was quarantined."
            )
        }
    }

    private var bodyCopy: EmptyWorkspaceCopy.Body {
        EmptyWorkspaceCopy.body(mode: mode, canReopen: canReopenWorkspace, newWorkspace: newWorkspace)
    }

    var body: some View {
        let accentColor = Color.awesoMux.accent(accentResolver.accent)

        VStack(alignment: .leading, spacing: 16) {
            // Decorative — the heading below carries the product name, so hide
            // this from VoiceOver to avoid announcing "awesoMux" twice.
            Brandmark(size: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text(heading)
                    .awFont(AwFont.Mono.kicker)
                    .tracking(1.2)
                    .textCase(.uppercase)
                    .foregroundStyle(accentColor)
                    .accessibilityAddTraits(.isHeader)

                Text(bodyCopy.visible)
                    .awFont(AwFont.Interface.body)
                    .foregroundStyle(Color.awesoMux.text3)
                    .accessibilityLabel(bodyCopy.spoken)
            }

            // ViewThatFits drops to a vertical stack at large Dynamic Type or
            // narrow widths, so neither button gets clipped past the 460pt cap.
            ViewThatFits(in: .horizontal) {
                actionButtons(axis: .horizontal)
                actionButtons(axis: .vertical)
            }
        }
        .padding(32)
        .frame(maxWidth: 460, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Let the real children (heading, body, buttons) carry the spoken copy
        // rather than a container label/hint that can diverge from what's on
        // screen and be swallowed under `.contain`.
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func actionButtons(axis: Axis) -> some View {
        let primary = Button {
            onNewWorkspace()
        } label: {
            Label("New Workspace", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .help("Create a new workspace")
        // SwiftUI's `.focusable()` produces a private, unlabelled KeyViewProxy
        // while its accessibility identifier lives on a separate virtual node.
        // The AppKit overlay gives the same visible button one stable keyboard
        // and VoiceOver identity without intercepting pointer input.
        .focusable(false)
        .accessibilityHidden(true)
        .overlay {
            EmptyWorkspacePrimaryActionFocusTarget(
                initialAccessibilityFocusRequest: initialAccessibilityFocusRequest,
                onActivate: onNewWorkspace
            )
            // ViewThatFits owns two alternate placements. Keep their AppKit
            // targets distinct while the shared request owns the one-shot.
            .id(axis)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }

        // Hide (not disable) the reopen button when there's nothing to reopen:
        // a dimmed control's disabled-reason hint is unreliable under VoiceOver,
        // and the body copy already adapts to whether reopen is offered.
        switch axis {
        case .horizontal:
            HStack(spacing: 10) {
                primary
                if canReopenWorkspace { reopenButton }
            }
        case .vertical:
            VStack(alignment: .leading, spacing: 10) {
                primary
                if canReopenWorkspace { reopenButton }
            }
        }
    }

    private var reopenButton: some View {
        Button {
            onOpenRecent()
        } label: {
            Label("Reopen Closed Workspace", systemImage: "arrow.uturn.backward")
        }
        .buttonStyle(.bordered)
        .help("Reopen the most recently closed workspace (kept for 24 hours)")
    }
}

extension Notification.Name {
    /// Posted when the welcome tour hides. The empty state's one-shot VoiceOver
    /// focus request is suppressed while the tour is up, and the retry
    /// observers below all watch the main window — none of which fires when the
    /// tour is closed from behind another key window (Settings, opened by the
    /// tour's own beat-three button). This makes the restore explicit rather
    /// than dependent on an incidental AppKit key transition.
    static let awEmptyWorkspaceRestoreInitialFocus =
        Notification.Name("aw.emptyWorkspace.initialFocusShouldRestore")
}
