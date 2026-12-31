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
    private var dragCoordinator: PaneDragCoordinator { ghosttyRuntime.paneDragCoordinator }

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
            .background(Color.aw.surface.terminal)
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

struct TerminalPaneLayoutView: View {
    let session: TerminalSession
    let layout: TerminalPaneLayout
    let sessionStore: SessionStore
    let runtime: GhosttyRuntime
    let dragCoordinator: PaneDragCoordinator
    let suppressTopFocusAccentForActivePane: Bool
    // True for panes in the layout's top row — the ones abutting the window's
    // top chrome (the titlebar, or an interposed banner like needs-input /
    // permission prompts, which still want the edge below them). Drives the
    // inactive tab-edge line (#82). Horizontal splits clear it for their lower
    // child — a line there would double with the split boundary. Secondary
    // hosts opt out via TerminalPaneView's abutsWindowTop parameter.
    var abutsWindowTop: Bool = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(AppSettingsStore.self) private var appSettingsStore
    // Read here (an ungated body) and handed to SurfaceProgressBar by value —
    // the bar's .equatable() gate can't be trusted to pass env invalidation.
    @Environment(\.awAccent) private var accentResolver
    // PaneTitleBarView is also behind .equatable(), so accessibility environment
    // state must cross that gate as an explicit value and participate in `==`.
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var isTerminalTab = false
    @State private var lastDocumentTabID: DocumentPane.ID?
    @Environment(DocumentComposeTabActionHandler.self) private var documentTabActions: DocumentComposeTabActionHandler?

    private var showsPaneTitleBar: Bool {
        if !isTerminalTab, case .split = session.layout { return true }
        return false
    }

    var body: some View {
        switch layout {
        case let .pane(pane):
            // Mirrors upstream Ghostty's SwiftUI wrapper shape: the geometry
            // seeds the AppKit scroll wrapper, and the nested wrapper's layout
            // pass drives the native surface size. The focus accent and the
            // pane title bar are real VStack rows that RESERVE height (the accent
            // no longer overlays the surface edge, and the title bar never
            // overlaps the terminal).
            let group = session.layout.firstDocumentGroup
            let companion = group?.companion.flatMap { $0.anchorPaneID == pane.id ? $0 : nil }
            GeometryReader { _ in
                // The peach rail identifies the pane that needs input even
                // when a different pane has focus and keeps its own accent.
                let accentState = session.focusAccentAwState(for: pane)
                let showsFocusAccent =
                    accentState == .needs
                    || (session.activePaneID == pane.id
                        && !suppressTopFocusAccentForActivePane)
                VStack(spacing: 0) {
                    // Focus indicator band — a constant-height zone reserved on
                    // EVERY pane (focused or not) so the title bar can't bounce
                    // vertically when focus moves (INT-283). The rail itself is
                    // drawn by the overlay below, not in here; this is the
                    // opaque chrome backdrop it sits on, matching the title bar.
                    // Containment of the INT-283 neighbour bleed now belongs to
                    // the pane-level `.clipped()` below — a bg colour alone
                    // couldn't cover it, because the right-focused pane draws on
                    // top of its left neighbour.
                    ZStack {
                        Color.aw.surface.chrome
                        if !showsFocusAccent, abutsWindowTop {
                            // Top-row inactive panes draw the tab-edge line that
                            // replaced the titlebar hairline (#82) — without it the
                            // workspace title blends into the pane title strip.
                            // Top-aligned so its top pixel row matches the focus
                            // accent's; lower panes get separation from the split
                            // divider instead.
                            VStack(spacing: 0) {
                                Rectangle()
                                    .fill(Color.aw.border2)
                                    .frame(height: 1)
                                Spacer(minLength: 0)
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                    }
                    .frame(height: isTerminalTab ? 0 : PaneFocusAccent.reservedHeight)

                    if showsPaneTitleBar {
                        // The scope, not this body, is what a display-only
                        // title write invalidates — reading the box here would
                        // re-run the surface representable's `updateNSView`
                        // on every spinner frame (issue #311).
                        LiveTitleScope(sessionID: session.id, reads: .paneTitle(pane.id)) { liveTitles in
                            PaneTitleBarView(
                                session: session,
                                pane: pane,
                                sessionStore: sessionStore,
                                dragCoordinator: dragCoordinator,
                                runtime: runtime,
                                reduceTransparency: reduceTransparency,
                                liveTitles: liveTitles
                            )
                            // Skip re-render when this bar's inputs are unchanged —
                            // a sibling-pane retitle re-evaluates this whole tree.
                            .equatable()
                        }
                    }

                    if let notice = runtime.restartedSessionNotices[pane.id] {
                        let message =
                            switch notice.kind {
                            case .freshShell:
                                String(
                                    localized: "This saved pane started a fresh shell instead of reconnecting to its previous session.",
                                    comment: "Nonblocking notice when an established pane starts a newly created persistent shell"
                                )
                            case .unmanaged where pane.executionPlan.remoteOwnedExecution != nil:
                                String(
                                    localized:
                                        "This pane uses an older connection. Close and reopen the pane to block direct amx automation on this Mac. The remote session will keep running.",
                                    comment: "Notice for an older local connection to a persistent remote shell"
                                )
                            case .unmanaged:
                                String(
                                    localized:
                                        "This session still allows direct amx access to terminal history and input. When you’re ready, exit the shell and open a new pane to enable protection.",
                                    comment: "Notice explaining how to replace an unmanaged command bridge session"
                                )
                            }
                        HStack(spacing: 8) {
                            Text(message).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button(String(localized: "Dismiss", comment: "Dismiss a persistent-session restart notice")) {
                                sessionStore.setActivePane(id: pane.id, in: session.id)
                                runtime.clearSessionRestartNotice(for: pane.id)
                                // Select before row removal; restore responder after chrome remounts.
                                DispatchQueue.main.async {
                                    guard sessionStore.selectedSessionID == session.id,
                                        sessionStore.session(id: session.id)?.activePaneID == pane.id,
                                        sessionStore.session(id: session.id)?.layout.pane(id: pane.id) != nil
                                    else { return }
                                    runtime.focusSurface(toPane: pane.id)
                                }
                            }
                            .accessibilityLabel(
                                String(
                                    localized:
                                        "Dismiss restart notice for \(TerminalAccessibilityAnnouncer.paneDescriptor(for: pane.id, in: session) ?? pane.title)",
                                    comment: "Dismiss a restart notice, naming its pane"
                                ))
                        }
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.aw.text)
                        .padding(8)
                        .background(Color.aw.surface.chrome)
                    }

                    // Nested GeometryReader so the surface gets its TRUE remaining
                    // size for the AppKit PTY — the accent thickness is dynamic,
                    // so manual height math would be fragile.
                    if pane.isBrowser, !runtime.mountedBrowserPanes.contains(pane.id) {
                        VStack(spacing: AwSpacing.overlayGap) {
                            Image(systemName: "globe").awFont(AwFont.UI.title).foregroundStyle(Color.aw.railText).accessibilityHidden(true)
                            Text(String(localized: "Terminal Browser is stopped", comment: "Stopped browser pane message"))
                                .awFont(AwFont.UI.label)
                                .foregroundStyle(Color.aw.text)
                            if let origin = pane.browserOrigin {
                                Text(verbatim: origin).awFont(AwFont.Mono.meta).foregroundStyle(Color.aw.railText)
                            }
                            Button(String(localized: "Reopen", comment: "Relaunch a stopped Terminal Browser pane")) {
                                runtime.terminalBrowserSettings?.requestOpen(in: session.id, from: pane.id, reopening: true)
                            }
                            .awButtonStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.aw.surface.chrome)
                    } else {
                        GeometryReader { surfaceProxy in
                            GhosttySurfaceRepresentable(
                                session: session,
                                pane: pane,
                                sessionStore: sessionStore,
                                runtime: runtime,
                                enabledAgentRuntimeFileDropSources: AgentRuntimeConsent.enabledFileDropSources(
                                    from: appSettingsStore.agentIntegrations.value
                                ),
                                grokIconEnabled: appSettingsStore.agentIntegrations.value.grok.enabled,
                                contentSize: surfaceProxy.size,
                                // Reading the @Observable revision here subscribes
                                // this pane subtree to orphan-rescue nudges — see
                                // GhosttyRuntime.noteOrphanedSurfaceView (INT-600).
                                remountNudge: runtime.surfaceRemountNudgeRevision
                            )
                            .overlay {
                                if appSettingsStore.appearance.value.crtScanlines {
                                    CRTScanlinesOverlay()
                                }
                            }
                            .overlay {
                                // Keep the scrim mounted across focus changes so
                                // both panes can animate the handoff together.
                                if showsPaneTitleBar {
                                    InactivePaneScrim(isInactive: session.activePaneID != pane.id)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if let progressReport = pane.progressReport,
                                    progressReport.isVisible
                                {
                                    // Accent passed by value so it participates in
                                    // the bar's `==` — see SurfaceProgressBar.accent.
                                    SurfaceProgressBar(
                                        report: progressReport,
                                        accent: accentResolver.accent
                                    )
                                    // Skip re-render when the report is
                                    // unchanged — same reasoning as
                                    // `PaneTitleBarView.equatable()` above:
                                    // a sibling pane's update shouldn't
                                    // re-evaluate this one.
                                    .equatable()
                                }
                            }
                            .overlay(alignment: .topTrailing) {
                                SurfaceSearchOverlay(runtime: runtime, paneID: pane.id)
                            }
                            // Opaque cover for a remote pane whose bridge died
                            // (INT-697). Gated on `remoteReconnect != nil` alone —
                            // NOT a live `remoteTarget` lookup — so a latched pane
                            // moved to a different (or local) group keeps its
                            // overlay instead of reverting to the blank surface
                            // `errorLatched` still blocks from recreating.
                            .overlay {
                                if let remoteReconnect = pane.remoteReconnect {
                                    RemotePaneDisconnectedView(
                                        state: remoteReconnect,
                                        liveTarget: pane.executionPlan.remoteTarget,
                                        isRemoteOwned: pane.executionPlan.remoteOwnedExecution != nil,
                                        runtime: runtime,
                                        paneID: pane.id,
                                        paneDescriptor: TerminalAccessibilityAnnouncer.paneDescriptor(
                                            for: pane.id,
                                            in: session
                                        )
                                    )
                                }
                            }
                        }
                    }
                }
                // The accent rail rides ON TOP of the whole pane stack rather
                // than inside the reserved band. The band reserves the maximum
                // solid thickness; drawing the halo inside that clipped band
                // would cut off its spill. Up here the glow spills down
                // over the title bar and terminal — what a glow is supposed to
                // do — while `.clipped()` below keeps it inside this pane, which
                // is the neighbour bleed the band's clip was really guarding
                // against (INT-283).
                //
                // Only the halo escapes: `PaneFocusAccent` caps its own solid
                // fill at `reservedHeight`, so the rail cannot paint over the
                // title bar or the terminal's first text row. The band still
                // reserves the height, so nothing moves when focus does.
                .overlay(alignment: .top) {
                    if showsFocusAccent && !isTerminalTab {
                        PaneFocusAccent(
                            state: accentState,
                            differentiateWithoutColor: differentiateWithoutColor
                        )
                    }
                }
                .clipped()
                // Drop zones cover the WHOLE pane stack (title bar + surface),
                // not just the surface — otherwise a drag released over another
                // pane's title bar finds no drop target and cancels. Attached to
                // the VStack, gated to the non-dragged panes exactly as before:
                // appears over every pane EXCEPT the one being dragged, only
                // while a pane drag is in flight. The dragged pane shows no
                // overlay (no self-drop target); the drag's end is handled
                // authoritatively by the AppKit drag source, so no reset catcher
                // is needed over the origin pane.
                .overlay {
                    if !isTerminalTab, dragCoordinator.isDragging,
                        dragCoordinator.draggedSessionID == session.id,
                        dragCoordinator.draggedPaneID != pane.id
                    {
                        PaneDropZonesOverlay(
                            targetPaneID: pane.id,
                            sessionID: session.id,
                            sessionStore: sessionStore,
                            coordinator: dragCoordinator
                        )
                    }
                }
            }
            .modifier(TerminalPaneMotionEffect(paneID: pane.id))
            .modifier(
                CompanionTabLayout(companion: companion) { fraction in
                    sessionStore.resizeCompanion(firstFraction: fraction, in: session.id)
                } companionContent: {
                    if let group, let tab = group.companionTab {
                        companionContent(tab, in: group)
                    }
                }
            )

        case let .split(split):
            TerminalSplitLayoutView(
                session: session,
                split: split,
                sessionStore: sessionStore,
                runtime: runtime,
                dragCoordinator: dragCoordinator,
                suppressTopFocusAccentForActivePane: suppressTopFocusAccentForActivePane,
                abutsWindowTop: abutsWindowTop
            )

        case let .documentGroup(group):
            tabGroup(group)
                .onChange(of: group.selectedTerminal?.id) { _, paneID in
                    guard let paneID, session.activePaneID == paneID else { return }
                    PrimaryContentFocusRouter.requestTerminalFocus(
                        sessionID: session.id, paneID: paneID, sessionStore: sessionStore
                    )
                }
                .overlay(alignment: .top) {
                    if abutsWindowTop {
                        Rectangle()
                            .fill(Color.aw.border2)
                            .frame(height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }
}

extension TerminalPaneLayoutView {

    @ViewBuilder
    private func companionContent(_ tab: PaneTab, in group: AwesoMuxCore.DocumentGroup) -> some View {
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
    private func tabGroup(_ group: AwesoMuxCore.DocumentGroup) -> some View {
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

private struct CompanionTabLayout<CompanionContent: View>: ViewModifier {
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
