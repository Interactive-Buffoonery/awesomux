import AppKit
import ApplicationServices
import AwesoMuxBridgeHelperSupport
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxTestSupport
import DesignSystem
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

extension RemoteBrowserE2ETests {
    @MainActor
    struct PromptAccessibility {
        private let app = AXUIElementCreateApplication(getpid())
        private let attribute = "AXEnhancedUserInterface" as CFString

        var isEnhanced: Bool? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, attribute, &value) == .success else { return nil }
            return value as? Bool
        }

        func setEnhanced(_ enabled: Bool) {
            // AppKit can apply this attribute and return .notImplemented. Verify by reading it back.
            AXUIElementSetAttributeValue(app, attribute, enabled ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }

    @MainActor
    func requireSheet(on window: NSWindow, excluding oldSheet: NSWindow? = nil) async throws -> NSWindow {
        let appeared = await waitUntilEventually(deadline: .seconds(8)) {
            guard let sheet = window.attachedSheet else { return false }
            return oldSheet.map { sheet !== $0 } ?? true
        }
        guard appeared, let sheet = window.attachedSheet,
            oldSheet.map({ sheet !== $0 }) ?? true
        else {
            Issue.record("browser prompt did not appear")
            throw BrowserE2EError.promptMissing
        }
        // The sheet attaches before SwiftUI lays out its accessibility elements.
        let ready = await waitUntilEventually(deadline: .seconds(3)) {
            sheet.contentView?.layoutSubtreeIfNeeded()
            sheet.contentView?.displayIfNeeded()
            return self.findButton("Cancel", in: sheet) != nil
        }
        try #require(ready, "Browser prompt did not expose its controls")
        return sheet
    }

    @MainActor
    func requireSheetDismissal(_ sheet: NSWindow, on window: NSWindow) async throws {
        let dismissed = await waitUntilEventually(deadline: .seconds(5)) {
            window.attachedSheet !== sheet
        }
        guard dismissed else {
            Issue.record("browser prompt did not finish dismissing")
            throw BrowserE2EError.promptDidNotDismiss
        }
    }

    @MainActor
    func clickButton(_ title: String, in sheet: NSWindow) throws {
        let button = try #require(findButton(title, in: sheet))
        let pressed = (button as AnyObject).accessibilityPerformPress?()
        try #require(pressed == true)
    }

    @MainActor
    func assertPromptButtonsAreInsideSheet(in sheet: NSWindow) throws {
        for title in ["Cancel", "Open Link", "Copy Link"] {
            let button = try #require(findButton(title, in: sheet))
            let frame = try #require(attribute(button, "accessibilityFrame") as? NSValue).rectValue
            let enabled = attribute(button, "isAccessibilityEnabled") as? Bool
            try #require(enabled == true && !frame.isEmpty && sheet.frame.contains(frame))
        }
    }

    @MainActor
    func findButton(_ title: String, in element: Any?) -> NSObject? {
        guard let node = element as? NSObject else { return nil }
        if attribute(node, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
            attribute(node, "accessibilityLabel") as? String == title || attribute(node, "accessibilityTitle") as? String == title
        {
            return node
        }
        for child in attribute(node, "accessibilityChildren") as? [Any] ?? [] {
            if let match = findButton(title, in: child) { return match }
        }
        return nil
    }

    // SwiftUI nodes implement the selectors without declaring NSAccessibilityProtocol conformance.
    @MainActor
    private func attribute(_ node: NSObject, _ key: String) -> Any? {
        guard node.responds(to: NSSelectorFromString(key)) else { return nil }
        return node.value(forKey: key)
    }

    @MainActor
    func saveScreenshot(of window: NSWindow, to url: URL) throws {
        guard let view = window.contentView else { throw BrowserE2EError.screenshotFailed }
        try saveScreenshot(of: view, to: url)
    }

    @MainActor
    func saveScreenshot(of view: NSView, to url: URL) throws {
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { throw BrowserE2EError.screenshotFailed }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            throw BrowserE2EError.screenshotFailed
        }
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    func saveEnlargedTextPrompt(source: String, url: URL, to artifact: URL) throws {
        let view = NSHostingView(
            rootView: RemoteBrowserPromptView(
                source: source,
                url: url,
                warning: nil,
                choice: RemoteBrowserPromptChoice(),
                canRemember: true
            )
            .environment(\.dynamicTypeSize, .accessibility3)
            .awTextScale(1.35)
        )
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        view.layoutSubtreeIfNeeded()
        try saveScreenshot(of: view, to: artifact)
    }
}
