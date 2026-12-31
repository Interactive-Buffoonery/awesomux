import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

enum SidebarVisibilitySource: Equatable {
    case pointer
    case explicit
}

enum SidebarOverlayTransitionPolicy {
    static func resolve(source: SidebarVisibilitySource) -> SidebarOverlayTransition {
        switch source {
        case .pointer: .hover
        case .explicit: .immediate
        }
    }
}

enum SidebarEdgeTabTransitionPolicy {
    static func shouldAnimate(
        source: SidebarVisibilitySource,
        reduceMotion: Bool
    ) -> Bool {
        source == .pointer && !reduceMotion
    }
}

enum SidebarHiddenWidthTogglePolicy {
    static func currentWidth(
        committedWidth: CGFloat,
        liveWidth: CGFloat,
        isTemporarilyRevealed: Bool
    ) -> CGFloat {
        isTemporarilyRevealed ? liveWidth : committedWidth
    }

    static func targetWidth(
        currentWidth: CGFloat,
        lastNonCollapsedWidth: CGFloat
    ) -> CGFloat {
        SidebarWidthPolicy.toggleWidth(
            currentWidth: currentWidth,
            lastNonCollapsedWidth: lastNonCollapsedWidth
        )
    }
}

enum SidebarPeekCardAlignmentPolicy {
    static func resolve(peekDirection: SidebarPeekDirection) -> Alignment {
        peekDirection == .right ? .leading : .trailing
    }
}

struct ContentView: View {
    static let minimumWindowWidth: CGFloat = 720
    static let minimumWindowHeight: CGFloat = 640
    /// Seed size for a fresh window (no autosaved frame). Must stay >= the
    /// minimum above; `WindowFrameClampPolicyTests.defaultSizeNotBelowMinimum`
    /// enforces that so a future edit can't drop it below the floor.
    static let defaultWindowWidth: CGFloat = 1280
    static let defaultWindowHeight: CGFloat = 820
    /// Minimum width the terminal pane keeps; bounds the sidebar's dynamic max
    /// (`windowWidth − this`). Must stay below `minimumWindowWidth − collapsedWidth`.
    static let terminalMinimumWidth: CGFloat = 480

    @Bindable var sessionStore: SessionStore
    let primaryPaneTree: PrimaryPaneTree
    @Bindable var ghosttyRuntime: GhosttyRuntime
    @Bindable var floatingPanelController: TerminalPanelController
    let onCloseWorkspace: (TerminalSession) -> Void
    let onClearWorkspace: (TerminalSession) -> Void
    let onCloseWorkspaceGroup: (SessionGroup) -> Void
    let onRenameWorkspace: (TerminalSession) -> Void
    let onSetWorkspaceEmoji: (TerminalSession) -> Void
    let onRemoveWorkspaceEmoji: (TerminalSession) -> Void
    let onRenameWorkspaceGroup: (SessionGroup) -> Void
    let onNewWorkspaceGroup: () -> Void
    let onConnectViaSSH: (SessionGroup) -> Void
    let canMakeWorkspaceManaged: (TerminalSession) -> Bool
    let onMakeWorkspaceManaged: (TerminalSession) -> Void
    let onManagedSSHWorkspaceOffer: (TerminalSession.ID, TerminalPane.ID) -> Void
    let onManageSSHConnection: (TerminalSession.ID, TerminalPane.ID) -> Void
    let onReopenClosedWorkspace: () -> Void
    let hasRecoveryWarning: Bool
    let recoveryReplacementIndicatorState: RecoveryReplacementIndicatorState
    let onReviewRecoveryWarning: () -> Void
    let hasSessionSaveFailure: Bool
    let hasBlockingRecoveryWarning: Bool
    let onRetrySessionSave: () -> Void
    let onOpenQuickSettings: () -> Void
    let onOpenAgentSettings: () -> Void
    let onShowWelcomeTour: () -> Void
    let onToggleCommandPalette: () -> Void
    let onOpenSelectedWorkspaceInIDE: () -> Void
    let onOpenSelectedWorkspaceInIDEWithApp: (URL, InstalledIDE) -> Void
    let onTerminalFooterHeightChange: (CGFloat) -> Void
    let onFocusAgentPane: (TerminalSession.ID, UUID) -> Void
    let onFocusActiveTerminal: (SidebarFocusHandoffRequest) -> SidebarFocusHandoffOutcome?
    let sidebarPresentationCommandMailbox: SidebarPresentationCommandMailbox
    let sidebarWidthToggleRequestID: UUID?
    let onSidebarPresentationCommandAcknowledged: (UUID) -> Void
    let onSidebarPersistentVisibilityChange: (Bool) -> Void

    @State var sidebarWidth = SidebarWidthPreferenceStore().width()
    @State var lastNonCollapsedSidebarWidth =
        SidebarWidthPreferenceStore().lastNonCollapsedWidth()
    /// Live width published by the native divider; read only by the sidebar
    /// pane (not ContentView's body) so a drag re-renders just that pane. The
    /// titlebar tracks drags through `hostPresentation` instead (#77).
    @State var sidebarLiveWidth = SidebarLiveWidth(value: SidebarWidthPreferenceStore().width())
    @State var splitProxy = SidebarSplitProxy()
    @State var deliveredSidebarFocusRequestID: UUID?
    @State var hostPresentation = SidebarHostPresentationState()
    @State var sidebarPresentation = SidebarPresentationModel()
    @State var appliedSidebarPosition: AppearanceConfig.SidebarPosition = .left
    /// Collapsed-rail hover peek card, hoisted above the split (INT-533/535).
    /// The sidebar tile (inside the rail pane, which clips to its bounds)
    /// publishes which session is peeked and where; the card draws here, over
    /// the terminal. See `SidebarPeekModel`.
    @State var peekModel = SidebarPeekModel()
    /// This view's own hosting window, captured via `WindowAccessor` rather
    /// than read from `NSApp.keyWindow` at execution time — a recovery
    /// alert, the command palette, or Settings can be key by the time the
    /// deferred initial-focus fix below actually runs, and clearing THEIR
    /// first responder instead of ours is the wrong window entirely.
    @State var hostingWindow: NSWindow?
    /// Keeps the initial-empty-launch focus fix pending until this view's
    /// hosting window is actually key. Once it clears focus successfully (or
    /// a session appears), later window activations cannot strip focus the
    /// user deliberately established.
    @State var initialEmptyFocusClearState = InitialEmptyFocusClearState()

    // The split hosts each pane in its own NSHostingController, a fresh SwiftUI
    // environment root — the app-level `.environment(appSettingsStore)` /
    // `.appearanceBridge` do NOT reach it. Re-read the store here and re-apply both
    // to each pane inside the split closures so the panes keep their environment.
    @Environment(AppSettingsStore.self) var appSettingsStore
    @Environment(UpdateController.self) var updateController
    @Environment(AgentPluginSettingsViewModel.self) var agentPlugins
    @Environment(DocumentComposeTabActionHandler.self) var documentTabActions
    // Same re-injection reason as the store above: the branch-changes tab's
    // Refresh button reads both from the environment inside the split.
    @Environment(BranchChangesCoordinator.self) var branchChangesCoordinator
    @Environment(RemoteMarkdownRefreshCoordinator.self) var remoteMarkdownRefreshCoordinator
    @Environment(RemoteMarkdownFetchProgressCoordinator.self)
    var remoteMarkdownFetchProgressCoordinator
    @Environment(\.workspaceTabActions) var workspaceTabActions
    @Environment(\.branchChangesRefresh) var branchChangesRefresh
    @Environment(\.remoteMarkdownRefresh) var remoteMarkdownRefresh
    @Environment(\.controlActiveState) var controlActiveState

    let sidebarWidthPreferenceStore = SidebarWidthPreferenceStore()

    private var liveDocumentGroupIDs: Set<UUID> {
        DocumentRevisionMonitorRegistry.liveGroupIDs(in: sessionStore)
    }

    var body: some View {
        content(sidebarWidth: sidebarWidth)
            .ignoresSafeArea(.container)
            // Live-title channels for the sidebar rows and the workspace
            // titlebar below (issue #311). Resolving a box costs no `groups`
            // dependency, so this injection does not put ContentView back on
            // the per-title-tick invalidation path it was just taken off.
            .liveTitleChannels(from: sessionStore)
            .background(WindowAccessor { hostingWindow = $0 })
            // The always-mounted sweep for document-group revision monitors:
            // a group closed while its session is unmounted has no group view
            // left to release its watchers.
            .onChange(of: liveDocumentGroupIDs) { (_, live: Set<UUID>) in
                DocumentRevisionMonitorRegistry.prune(keeping: live)
            }
            .onAppear {
                WindowOrderDiagnostics.logSidebarPresentation(
                    event: "sidebar-presentation-appeared",
                    userWantsHidden: sidebarPresentation.userWantsHidden,
                    isVisible: sidebarPresentation.isSidebarVisible,
                    proximity: sidebarPresentation.proximityState,
                    source: sidebarPresentation.visibilitySource
                )
                onSidebarPersistentVisibilityChange(sidebarPresentation.userWantsHidden)
                applySidebarPosition(appSettingsStore.appearance.value.sidebarPosition)
                sessionStore.selectFirstSessionIfNeeded()
                // `.onAppear` can fire more than once (window re-show, scene
                // reactivation); wire the peek callback only once.
                if peekModel.onSelectPane == nil {
                    wirePeekSelection()
                }
                // No session to claim first responder (empty workspace list) means
                // AppKit's key-view loop falls back to the sidebar search field —
                // the only focusable control in that state. Deferred a tick so
                // this wins the race against that automatic selection; the
                // condition is re-checked inside the closure since a session (or
                // another deliberate focus request) can legitimately win first
                // responder before the deferred tick runs.
                initialEmptyFocusClearState.requestIfNeeded(
                    hasSelectedSession: sessionStore.selectedSessionID != nil
                )
                DispatchQueue.main.async { clearInitialEmptyFocusIfEligible() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
                notification in
                guard notification.object as? NSWindow === hostingWindow else { return }
                // Handle the key transition before its activating mouse event is
                // dispatched, so a click into search can establish focus afterward.
                clearInitialEmptyFocusIfEligible()
            }
            .onChange(of: sidebarWidthToggleRequestID) { _, requestID in
                guard requestID != nil else { return }
                toggleSidebarWidth()
            }
            .onChange(of: sidebarPresentationCommandMailbox.pending, initial: true) { _, _ in
                deliverPendingSidebarPresentationCommand()
            }
            .onChange(of: splitProxy.commandHostGeneration, initial: true) { _, _ in
                deliverPendingSidebarPresentationCommand()
            }
            .onChange(of: splitProxy.usableLayoutGeneration, initial: true) { _, _ in
                deliverPendingSidebarPresentationCommand()
            }
            .onChange(of: sidebarPresentation.proximityState) { _, _ in
                WindowOrderDiagnostics.logSidebarPresentation(
                    event: "sidebar-proximity-changed",
                    userWantsHidden: sidebarPresentation.userWantsHidden,
                    isVisible: sidebarPresentation.isSidebarVisible,
                    proximity: sidebarPresentation.proximityState,
                    source: sidebarPresentation.visibilitySource
                )
                reconcileSidebarOverlay()
            }
            .onChange(of: sidebarPresentation.userWantsHidden) { _, _ in
                WindowOrderDiagnostics.logSidebarPresentation(
                    event: "sidebar-persistent-visibility-changed",
                    userWantsHidden: sidebarPresentation.userWantsHidden,
                    isVisible: sidebarPresentation.isSidebarVisible,
                    proximity: sidebarPresentation.proximityState,
                    source: sidebarPresentation.visibilitySource
                )
            }
            .onChange(of: appSettingsStore.appearance.value.sidebarPosition) { _, position in
                applySidebarPosition(position)
            }
            .background(Color.awesoMux.surface.window)
            .background(
                WindowChromeConfigurator(windowRole: .primaryContent)
                    .allowsHitTesting(false)
            )
            .overlay(alignment: .bottomTrailing) {
                VStack(alignment: .trailing, spacing: 8) {
                    if hasSessionSaveFailure {
                        Button(action: onRetrySessionSave) {
                            Label("Workspace Saving Paused", systemImage: "externaldrive.badge.exclamationmark")
                        }
                        .buttonStyle(.borderedProminent)
                        .help(
                            hasBlockingRecoveryWarning
                                ? Text("Review how awesoMux should handle the protected saved workspace file")
                                : Text("Retry saving the current workspaces")
                        )
                        .accessibilityHint(
                            hasBlockingRecoveryWarning
                                ? Text("Choose whether to keep the protected saved file or replace it with current workspaces")
                                : Text("Workspace changes are not being saved. Close or simplify workspaces, then retry.")
                        )
                    }
                    switch recoveryReplacementIndicatorState {
                    case .hidden:
                        EmptyView()
                    case .review:
                        Button(action: onReviewRecoveryWarning) {
                            Label("Review Recovery Options", systemImage: "exclamationmark.triangle")
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Review how awesoMux should handle the protected saved workspace file")
                        .accessibilityHint(
                            "Choose whether to keep the protected saved file or replace it with current workspaces"
                        )
                    case .replacing:
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Replacing Saved Workspace Data…")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Replacing saved workspace data")
                    case .replaced:
                        Label("Saved Workspace Data Replaced", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.awesoMux.teal)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                    }
                }
                .padding(16)
            }
    }

    var applyNativeSidebarVisibility: (Bool) -> SidebarVisibilityDeliveryResult {
        { visible in
            splitProxy.setPersistentVisible?(visible) ?? .deferredUntilHostReady
        }
    }
}
