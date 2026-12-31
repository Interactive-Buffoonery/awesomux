import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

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
    @State var lastDocumentTabID: DocumentPane.ID?
    @Environment(DocumentComposeTabActionHandler.self) var documentTabActions: DocumentComposeTabActionHandler?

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
                        Color.awesoMux.surface.chrome
                        if !showsFocusAccent, abutsWindowTop {
                            // Top-row inactive panes draw the tab-edge line that
                            // replaced the titlebar hairline (#82) — without it the
                            // workspace title blends into the pane title strip.
                            // Top-aligned so its top pixel row matches the focus
                            // accent's; lower panes get separation from the split
                            // divider instead.
                            VStack(spacing: 0) {
                                Rectangle()
                                    .fill(Color.awesoMux.border2)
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
                        .foregroundStyle(Color.awesoMux.text)
                        .padding(8)
                        .background(Color.awesoMux.surface.chrome)
                    }

                    // Nested GeometryReader so the surface gets its TRUE remaining
                    // size for the AppKit PTY — the accent thickness is dynamic,
                    // so manual height math would be fragile.
                    if pane.isBrowser, !runtime.mountedBrowserPanes.contains(pane.id) {
                        VStack(spacing: AwSpacing.overlayGap) {
                            Image(systemName: "globe").awFont(AwFont.Interface.title).foregroundStyle(Color.awesoMux.railText)
                                .accessibilityHidden(true)
                            Text(String(localized: "Terminal Browser is stopped", comment: "Stopped browser pane message"))
                                .awFont(AwFont.Interface.label)
                                .foregroundStyle(Color.awesoMux.text)
                            if let origin = pane.browserOrigin {
                                Text(verbatim: origin).awFont(AwFont.Mono.meta).foregroundStyle(Color.awesoMux.railText)
                            }
                            Button(String(localized: "Reopen", comment: "Relaunch a stopped Terminal Browser pane")) {
                                runtime.terminalBrowserSettings?.requestOpen(in: session.id, from: pane.id, reopening: true)
                            }
                            .awButtonStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.awesoMux.surface.chrome)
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
                            .fill(Color.awesoMux.border2)
                            .frame(height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }
}
