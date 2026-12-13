import AppKit
import SwiftUI

/// Single-use host for app-owned decisions. The host owns dismissal, including
/// cancellation by the caller and sheets ended externally by the parent.
@MainActor
public final class AwModal: NSPanel {
    public typealias Response = NSApplication.ModalResponse
    private var finished = false
    private var started = false
    private let cancellable: Bool

    public init<Content: View>(
        title: String, cancellable: Bool = true,
        @ViewBuilder content: (@escaping (Response) -> Void) -> Content
    ) {
        self.cancellable = cancellable
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        self.title = title
        setAccessibilityLabel(title)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        let root = content { [weak self] in self?.finish($0) }
        let controller = NSHostingController(rootView: root)
        contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        setContentSize(controller.view.fittingSize)
    }

    override public var canBecomeKey: Bool { true }

    override public func cancelOperation(_ sender: Any?) {
        if cancellable { finish(.cancel) }
    }

    public func finish(_ response: Response) {
        guard !finished else { return }
        finished = true
        if let parent = sheetParent {
            parent.endSheet(self, returnCode: response)
        } else if NSApp.modalWindow === self {
            NSApp.stopModal(withCode: response)
        }
    }

    public func attach(to parent: NSWindow, completion: @escaping (Response) -> Void) {
        guard !started, !finished, parent.isVisible, parent.attachedSheet == nil else {
            completion(.abort)
            return
        }
        started = true
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(.abort) }
        }
        parent.beginSheet(self) { [self] response in
            NotificationCenter.default.removeObserver(observer)
            let result = finished ? response : .abort
            finished = true
            orderOut(nil)
            contentViewController = nil
            completion(result)
        }
    }

    /// For commands that must reach a decision before returning to AppKit.
    public func runAppModal() -> Response {
        guard !started, !finished, NSApp.modalWindow == nil else { return .abort }
        started = true
        center()
        defer {
            finished = true
            orderOut(nil)
            contentViewController = nil
        }
        let response = NSApp.runModal(for: self)
        return finished ? response : .abort
    }

    public func run(on parent: NSWindow?) async -> Response {
        let response = await withTaskCancellationHandler {
            guard !Task.isCancelled, !finished else { return Response.abort }
            if let parent {
                return await withCheckedContinuation { continuation in
                    attach(to: parent) { continuation.resume(returning: $0) }
                }
            }
            return runAppModal()
        } onCancel: {
            Task { @MainActor in self.finish(.abort) }
        }
        return Task.isCancelled ? .abort : response
    }
}
