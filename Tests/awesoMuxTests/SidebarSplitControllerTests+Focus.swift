import AppKit
import AwesoMuxConfig
import AwesoMuxTestSupport
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension SidebarSplitControllerTests {
    @Test(arguments: ["keyboard", "expanded search", "collapsed action", "field editor", "text view", "combined", "detail"])
    func focusHandoffOnHide(source: String) throws {
        let sidebar = NSViewController()
        let detail = NSViewController()
        let ordinary = AccessibilityFocusView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        ordinary.identifier = NSUserInterfaceItemIdentifier(source)
        let search = NSSearchField(frame: CGRect(x: 0, y: 0, width: 160, height: 24))
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 160, height: 80))
        let delegate = TextViewDelegateView(frame: CGRect(x: 0, y: 100, width: 20, height: 20))
        text.delegate = delegate
        let sourceView: NSView = source == "field editor" ? search : (source == "text view" ? text : ordinary)
        sidebar.view.addSubview(sourceView)
        if source == "text view" { sidebar.view.addSubview(delegate); delegate.nextKeyView = delegate }
        let destination = AccessibilityFocusView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        detail.view.addSubview(destination)
        sourceView.nextKeyView = destination
        destination.nextKeyView = sourceView
        var focused: Any?
        ordinary.onFocusChange = { if $0 { focused = ordinary } }
        destination.onFocusChange = { if $0 { focused = destination } }
        if source == "combined" { ordinary.setAccessibilityFocused(true) }
        let controller = SidebarSplitController(
            sidebar: sidebar, detail: detail,
            interactionFocusedAccessibilityElement: { focused }, applicationIsActive: { true })
        let window = hostInActiveWindow(controller)
        try focusOriginal(source, view: sourceView, destination: destination, window: window)
        var handoffs = 0
        var widthDuringHandoff: CGFloat = 0
        controller.onSidebarFocusHandoff = { request in
            handoffs += 1
            widthDuringHandoff = sidebar.view.frame.width
            #expect(request.requiresAccessibilityFocus == (source == "combined"))
            guard window.makeFirstResponder(destination) else { return nil }
            if source == "combined" {
                ordinary.setAccessibilityFocused(false)
                destination.setAccessibilityFocused(true)
                guard destination.isAccessibilityFocused() else { return nil }
            }
            return SidebarFocusHandoffOutcome(destination: destination, satisfying: request)
        }
        #expect(controller.setPersistentSidebarVisible(false))
        #expect(sidebar.view.frame.width == 0)
        #expect(window.firstResponder === destination)
        #expect(handoffs == (source == "detail" ? 0 : 1))
        if source != "detail" { #expect(widthDuringHandoff > 0) }
        if source == "combined" { #expect(focused as? NSView === destination) }
    }

    private func focusOriginal(_ source: String, view sourceView: NSView, destination: NSView, window: NSWindow) throws {
        defer { window.orderOut(nil) }
        let original: NSView
        if source == "field editor" {
            let search = try #require(sourceView as? NSSearchField)
            search.selectText(nil)
            original = try #require(search.currentEditor() as? NSTextView)
            #expect(search.nextValidKeyView === destination)
        } else {
            original = source == "detail" ? destination : sourceView
            #expect(window.makeFirstResponder(original))
            if source == "text view" { #expect((sourceView as? NSTextView)?.isFieldEditor == false) }
        }
        #expect(window.firstResponder === original)
    }
}

extension SidebarSplitControllerTests {
    @Test("empty workspace waits for active visible readiness and focuses only once")
    func emptyWorkspaceWaitsForActiveVisibleReadinessAndFocusesOnlyOnce() async throws {
        var applicationIsActive = false
        let initialFocusRequest = EmptyWorkspaceInitialFocusRequest(
            applicationIsActive: { applicationIsActive })
        let detail = NSHostingController(
            rootView: EmptyWorkspaceView(
                mode: .firstLaunch,
                onNewWorkspace: {},
                onOpenRecent: {},
                canReopenWorkspace: true,
                newWorkspace: KeyboardShortcutCatalog.newWorkspace,
                initialAccessibilityFocusRequest: initialFocusRequest))
        let window = EmptyWorkspaceReadinessWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [],
            backing: .buffered,
            defer: false)
        let contentView = NSView(frame: CGRect(x: 0, y: 0, width: 720, height: 480))
        window.contentView = contentView
        detail.view.frame = contentView.bounds
        detail.view.autoresizingMask = [.width, .height]
        contentView.addSubview(detail.view)
        window.alphaValue = 0
        defer { window.orderOut(nil) }

        try await checkUnsettledFocus(
            window: window, detail: detail, initialFocusRequest: initialFocusRequest, activate: { applicationIsActive = true })

        detail.view.frame = contentView.bounds
        NotificationCenter.default.post(
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window)
        window.layoutIfNeeded()
        detail.view.layoutSubtreeIfNeeded()
        await drainMainQueue(rounds: 1)
        let wideTarget = try #require(
            EmptyWorkspaceAccessibilityFocusHandoff.target(in: detail.view))
        #expect(wideTarget.isAccessibilityFocused())
        #expect(initialFocusRequest.isConsumed)

        try await checkResizeFocus(
            window: window, detail: detail, initialFocusRequest: initialFocusRequest, wideTarget: wideTarget as AnyObject)
    }

    private func checkUnsettledFocus(
        window: EmptyWorkspaceReadinessWindow, detail: NSViewController, initialFocusRequest: EmptyWorkspaceInitialFocusRequest,
        activate: () -> Void
    ) async throws {
        window.layoutIfNeeded()
        detail.view.layoutSubtreeIfNeeded()
        await drainMainQueue(rounds: 1)
        let unsettledTarget = try #require(
            EmptyWorkspaceAccessibilityFocusHandoff.target(in: detail.view))
        #expect(!window.isVisible)
        #expect(!unsettledTarget.isAccessibilityFocused())
        #expect(!initialFocusRequest.isConsumed)

        window.orderFrontRegardless()
        await drainMainQueue(rounds: 1)
        #expect(window.isVisible)
        #expect(!unsettledTarget.isAccessibilityFocused())
        #expect(!initialFocusRequest.isConsumed)

        window.reportsKey = true
        NotificationCenter.default.post(
            name: NSWindow.didBecomeKeyNotification,
            object: window)
        await drainMainQueue(rounds: 1)
        #expect(!unsettledTarget.isAccessibilityFocused())
        #expect(!initialFocusRequest.isConsumed)

        activate()
        NotificationCenter.default.post(
            name: NSApplication.didBecomeActiveNotification,
            object: NSApp)
        await drainMainQueue(rounds: 1)
        #expect(!unsettledTarget.isAccessibilityFocused())
        #expect(!initialFocusRequest.isConsumed)

        detail.view.frame.origin.x = window.contentView!.bounds.maxX + 20
        window.reportsOcclusion = .visible
        NotificationCenter.default.post(
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window)
        await drainMainQueue(rounds: 1)
        #expect(!unsettledTarget.isAccessibilityFocused())
        #expect(!initialFocusRequest.isConsumed)
    }

    private func checkResizeFocus(
        window: NSWindow, detail: NSViewController, initialFocusRequest: EmptyWorkspaceInitialFocusRequest, wideTarget: AnyObject
    ) async throws {
        // Replacing ViewThatFits' focused horizontal target with the vertical
        // target preserves VoiceOver focus across the layout reflow.
        window.setContentSize(CGSize(width: 300, height: 480))
        window.layoutIfNeeded()
        detail.view.layoutSubtreeIfNeeded()
        await drainMainQueue(rounds: 1)
        let narrowTarget = try #require(
            EmptyWorkspaceAccessibilityFocusHandoff.target(in: detail.view))
        let replacedWideTarget = (narrowTarget as AnyObject) !== (wideTarget as AnyObject)
        #expect(replacedWideTarget)
        #expect(narrowTarget.isAccessibilityFocused())

        // Once the user moves VoiceOver elsewhere, a later layout replacement
        // must not steal focus back.
        narrowTarget.setAccessibilityFocused(false)
        window.setContentSize(CGSize(width: 720, height: 480))
        window.layoutIfNeeded()
        detail.view.layoutSubtreeIfNeeded()
        await drainMainQueue(rounds: 1)
        let restoredTarget = try #require(EmptyWorkspaceAccessibilityFocusHandoff.target(in: detail.view))
        let replacedNarrowTarget = (restoredTarget as AnyObject) !== (narrowTarget as AnyObject)
        #expect(replacedNarrowTarget)
        await drainMainQueue(rounds: 1)
        #expect(
            EmptyWorkspaceAccessibilityFocusHandoff.target(in: detail.view)?
                .isAccessibilityFocused() == false)
        #expect(initialFocusRequest.isConsumed)
    }
}

extension SidebarSplitControllerTests {
    @Test(arguments: [false, true])
    func primaryActionButton(retiredFirst: Bool) {
        let target = EmptyWorkspacePrimaryActionFocusButton()
        var activations = 0
        target.onActivate = { activations += 1 }
        if retiredFirst {
            target.dismantle()
            target.setAccessibilityFocused(true)
            target.onActivate = { activations += 1 }
            #expect(!target.isAccessibilityFocused())
            #expect(!target.accessibilityPerformPress())
            #expect(activations == 0)
        } else {
            #expect(target.accessibilityPerformPress())
            #expect(activations == 1)
            target.isEnabled = false
            #expect(!target.accessibilityPerformPress())
            #expect(activations == 1)
            target.isEnabled = true
            target.dismantle()
            #expect(!target.accessibilityPerformPress())
            #expect(activations == 1)
        }
    }

    @Test("empty workspace target refuses accessibility focus in a non-key window")
    func emptyWorkspaceTargetRefusesBackgroundAccessibilityFocus() {
        let target = EmptyWorkspacePrimaryActionFocusButton()
        target.frame = CGRect(x: 20, y: 20, width: 160, height: 32)
        let window = EmptyWorkspaceReadinessWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = target
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        #expect(window.isVisible)
        #expect(!window.isKeyWindow)

        target.setAccessibilityFocused(true)

        #expect(!target.isAccessibilityFocused())
    }

    @Test(arguments: ["failed", "unverified", "partial", "text view"])
    func rejectedHandoffRestoresFocus(scenario: String) {
        let sidebar = NSViewController()
        let detail = NSViewController()
        let originalAX = AccessibilityFocusView(frame: CGRect(x: 0, y: 140, width: 20, height: 20))
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 160, height: 80))
        let delegate = TextViewDelegateView(frame: CGRect(x: 0, y: 100, width: 20, height: 20))
        let destination = AccessibilityFocusView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        sidebar.view.addSubview(originalAX)
        detail.view.addSubview(destination)
        let original: NSView = scenario == "text view" ? text : originalAX
        if scenario == "text view" {
            text.delegate = delegate
            sidebar.view.addSubview(text)
            sidebar.view.addSubview(delegate)
            #expect(!text.isFieldEditor)
        }
        var focused: Any?
        originalAX.onFocusChange = { focused = $0 ? originalAX : nil }
        destination.onFocusChange = { focused = $0 ? destination : nil }
        let partial = ["partial", "text view"].contains(scenario)
        if partial { originalAX.setAccessibilityFocused(true) }
        let controller = SidebarSplitController(
            sidebar: sidebar, detail: detail,
            interactionFocusedAccessibilityElement: { focused }, applicationIsActive: { true })
        let window = hostInActiveWindow(controller)
        defer { window.orderOut(nil) }
        #expect(window.makeFirstResponder(original))
        if scenario == "unverified" { controller.hasActiveSidebarAccessibilityFocus = { true } }
        controller.onSidebarFocusHandoff = { request in
            #expect(request.requiresAccessibilityFocus == (partial || scenario == "unverified"))
            if scenario == "unverified" {
                return SidebarFocusHandoffOutcome(destination: original, satisfying: request)
            }
            if partial {
                #expect(window.makeFirstResponder(destination))
                originalAX.setAccessibilityFocused(false)
                destination.setAccessibilityFocused(true)
            }
            return nil
        }
        #expect(!controller.setPersistentSidebarVisible(false))
        #expect(sidebar.view.frame.width > 0)
        #expect(window.firstResponder === original)
        if partial {
            #expect(focused as? NSView === originalAX)
            #expect(originalAX.isAccessibilityFocused())
        }
    }

    @Test(arguments: [AppearanceConfig.SidebarPosition.left, .right], [false, true])
    func dividerDeadStrip(position: AppearanceConfig.SidebarPosition, cold: Bool) {
        let sidebar = NSViewController()
        let detail = NSViewController()
        let controller = SidebarSplitController(sidebar: sidebar, detail: detail)
        controller.setSidebarPosition(position)
        if cold { controller.setSidebarHidden(true) }
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        controller.view.layoutSubtreeIfNeeded()
        let thickness = controller.dividerThicknessForTesting
        if !cold {
            controller.setSidebarWidth(300)
            #expect(thickness > 0)
            #expect(controller.setPersistentSidebarVisible(false))
            controller.view.layoutSubtreeIfNeeded()
        }
        #expect(controller.dividerThicknessForTesting == 0)
        #expect(sidebar.view.frame.width == 0)
        #expect(detail.view.frame == controller.splitViewForTesting.bounds)
        let point = CGPoint(
            x: position == .left ? 0.5 : controller.splitViewForTesting.bounds.maxX - 0.5,
            y: controller.splitViewForTesting.bounds.midY)
        let hit = controller.splitViewForTesting.hitTest(point)
        #expect(hit === detail.view || hit?.isDescendant(of: detail.view) == true)
        if !cold {
            controller.view.frame.size.width = 1_600
            controller.view.layoutSubtreeIfNeeded()
            #expect(controller.dividerThicknessForTesting == 0)
            #expect(detail.view.frame == controller.splitViewForTesting.bounds)
            controller.view.frame.size.width = 1_200
            controller.view.layoutSubtreeIfNeeded()
            controller.setSelectedSidebarWidth(720)
            #expect(controller.setPersistentSidebarVisible(true))
            #expect(controller.dividerThicknessForTesting == thickness)
            #expect(sidebar.view.frame.width == 719)
            #expect(detail.view.frame.width == 480)
        }
    }

    @Test(arguments: [false, true])
    func hiddenWidthSelection(expanded: Bool) {
        let setup = makeController()
        let controller = setup.controller
        let sidebar = setup.sidebar
        controller.setSidebarWidth(expanded ? SidebarWidthPolicy.collapsedWidth : 300)
        #expect(controller.setPersistentSidebarVisible(false))
        if expanded {
            controller.view.frame.size.width = 540
            controller.view.layoutSubtreeIfNeeded()
        }
        controller.setSelectedSidebarWidth(expanded ? 420 : SidebarWidthPolicy.collapsedWidth)
        #expect(controller.setPersistentSidebarVisible(true))
        #expect(sidebar.view.frame.width == SidebarWidthPolicy.collapsedWidth)
        controller.view.frame.size.width = 1_600
        controller.view.layoutSubtreeIfNeeded()
        #expect(sidebar.view.frame.width == (expanded ? 420 : SidebarWidthPolicy.collapsedWidth))
    }

}

@Suite("SidebarSplitController reclamp action")
@MainActor
struct SidebarSplitControllerReclampTests {
    typealias Action = SidebarSplitController.ReclampAction

    struct Interaction: Sendable {
        let rail: Bool
        let dragging: Bool
    }

    @Test(arguments: [
        (
            SidebarWidthPolicy.collapsedWidth, CGFloat(1000), CGFloat(296), Interaction(rail: false, dragging: false),
            Action.restoreExpanded(296)
        ),
        (120, 1000, 296, Interaction(rail: false, dragging: true), .clamp(SidebarWidthPolicy.collapsedWidth)),
        (600, 240, 600, Interaction(rail: false, dragging: true), .clamp(SidebarWidthPolicy.collapsedWidth)),
        (SidebarWidthPolicy.collapsedWidth, 1000, 296, Interaction(rail: true, dragging: false), .none),
        (296, 1000, 296, Interaction(rail: false, dragging: false), .none),
    ])
    func reclamp(current: CGFloat, max: CGFloat, lastExpanded: CGFloat, interaction: Interaction, expected: Action) {
        let rail = interaction.rail
        let dragging = interaction.dragging
        #expect(
            SidebarSplitController.reclampAction(
                currentWidth: current, maxWidth: max, lastExpandedWidth: lastExpanded,
                userChoseRail: rail, isDraggingDivider: dragging) == expected)
    }

}
