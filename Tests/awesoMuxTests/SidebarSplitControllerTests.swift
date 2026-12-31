import AppKit
import AwesoMuxConfig
import AwesoMuxTestSupport
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

@Suite("SidebarSplitController clamp", .serialized)
@MainActor
struct SidebarSplitControllerTests {
    private final class MonitorHarness {
        let token = NSObject()
        var handler: ((NSEvent) -> NSEvent?)?

        func add(
            _ mask: NSEvent.EventTypeMask,
            _ handler: @escaping (NSEvent) -> NSEvent?
        ) -> Any? {
            #expect(mask == .mouseMoved)
            self.handler = handler
            return token
        }

        func remove(_ token: Any) {
            #expect(token as? NSObject === self.token)
            handler = nil
        }
    }

    private final class FirstResponderView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    final class TextViewDelegateView: NSView, NSTextViewDelegate {
        override var acceptsFirstResponder: Bool { true }
    }

    final class AccessibilityFocusView: NSView {
        var onFocusChange: ((Bool) -> Void)?
        private var focused = false

        override var acceptsFirstResponder: Bool { true }

        override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
            focused = accessibilityFocused
            onFocusChange?(accessibilityFocused)
        }

        override func isAccessibilityFocused() -> Bool { focused }
    }

    final class EmptyWorkspaceReadinessWindow: NSWindow {
        var reportsKey = false
        var reportsOcclusion: NSWindow.OcclusionState = []

        override var isKeyWindow: Bool { reportsKey }
        override var occlusionState: NSWindow.OcclusionState { reportsOcclusion }
    }

    struct SplitFixture {
        let controller: SidebarSplitController
        let sidebar: NSViewController
        let detail: NSViewController
    }

    func makeController(width: CGFloat = 1_200) -> SplitFixture {
        let sidebar = NSViewController()
        let detail = NSViewController()
        let controller = SidebarSplitController(
            sidebar: sidebar, detail: detail, applicationIsActive: { true })
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        controller.view.layoutSubtreeIfNeeded()
        return SplitFixture(controller: controller, sidebar: sidebar, detail: detail)
    }

    private func hostInFixedWindow(_ controller: SidebarSplitController) -> NSWindow {
        controller.loadViewIfNeeded()
        let frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let window = NSWindow(contentRect: frame, styleMask: [], backing: .buffered, defer: false)
        let contentView = NSView(frame: frame)
        window.contentView = contentView
        controller.view.frame = contentView.bounds
        contentView.addSubview(controller.view)
        controller.view.layoutSubtreeIfNeeded()
        return window
    }

    func hostInActiveWindow(
        _ controller: SidebarSplitController
    ) -> EmptyWorkspaceReadinessWindow {
        controller.loadViewIfNeeded()
        let frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let window = EmptyWorkspaceReadinessWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        let contentView = NSView(frame: frame)
        window.contentView = contentView
        controller.view.frame = contentView.bounds
        contentView.addSubview(controller.view)
        controller.view.layoutSubtreeIfNeeded()
        window.alphaValue = 0
        window.reportsKey = true
        window.orderFrontRegardless()
        return window
    }

    private func mouseMoved(in window: NSWindow, at location: CGPoint) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: location,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 0,
                pressure: 0
            ))
    }
}

extension SidebarSplitControllerTests {
    @Test(arguments: [
        (AppearanceConfig.SidebarPosition.left, CGFloat(120), CGFloat(900)),
        (.right, CGFloat(1_080), CGFloat(300)),
    ])
    func edgeMonitor(position: AppearanceConfig.SidebarPosition, insideX: CGFloat, outsideX: CGFloat) throws {
        let harness = MonitorHarness()
        let controller = SidebarSplitController(
            sidebar: NSViewController(), detail: NSViewController(),
            addLocalMouseMovedMonitor: { harness.add($0, $1) }, removeLocalMouseMovedMonitor: { harness.remove($0) },
            applicationIsActive: { true })
        let window = hostInFixedWindow(controller)
        let otherWindow = NSWindow(contentRect: window.frame, styleMask: [], backing: .buffered, defer: false)
        controller.setSidebarPosition(position)
        controller.view.layoutSubtreeIfNeeded()
        controller.setEdgeTrackingEnabled(true)
        defer { controller.setEdgeTrackingEnabled(false) }
        var reports: [(CGFloat, CGFloat)] = []
        var exits = 0
        controller.onEdgePointerMove = { reports.append(($0, $1)) }
        controller.onEdgeExit = { exits += 1 }
        let inside = try mouseMoved(in: window, at: CGPoint(x: insideX, y: 100))
        let other = try mouseMoved(in: otherWindow, at: CGPoint(x: insideX, y: 100))
        let outside = try mouseMoved(in: window, at: CGPoint(x: outsideX, y: 100))
        #expect(harness.handler?(inside) === inside)
        #expect(reports.count == 1)
        #expect(reports[0].0 == insideX - (position == .right ? 800 : 0))
        #expect(reports[0].1 == 400)
        #expect(harness.handler?(other) === other)
        #expect(reports.count == 1)
        #expect(exits == 0)
        #expect(harness.handler?(outside) === outside)
        #expect(exits == 1)
        #expect(harness.handler?(outside) === outside)
        #expect(exits == 1)
        reports.removeAll()
        controller.edgeTrackingViewForTesting.mouseEntered(with: outside)
        #expect(harness.handler?(outside) === outside)
        #expect(reports.isEmpty)
        #expect(exits == 1)
    }

    @Test(arguments: [false, true])
    func changingSidebarSides(preserveFocus: Bool) {
        let setup = makeController()
        let controller = setup.controller
        let sidebar = setup.sidebar
        let detail = setup.detail
        let sentinel = FirstResponderView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        sidebar.view.addSubview(sentinel)
        let window = hostInFixedWindow(controller)
        controller.setSidebarWidth(300)
        let sidebarView = sidebar.view
        let detailView = detail.view
        if preserveFocus { #expect(window.makeFirstResponder(sentinel)) }
        controller.setSidebarPosition(.right)
        #expect(sidebar.view === sidebarView)
        #expect(detail.view === detailView)
        #expect(controller.splitPaneViewsForTesting.first === detailView)
        #expect(abs(sidebarView.frame.width - 300) < 1)
        if preserveFocus { #expect(window.firstResponder === sentinel) }
    }

    @Test(arguments: ["direct", "proxy left", "proxy right", "constructed hidden", "resize", "cold left", "cold right", "drag", "width"])
    func visibilityLifecycle(scenario: String) {
        let (controller, sidebar) = visibilityFixture(scenario)
        let cold = scenario.hasPrefix("cold")
        var live: [CGFloat] = []
        var commits: [CGFloat] = []
        controller.onLiveWidthChange = { live.append($0) }
        controller.onCommitWidth = { commits.append($0) }
        let proxy = SidebarSplitProxy()
        if scenario.hasPrefix("proxy") { controller.installCommandHandlers(on: proxy) }
        if cold {
            let window = NSWindow(contentViewController: controller)
            window.setContentSize(CGSize(width: 1_200, height: 800))
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            controller.view.layoutSubtreeIfNeeded()
            #expect(window.isVisible)
            #expect(sidebar.view.frame.width == 0)
            return
        }
        if scenario.hasPrefix("proxy") {
            #expect(proxy.setPersistentVisible?(false) == .applied)
        } else {
            controller.setSidebarHidden(true)
        }
        #expect(sidebar.view.frame.width == 0)
        #expect(live.isEmpty)
        #expect(commits.isEmpty)
        if scenario == "resize" {
            controller.view.frame.size.width = 1_600
            controller.view.layoutSubtreeIfNeeded()
            #expect(sidebar.view.frame.width == 0)
            return
        }
        if scenario == "drag" {
            controller.simulateDividerDragCompletionForTesting()
            #expect(commits.isEmpty)
            return
        }
        if scenario == "width" {
            controller.setSidebarWidth(420)
            #expect(sidebar.view.frame.width == 0)
        }
        if scenario == "constructed hidden" { controller.installCommandHandlers(on: proxy) }
        if scenario.hasPrefix("proxy") || scenario == "constructed hidden" {
            #expect(proxy.setPersistentVisible?(true) == .applied)
        } else {
            controller.setSidebarHidden(false)
        }
        #expect(abs(sidebar.view.frame.width - (scenario == "width" ? 420 : 300)) < 1)
    }

    private func visibilityFixture(_ scenario: String) -> (SidebarSplitController, NSViewController) {
        let sidebar = NSViewController()
        let controller = SidebarSplitController(sidebar: sidebar, detail: NSViewController())
        controller.setSidebarPosition(scenario.hasSuffix("right") ? .right : .left)
        let cold = scenario.hasPrefix("cold")
        if cold { controller.setSidebarHidden(true) }
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        controller.view.layoutSubtreeIfNeeded()
        if !cold { controller.setSidebarWidth(300) }
        return (controller, sidebar)
    }

    @Test(arguments: ["finalized", "layout", "deallocated", "geometry"])
    func deferredCommands(scenario: String) {
        let proxy = SidebarSplitProxy()
        if scenario == "deallocated" {
            do {
                let controller = SidebarSplitController(sidebar: NSViewController(), detail: NSViewController())
                controller.installCommandHandlers(on: proxy)
            }
            #expect(proxy.setPersistentVisible?(false) == .deferredUntilHostReady)
            return
        }
        let controller =
            scenario == "finalized"
            ? makeController().controller
            : SidebarSplitController(sidebar: NSViewController(), detail: NSViewController())
        if scenario == "geometry" {
            #expect(controller.setPersistentSidebarVisible(false))
            #expect(controller.deliverPersistentSidebarVisible(true) == .deferredUntilHostReady)
            #expect(controller.hostModeForTesting == .hidden)
            return
        }
        controller.installCommandHandlers(on: proxy)
        if scenario == "finalized" {
            controller.finalizeOwnedLifecycle()
            #expect(proxy.setPersistentVisible?(false) == .deferredUntilHostReady)
            #expect(!controller.setPersistentSidebarVisible(false))
        } else {
            #expect(proxy.commandHostGeneration == 1)
            #expect(proxy.usableLayoutGeneration == 0)
            #expect(proxy.setPersistentVisible?(true) == .deferredUntilHostReady)
            controller.loadViewIfNeeded()
            controller.view.frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
            controller.view.layoutSubtreeIfNeeded()
            #expect(proxy.usableLayoutGeneration == 1)
            #expect(proxy.setPersistentVisible?(true) == .applied)
            controller.view.layoutSubtreeIfNeeded()
            #expect(proxy.usableLayoutGeneration == 1)
        }
    }
}
