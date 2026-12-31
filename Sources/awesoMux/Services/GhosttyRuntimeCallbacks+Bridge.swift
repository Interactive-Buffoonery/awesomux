import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import UnicodeHygiene
import os

extension GhosttyRuntime {
    nonisolated static func openURLAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        let urlAction = OpenURLAction(action.action.open_url)
        if let view = surfaceView(from: target) {
            let wasLocal = onMainThreadSynchronously {
                view.surface == target.target.surface
                    && view.sessionStore.session(id: view.sessionID)?.layout.pane(id: view.paneID)?.isLocalBrowserSource == true
            }
            Task { @MainActor in
                await openURLAction(urlAction, from: view, localDestination: wasLocal ? nil : .defaultBrowser)
            }
            return true
        }

        // Schemed URLs and absolute schemeless paths resolve synchronously.
        if let url = urlAction.url {
            Task { @MainActor in
                openURL(url)
            }
            return true
        }

        // Relative markdown candidates: bridge panes
        // never emit OSC 7, so libghostty's own pwd resolution
        // (`Surface.resolvePathForOpening`) can't run and it hands us the
        // raw relative string. Resolve against the pane's cwd — queried
        // fresh from the amx daemon for bridge panes, since the stored
        // value is only polled while the pane is selected.
        //
        // Claim the action (return true) even when the payload is dropped.
        // Returning false makes libghostty run its own fallback opener
        // (`Surface.openUrl` → `internal_os.open` → `open <payload>`),
        // which bypasses this allowlist entirely — a rejected scheme or
        // non-markdown path would still launch its handler app.
        return true
    }

    nonisolated static func string(
        pointer: UnsafePointer<CChar>?,
        length: Int
    ) -> String? {
        guard let pointer, length > 0 else {
            return nil
        }

        let data = Data(bytes: pointer, count: length)
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func closeSurface(
        _ userdata: UnsafeMutableRawPointer?,
        processAlive: Bool
    ) {
        guard let userdata else {
            return
        }

        let view = Unmanaged<GhosttySurfaceNSView>
            .fromOpaque(userdata)
            .takeUnretainedValue()

        Task { @MainActor in
            view.closeAfterProcessExit(processAlive: processAlive)
        }
    }

    nonisolated static func surfaceView(from target: ghostty_target_s) -> GhosttySurfaceNSView? {
        guard target.tag == GHOSTTY_TARGET_SURFACE,
            let surface = target.target.surface,
            let userdata = ghostty_surface_userdata(surface)
        else {
            return nil
        }

        return Unmanaged<GhosttySurfaceNSView>
            .fromOpaque(userdata)
            .takeUnretainedValue()
    }
}

/// Latch-style coalescer for libghostty wakeup callbacks. The first wakeup
/// after a quiet period flips `isPending` and runs `operation`; subsequent
/// wakeups are dropped until `clearPending()` is called.
///
/// Correctness depends on a libghostty contract: one `ghostty_app_tick(app)`
/// call drains every event represented by wakeups that arrived since the
/// previous tick. Upstream's macOS reference integration relies on the same
/// drain-on-tick behavior, so this is sound as long as we keep using
/// `ghostty_app_tick` as the work-doing call inside the operation. If a
/// future libghostty release changes that contract, dropped wakeups become
/// dropped work and this coalescer needs revisiting.
///
/// The caller is responsible for invoking `clearPending()` from inside the
/// operation (or its continuation) — preferably *before* doing the work, so a
/// wakeup arriving during the work re-arms the latch and schedules another
/// pass instead of being silently absorbed.
final class GhosttyWakeupCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var isPending = false
    private var pendingSinceUptime: DispatchTime?

    /// Age of the oldest wakeup not yet serviced by a tick, or nil when
    /// none is outstanding. This is the watchdog's staleness signal: an
    /// idle app has no pending wakeup and can never look stale, while a
    /// stuck latch leaves this set and aging. Wakeups dropped by the
    /// latch don't refresh it — staleness must measure the oldest
    /// unserviced wakeup, not the newest. Measured on the suspending
    /// monotonic clock (`DispatchTime`): a wall-clock step can neither
    /// fake staleness nor hide it, and time asleep doesn't count.
    var pendingWakeupAge: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let pendingSinceUptime else { return nil }
        let elapsed =
            DispatchTime.now().uptimeNanoseconds
            - pendingSinceUptime.uptimeNanoseconds
        return TimeInterval(elapsed) / 1_000_000_000
    }

    func schedule(_ operation: () -> Void) {
        lock.lock()
        guard !isPending else {
            lock.unlock()
            return
        }
        isPending = true
        pendingSinceUptime = .now()
        lock.unlock()

        operation()
    }

    func clearPending() {
        lock.lock()
        isPending = false
        pendingSinceUptime = nil
        lock.unlock()
    }
}

func awesoMuxGhosttyWakeup(_ userdata: UnsafeMutableRawPointer?) {
    GhosttyRuntime.wakeup(userdata)
}

func awesoMuxGhosttyAction(
    _ app: ghostty_app_t,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
) -> Bool {
    GhosttyRuntime.action(app, target: target, action: action)
}

func awesoMuxGhosttyReadClipboard(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ state: UnsafeMutableRawPointer,
    _ mimes: UnsafePointer<UnsafePointer<CChar>>,
    _ mimesLen: Int,
    _ list: Bool
) -> ghostty_clipboard_read_result_e {
    GhosttyRuntime.readClipboard(
        userdata,
        location: location,
        state: state,
        mimes: mimes,
        mimesLen: mimesLen,
        list: list
    )
}

func awesoMuxGhosttyConfirmReadClipboard(
    _ userdata: UnsafeMutableRawPointer?,
    _ confirm: UnsafePointer<ghostty_clipboard_confirm_s>,
    _ state: UnsafeMutableRawPointer,
    _ request: ghostty_clipboard_request_e
) {
    GhosttyRuntime.confirmReadClipboard(
        userdata,
        confirm: confirm,
        state: state,
        request: request
    )
}

func awesoMuxGhosttyWriteClipboard(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ content: UnsafePointer<ghostty_clipboard_content_s>,
    _ len: Int,
    _ confirm: Bool
) {
    GhosttyRuntime.writeClipboard(
        userdata,
        location: location,
        content: content,
        len: len,
        confirm: confirm
    )
}

func awesoMuxGhosttyCloseSurface(
    _ userdata: UnsafeMutableRawPointer?,
    _ processAlive: Bool
) {
    GhosttyRuntime.closeSurface(userdata, processAlive: processAlive)
}

extension SwiftUI.EventModifiers {
    func toNSEventModifierFlags() -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.option) { flags.insert(.option) }
        if contains(.control) { flags.insert(.control) }
        return flags
    }
}

// Duplicated (under a distinct name — `onMainThread` collides at module
// scope with `GhosttyClipboardBridge`'s identical `private` declaration once
// this copy is `internal`) from `GhosttyClipboardBridge`'s file-private
// helper of the same shape: both bridge libghostty C callbacks into
// synchronous MainActor work without reopening a pane-repoint gap.
//
// Internal (not `private`) so `ProgressReportPaneRecycleAtomicityTests` can
// exercise the `DispatchQueue.main.sync` fallback branch directly — the
// off-main path this codebase's call-graph analysis says should never fire
// in production, but which still needs to be *known correct* rather than
// merely assumed dead code.
func onMainThreadSynchronously<T: Sendable>(_ work: @MainActor () -> T) -> T {
    if Thread.isMainThread {
        return MainActor.assumeIsolated(work)
    }

    return DispatchQueue.main.sync {
        MainActor.assumeIsolated(work)
    }
}
