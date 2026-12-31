import AppKit

/// Require deliberate focus via `focusPermissionPrompt` before ⌘Return
/// or the physical A key can allow, or Escape can deny. Bare Return and
/// keypad Enter remain unbound even with focus.
enum BridgePermissionPromptKey {
    enum Action: Equatable {
        case allow
        case deny
    }

    static func action(
        forKeyCode keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags = [],
        focused: Bool = false
    ) -> Action? {
        switch keyCode {
        case 53 where focused:  // Escape — focused only
            return .deny
        case 36 where focused && modifierFlags.contains(.command):  // ⌘Return, focused only
            return .allow
        case 0 where focused && modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]):
            // The physical A-position key (keyCode, not character), focused
            // only. Deliberately position-based, not `charactersIgnoringModifiers
            // == "a"`: a keyCode is present on every layout, so this secondary
            // shortcut stays available on Cyrillic/Greek/CJK layouts whose
            // A-position key emits no "a" at all. The cost is that on AZERTY the
            // mnemonic sits under the physically-A key (their Q), which is
            // acceptable — ⌘Return is the layout-independent primary Allow path,
            // and this arm is gated behind deliberate prompt focus regardless.
            return .allow
        default:
            return nil
        }
    }
}

/// Owns the scoped local `NSEvent` key monitor's lifetime. Installed only while
/// the banner is deliberately focused; removed on unfocus/disappear. A separate
/// object (not a raw `@State Any?`) so start/stop are explicit and idempotent.
@MainActor
final class BridgePermissionKeyMonitor {
    /// `nonisolated(unsafe)` so the best-effort `deinit` (nonisolated) can read
    /// it. The token is an opaque AppKit monitor handle touched only on main; the
    /// unsafety is confined to handing it straight back to `removeMonitor`.
    nonisolated(unsafe) private var token: Any?
    /// Held weakly so a monitor that outlives view cleanup (SwiftUI does not
    /// guarantee `onDisappear` on every teardown path) neither retains the
    /// coordinator nor denies Escape app-wide — a leaked monitor stays inert.
    private weak var coordinator: BridgePermissionCoordinator?

    var isMonitoring: Bool { token != nil }

    func updateFocus(
        _ region: BridgePermissionPromptFocusRegion?,
        coordinator: BridgePermissionCoordinator
    ) {
        guard region != nil else {
            stop()
            coordinator.clearPromptFocus()
            return
        }
        // Moving between the banner and its consent fields preserves the
        // existing deliberate focus grant; entering them cannot create one.
        if self.coordinator !== coordinator {
            start(coordinator: coordinator)
        }
    }

    func start(coordinator: BridgePermissionCoordinator) {
        stop()
        self.coordinator = coordinator
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let coordinator = self.coordinator else {
                // Torn down but the monitor outlived cleanup: pass the event
                // through and self-remove so a leak can't keep intercepting keys.
                self?.stop()
                return event
            }
            switch BridgePermissionPromptKey.action(
                forKeyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                focused: coordinator.promptFocused
            ) {
            case .deny:
                coordinator.denyActive()
                return nil  // consume Escape so it doesn't also reach the terminal
            case .allow:
                coordinator.allowActive()
                return nil  // consume ⌘⏎/A so it doesn't also reach the terminal
            case nil:
                return event  // pass everything else through untouched
            }
        }
    }

    func stop() {
        coordinator = nil
        if let token {
            NSEvent.removeMonitor(token)
        }
        token = nil
    }

    deinit {
        // Best-effort net; `.onDisappear`/unfocus is the primary cleanup and a
        // leaked monitor is already inert (weak coordinator). `removeMonitor` is
        // main-thread API, so hop when a `@MainActor` deinit runs off-main. The
        // token is an opaque AppKit handle — `nonisolated(unsafe)` launders it
        // across the boundary; it is only ever handed straight back to AppKit.
        guard let handle = token else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(handle)
        } else {
            DispatchQueue.main.async { NSEvent.removeMonitor(handle) }
        }
    }
}
