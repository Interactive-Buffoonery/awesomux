import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

/// INT-600: collapsing a split (`.split(A, B)` → `.pane(A)`) forces SwiftUI to
/// destroy the survivor's old container and remount the cached
/// `GhosttySurfaceNSView` into a fresh one. Live diagnosis showed the outgoing
/// split subtree can update AFTER the surviving container, stealing the
/// survivor into a container that is then dismantled — leaving the view
/// orphaned with its renderer paused. These tests drive that AppKit remount
/// path headlessly: the window is never ordered front, so no native libghostty
/// surface spawns and the assertions target the remount contracts (reparent,
/// backing-state invalidation, focus handoff, orphan-rescue nudge).
@MainActor
@Suite("Surface remount on split collapse")
struct SurfaceRemountOnSplitCollapseTests {
    @Test("collapse remount reparents the survivor into the fresh container")
    func collapseRemountReparentsSurvivorIntoFreshContainer() throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let survivorView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let oldContainer = mountContainer(in: window)
        oldContainer.mount(survivorView, isActive: false, contentSize: paneSize)
        #expect(survivorView.window === window)

        let freshContainer = mountContainer(in: window)
        freshContainer.mount(survivorView, isActive: true, contentSize: paneSize)
        runtime.discardSurface(for: fixture.deadPane.id)

        #expect(survivorView.window === window)
        #expect(survivorView.isDescendant(of: freshContainer))
        #expect(!survivorView.isDescendant(of: oldContainer))
        // The AT-facing contract of the same remount: the fresh container
        // re-labels itself for the now-active survivor.
        #expect(freshContainer.accessibilityLabel()?.hasPrefix("Active terminal pane") == true)
    }

    @Test("legacy scroll bars resize shells and hide unused browser tracks")
    func changingToLegacyScrollerResizesMountedRenderSurface() throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let surfaceView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let container = mountContainer(in: window)
        container.setScrollerStyleForTesting(.overlay)
        container.mount(surfaceView, isActive: true, contentSize: paneSize)
        container.setScrollerStyleForTesting(.legacy)
        let scrollView = try #require(container.subviews.compactMap { $0 as? NSScrollView }.first)
        scrollView.tile()
        container.layout()

        let surfaceSize = try #require(container.surfaceFrameForTesting?.size)
        #expect(surfaceSize == container.scrollViewportSizeForTesting)
        #expect(surfaceSize.width < container.bounds.width)
        #expect(!scrollView.autohidesScrollers)

        let browser = TerminalPane(title: TerminalPane.browserTitle, workingDirectory: "/tmp", executionPlan: .local, isBrowser: true)
        let browserView = runtime.surfaceView(
            sessionStore: fixture.store, session: fixture.session, pane: browser,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false)
        container.mount(browserView, isActive: true, contentSize: paneSize)
        container.layout()
        #expect(scrollView.autohidesScrollers)
        #expect(container.surfaceFrameForTesting?.width == container.bounds.width)

        container.updateBrowserInset(gridWidth: paneSize.width - 13, leftPadding: 4, scale: 2)
        #expect(container.surfaceFrameForTesting?.minX == 2.5)
        #expect(container.surfaceFrameForTesting?.width == paneSize.width)
        container.updateBrowserInset(gridWidth: paneSize.width - 8.5, leftPadding: 4, scale: 2)
        #expect(container.surfaceFrameForTesting?.minX == 0.5)
        container.updateBrowserInset(gridWidth: paneSize.width - 7, leftPadding: 4, scale: 2)
        #expect(container.surfaceFrameForTesting?.minX == 0)
        container.updateBrowserInset(gridWidth: paneSize.width - 13, leftPadding: 4, scale: 2)
        container.mount(surfaceView, isActive: true, contentSize: paneSize)
        container.layout()
        #expect(container.surfaceFrameForTesting?.minX == 0)
        #expect(!scrollView.autohidesScrollers)
        #expect(container.surfaceFrameForTesting?.size == surfaceSize)
    }

    @Test(
        "initial and recreated layers preserve the selected background",
        arguments: [("catppuccin", AppearanceConfig.TerminalBackgroundMode.ghostty), ("selenized", .custom)]
    )
    func nativeTeardownReplacesStaleHostedRenderLayer(
        themeID: String, mode: AppearanceConfig.TerminalBackgroundMode
    ) throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime(terminalAppearanceProvider: {
            TerminalAppearancePreferences(
                terminalBackgroundMode: mode, terminalBackgroundColor: "#123456", terminalThemeID: themeID
            )
        })
        #expect(runtime.isReady)
        defer { runtime.discardAllSurfaces() }
        let surfaceView = makeSurvivorView(runtime: runtime, fixture: fixture)
        #expect(surfaceView.layer?.backgroundColor == runtime.terminalBackgroundColor.cgColor)

        let container = mountContainer(in: window)
        container.mount(surfaceView, isActive: true, contentSize: paneSize)
        let hostedLayer = CALayer()
        hostedLayer.contentsScale = 2
        hostedLayer.contents = NSImage(size: NSSize(width: 12, height: 12))
        surfaceView.layer = hostedLayer
        surfaceView.wantsLayer = true

        surfaceView.resetLayerAfterNativeSurfaceTeardown()

        #expect(surfaceView.layer !== hostedLayer)
        #expect(hostedLayer.superlayer == nil)
        #expect(surfaceView.layer?.needsDisplayOnBoundsChange == true)
        let expectedBackgroundColor = runtime.terminalBackgroundColor.cgColor
        #expect(surfaceView.layer?.backgroundColor == expectedBackgroundColor)
        #expect(surfaceView.layer?.contentsScale == window.backingScaleFactor)
    }

    private let paneSize = CGSize(width: 640, height: 480)
}

extension SurfaceRemountOnSplitCollapseTests {
    @Test("collapse hands focus from the closed pane's view to the survivor")
    func collapseLeavesNoVacantFirstResponder() throws {
        // The user closes the pane they're focused in — the reported INT-600
        // shape — so the CLOSED pane is the active one here.
        let fixture = try makeSplitFixture(deadPaneIsActive: true)
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let deadView = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )
        let survivorView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let deadContainer = mountContainer(in: window)
        deadContainer.mount(deadView, isActive: true, contentSize: paneSize)
        let survivorContainer = mountContainer(in: window)
        survivorContainer.mount(survivorView, isActive: false, contentSize: paneSize)
        #expect(window.firstResponder === deadView)

        runtime.discardSurface(for: fixture.deadPane.id)
        let freshContainer = mountContainer(in: window)
        freshContainer.mount(survivorView, isActive: true, contentSize: paneSize)

        #expect(window.firstResponder === survivorView)
    }

    @Test("a repeat mount reclaims a vacant first responder for the active pane")
    func repeatMountReclaimsVacantFocusForActivePane() throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let survivorView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let container = mountContainer(in: window)
        container.mount(survivorView, isActive: true, contentSize: paneSize)
        #expect(window.firstResponder === survivorView)

        // A collapse can leave the responder vacant (the closed pane's view was
        // focused and is gone) on a mount where the survivor is both already
        // mounted and already active — the case the old edge-gated reclaim
        // skipped (INT-562 recurrence family).
        window.makeFirstResponder(nil)
        #expect(window.firstResponder !== survivorView)

        container.mount(survivorView, isActive: true, contentSize: paneSize)

        #expect(window.firstResponder === survivorView)
    }

    @Test("a survivor orphaned by container churn nudges a SwiftUI remount")
    func orphanedSurvivorNudgesRemount() async throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let survivorView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let survivingContainer = mountContainer(in: window)
        survivingContainer.mount(survivorView, isActive: true, contentSize: paneSize)
        // The doomed container (the stale split pass) steals the survivor,
        // then is dismantled — the observed INT-600 churn.
        let doomedContainer = mountContainer(in: window)
        doomedContainer.mount(survivorView, isActive: true, contentSize: paneSize)

        let revisionBefore = runtime.surfaceRemountNudgeRevision
        doomedContainer.removeFromSuperview()
        #expect(survivorView.window == nil)

        // The orphan rescue defers its check one main-queue turn past the detach.
        await drainMainQueue(rounds: 1)

        #expect(runtime.surfaceRemountNudgeRevision > revisionBefore)
    }

    @Test("a discarded surface view does not nudge a remount when detached")
    func discardedSurfaceViewDoesNotNudgeRemount() async throws {
        let fixture = try makeSplitFixture()
        let window = makeWindow()
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let survivorView = makeSurvivorView(runtime: runtime, fixture: fixture)

        let container = mountContainer(in: window)
        container.mount(survivorView, isActive: true, contentSize: paneSize)

        let revisionBefore = runtime.surfaceRemountNudgeRevision
        // A genuine close discards the cached view and detaches it — the
        // rescue must recognize the eviction and stay quiet.
        runtime.discardSurface(for: fixture.siblingPane.id)
        #expect(survivorView.window == nil)

        await drainMainQueue(rounds: 1)

        #expect(runtime.surfaceRemountNudgeRevision == revisionBefore)
    }

    // Detached containers reproduce SwiftUI's real mount-before-window ordering;
    // a normal mounted fixture never exercises this focus handoff boundary.
    @Test(
        "window attachment recovers focus after a detached mount",
        arguments: ["vacant", "document", "tab", "search", "inactivePane", "inactiveWorkspace", "nonKey"])
    func detachedMountFocusHandoff(scenario: String) async throws {
        let fixture = try makeSplitFixture()
        let window = AttachmentWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.reportsKey = scenario != "nonKey"
        defer { window.close() }
        let runtime = GhosttyRuntime()
        defer { runtime.discardAllSurfaces() }
        let surface = makeSurvivorView(runtime: runtime, fixture: fixture)
        let container = GhosttySurfaceContainerView(contentSize: paneSize)
        container.mount(surface, isActive: true, contentSize: paneSize)
        #expect(surface.window == nil)

        let outgoing: NSView
        switch scenario {
        case "document": outgoing = SelectionAwareTextView(frame: .zero)
        case "tab": outgoing = NSButton(title: "Document tab", target: nil, action: nil)
        case "search": outgoing = NSTextField(string: "keep search")
        default: outgoing = NSView()
        }
        window.contentView?.addSubview(outgoing)
        if scenario == "document" || scenario == "tab" || scenario == "search" {
            #expect(window.makeFirstResponder(outgoing))
        } else {
            window.makeFirstResponder(window)
        }
        let originalResponder = window.firstResponder
        window.contentView?.addSubview(container)
        if scenario == "document" || scenario == "tab" { outgoing.removeFromSuperview() }
        if scenario == "inactivePane" {
            fixture.store.setActivePane(id: fixture.deadPane.id, in: fixture.session.id)
        }
        if scenario == "inactiveWorkspace" { fixture.store.selectedSessionID = nil }
        await drainMainQueue(rounds: 1)

        if ["vacant", "document", "tab"].contains(scenario) {
            #expect(window.firstResponder === surface)
            #expect(fixture.store.selectedSession?.activePaneID == fixture.siblingPane.id)
        } else {
            #expect(window.firstResponder === originalResponder)
        }
    }

    private final class AttachmentWindow: NSWindow {
        var reportsKey = true
        override var isKeyWindow: Bool { reportsKey }
    }

    // MARK: - Fixture


    private func makeWindow() -> NSWindow {
        // Never ordered front: the window stays occlusion-invisible, so
        // mounting defers native surface creation (no shell spawns in tests)
        // while the responder chain and view hierarchy behave like the real
        // window's.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func mountContainer(in window: NSWindow) -> GhosttySurfaceContainerView {
        let container = GhosttySurfaceContainerView(contentSize: paneSize)
        container.frame = NSRect(origin: .zero, size: paneSize)
        window.contentView?.addSubview(container)
        return container
    }

    private func makeSurvivorView(
        runtime: GhosttyRuntime,
        fixture: SplitFixture
    ) -> GhosttySurfaceNSView {
        runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.siblingPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )
    }

    private func makeSplitFixture(deadPaneIsActive: Bool = false) throws -> SplitFixture {
        let deadPane = TerminalPane(
            title: "closing pane",
            workingDirectory: "/tmp/dead",
            executionPlan: .local
        )
        let siblingPane = TerminalPane(
            title: "survivor",
            workingDirectory: "/tmp/survivor",
            executionPlan: .local
        )
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .vertical,
                first: .pane(deadPane),
                second: .pane(siblingPane),
                firstFraction: 0.5
            ))
        let session = TerminalSession(
            title: "split",
            workingDirectory: "/tmp/dead",
            layout: layout,
            activePaneID: deadPaneIsActive ? deadPane.id : siblingPane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        return SplitFixture(
            session: session,
            deadPane: deadPane,
            siblingPane: siblingPane,
            store: store
        )
    }

    private struct SplitFixture {
        let session: TerminalSession
        let deadPane: TerminalPane
        let siblingPane: TerminalPane
        let store: SessionStore
    }
}
