import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// The resolved terminal background color, propagated down the pane tree so the
/// focus stripe (which sits over the terminal surface, whose color is
/// independent of the app chrome — INT-285) can pick a contrast-safe accent.
/// Defaults to the dark Mocha base so previews/tests read sensibly.
private struct TerminalBackgroundColorKey: EnvironmentKey {
    static let defaultValue = Color(red: 30.0 / 255, green: 30.0 / 255, blue: 46.0 / 255)
}

extension EnvironmentValues {
    var terminalBackgroundColor: Color {
        get { self[TerminalBackgroundColorKey.self] }
        set { self[TerminalBackgroundColorKey.self] = newValue }
    }
}

struct TerminalPaneView: View {
    let session: TerminalSession
    let sessionStore: SessionStore
    let ghosttyRuntime: GhosttyRuntime
    let onManagedSSHWorkspaceOffer: ((TerminalSession.ID, TerminalPane.ID) -> Void)?
    /// Whether this pane tree sits directly under the window titlebar (drives
    /// the top-row tab-edge line, #82). Defaults true for the main workspace;
    /// secondary hosts with their own header chrome (floating/companion
    /// panels) pass false or they'd double the header's hairline.
    var abutsWindowTop: Bool = true
    private let primaryPaneTree: PrimaryPaneTree?
    @State private var documentMemory = WorkspaceDocumentMemory()
    var dragCoordinator: PaneDragCoordinator { ghosttyRuntime.paneDragCoordinator }

    private struct PaneTreeIdentity: Equatable {
        let sessionID: TerminalSession.ID
        let paneIDs: [TerminalPane.ID]
    }

    init(
        session: TerminalSession,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        onManagedSSHWorkspaceOffer: ((TerminalSession.ID, TerminalPane.ID) -> Void)? = nil,
        abutsWindowTop: Bool = true,
        primaryPaneTree: PrimaryPaneTree? = nil
    ) {
        self.session = session
        self.sessionStore = sessionStore
        self.ghosttyRuntime = ghosttyRuntime
        self.onManagedSSHWorkspaceOffer = onManagedSSHWorkspaceOffer
        self.abutsWindowTop = abutsWindowTop
        self.primaryPaneTree = primaryPaneTree
    }

    var body: some View {
        if ghosttyRuntime.isReady {
            let primaryContext = primaryPaneTree.map {
                PrimaryPaneTreeContext(tree: $0, store: sessionStore, runtime: ghosttyRuntime, sessionID: session.id)
            }
            TerminalPaneLayoutView(
                session: session,
                layout: session.layout,
                sessionStore: sessionStore,
                runtime: ghosttyRuntime,
                dragCoordinator: dragCoordinator,
                suppressTopFocusAccentForActivePane: false,
                abutsWindowTop: abutsWindowTop
            )
            .modifier(
                TerminalPaneMotion(
                    sessionID: session.id, paneIDs: session.layout.splitTreePaneIDs,
                    enabled: primaryContext != nil && session.layout.firstDocumentGroup == nil)
            )
            .environment(\.primaryPaneTreeContext, primaryContext)
            .environment(documentMemory)
            .background {
                if let primaryContext {
                    PrimaryPaneTreeMeasurement(context: primaryContext)
                        .id(primaryContext.key)
                }
            }
            .background(Color.awesoMux.surface.terminal)
            // Injected here rather than at one app root: the floating panel and
            // pop-up terminal host their own detached SwiftUI trees, and every
            // one of them reaches its pane title bars through this view.
            .liveTitleChannels(from: sessionStore)
            // Reading the runtime's resolved background here (not deeper) keeps
            // the @Observable dependency at this layer so the stripe restyles
            // when the terminal theme changes.
            .environment(\.terminalBackgroundColor, Color(nsColor: ghosttyRuntime.terminalBackgroundColor))
            // Backstop reset. The authoritative drag-end signal is the AppKit
            // drag source's `draggingSession(_:endedAt:)` hook (covers drop,
            // cancel, Escape, off-window — see `PaneDragSource`); this is a cheap
            // belt-and-suspenders for the session-switch edge where a drag could
            // outlive its view tree.
            //
            // Keyed on `paneIDs`, NOT `session.layout`: `TerminalPane`'s `==`
            // includes title/cwd, and background agents retitle panes
            // continuously, so keying on the whole layout would let a title tick
            // mid-drag cancel the user's drag. `paneIDs` changes on every
            // move/swap (the order changes) but is immune to title churn.
            .onChange(of: PaneTreeIdentity(sessionID: session.id, paneIDs: session.layout.splitTreePaneIDs)) { old, _ in
                if dragCoordinator.draggedSessionID == old.sessionID {
                    dragCoordinator.end()
                }
            }
            .task(id: managedSSHOfferIdentity) {
                guard let identity = managedSSHOfferIdentity else { return }
                onManagedSSHWorkspaceOffer?(session.id, identity.paneID)
            }
        } else {
            RuntimeUnavailableView(ghosttyRuntime: ghosttyRuntime)
        }
    }

    private var managedSSHOfferIdentity: ManagedSSHWorkspaceOfferIdentity? {
        guard let pane = session.activePane,
            pane.executionPlan == .local,
            let target = sessionStore.managedSSHConversionTarget(
                sessionID: session.id, paneID: pane.id
            )
        else {
            return nil
        }
        return ManagedSSHWorkspaceOfferIdentity(
            paneID: pane.id,
            sshDestination: target.sshDestination,
            hasConfirmedRemoteTitle: pane.remoteHost != nil && pane.remoteSSHTarget != nil
        )
    }
}

struct ManagedSSHWorkspaceOfferIdentity: Equatable {
    let paneID: TerminalPane.ID
    let sshDestination: String
    let hasConfirmedRemoteTitle: Bool
}

extension TerminalPaneLayoutView {

    @ViewBuilder
    func companionContent(_ tab: PaneTab, in group: AwesoMuxCore.DocumentGroup) -> some View {
        if let document = tab.document {
            DocumentGroupView(
                document: document, group: group, session: session, sessionStore: sessionStore,
                runtime: runtime, terminalContent: nil, isCompanion: true
            )
            .id(tab.id)
        } else if let pane = tab.terminal {
            VStack(spacing: 0) {
                DocumentTabStripView(
                    group: group, session: session, isCompanion: true,
                    onSelectTab: { documentTabActions?.selectTab($0, in: session.id, store: sessionStore) ?? false }
                )
                TerminalPaneLayoutView(
                    session: session, layout: .pane(pane), sessionStore: sessionStore,
                    runtime: runtime, dragCoordinator: dragCoordinator,
                    suppressTopFocusAccentForActivePane: true, isTerminalTab: true
                )
                .id(pane.id)
            }
        }
    }

    @ViewBuilder
    func tabGroup(_ group: AwesoMuxCore.DocumentGroup) -> some View {
        if group.isBrowserOnly {
            DocumentFileBrowserPaneView(
                group: group, session: session, sessionStore: sessionStore, runtime: runtime
            )
        } else {
            let terminal = group.selectedTerminal.map { pane in
                AnyView(
                    TerminalPaneLayoutView(
                        session: session, layout: .pane(pane), sessionStore: sessionStore,
                        runtime: runtime, dragCoordinator: dragCoordinator,
                        suppressTopFocusAccentForActivePane: true, isTerminalTab: true
                    )
                    .id(pane.id)
                )
            }
            if let document = group.selectedTab ?? lastDocumentTabID.flatMap({ $0 == group.companion?.tabID ? nil : group.tab(id: $0) })
                ?? group.stripEntries.compactMap(\.document).first
            {
                DocumentGroupView(
                    document: document, group: group, session: session, sessionStore: sessionStore,
                    runtime: runtime, terminalContent: terminal
                )
                .onChange(of: group.selectedTab?.id, initial: true) { _, id in
                    if let id { lastDocumentTabID = id }
                }
            } else {
                VStack(spacing: 0) {
                    DocumentTabStripView(
                        group: group, session: session,
                        onSelectTab: { documentTabActions?.selectTab($0, in: session.id, store: sessionStore) ?? false }
                    )
                    terminal
                }
            }
        }
    }
}

struct CompanionTabLayout<CompanionContent: View>: ViewModifier {
    let companion: AwesoMuxCore.DocumentGroup.Companion?
    let resize: (Double) -> Void
    @ViewBuilder let companionContent: () -> CompanionContent
    @State private var dragFraction: Double?

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let fraction = dragFraction ?? companion?.firstFraction ?? 1
            let height = max(0, geometry.size.height - SplitDivider.layoutThickness)
            VStack(spacing: 0) {
                content
                    .frame(height: companion == nil ? nil : height * fraction)
                if let companion {
                    SplitDivider(
                        orientation: .horizontal,
                        currentFraction: fraction,
                        focusAccentState: nil,
                        primaryInput: nil
                    ) { translation in
                        guard height > 0 else { return }
                        dragFraction = (companion.firstFraction + translation.height / height).clampedSplitFraction
                    } onEnded: {
                        if let dragFraction { resize(dragFraction) }
                        dragFraction = nil
                    } onAdjust: { delta in
                        resize(companion.firstFraction + delta)
                    }
                    .zIndex(1)
                    companionContent()
                        .frame(height: height * (1 - fraction))
                        .clipped()
                }
            }
        }
        .onChange(of: companion?.tabID) { _, _ in
            dragFraction = nil
        }
    }
}
