import AppKit
import SwiftUI

/// SwiftUI default shortcuts alone miss keypad Enter. Scope this monitor to
/// the view's own key window, including when the card is part of a form.
public struct AwDecisionKeys: NSViewRepresentable {
    let confirm: () -> Void
    let cancel: () -> Void

    public init(confirm: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.confirm = confirm
        self.cancel = cancel
    }

    public func makeNSView(context: Context) -> Monitor {
        let view = Monitor()
        view.actions = self
        return view
    }

    public func updateNSView(_ view: Monitor, context: Context) {
        view.actions = self
    }

    public static func dismantleNSView(_ view: Monitor, coordinator: ()) {
        view.stop()
    }

    public final class Monitor: NSView {
        fileprivate var actions: AwDecisionKeys?
        private var token: Any?

        override public func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let window, event.window === window, window.isKeyWindow,
                        window.attachedSheet == nil, let actions,
                        [36, 76, 53].contains(event.keyCode)
                    else { return event }
                    guard !event.isARepeat else { return nil }
                    if AwKeyboardAcceptChord.isKeyboardAcceptKeyDown(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                        actions.confirm()
                    } else {
                        actions.cancel()
                    }
                    return nil
                }
            }
        }

        fileprivate func stop() {
            if let token { NSEvent.removeMonitor(token) }
            token = nil
        }
    }
}
