import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import os

extension GhosttyRuntime {
    enum Readiness: String {
        case uninitialized
        case ready
        case failed
    }

    private static var didInitializeProcess = false
    private static var didLogConfigEnvironment = false

    var version: String {
        GhosttyRuntimeProbe.linkedVersion
    }

    var isReady: Bool {
        readiness == .ready
    }

    func tick() {
        guard let app else {
            return
        }

        ghostty_app_tick(app)
        eventLoopWatchdog?.recordTick()
    }

    func reload() {
        // Closing an exited pane can evict its cached view. Finish those
        // decisions before discarding the rest of the surfaces.
        for view in Array(surfaceViews.values) {
            view.commandBridgeEnactor.finishCleanExitWatchDrain()
        }
        if scrollbackReadCoordinator.deferReload(operation: { [self] in reload() }) {
            discardAllSurfaces()
            return
        }

        #if DEBUG
            logSurfaceCacheEvent("reload-start")
        #endif
        performanceSampler.stop()
        eventLoopWatchdog?.stop()
        eventLoopWatchdog = nil
        // The coalescer outlives the reload; without this, the next
        // watchdog inherits the stale pending wakeup that triggered the
        // restart and can false-refire on its first poll.
        wakeupCoalescer.clearPending()
        discardAllSurfaces()
        unregisterApplicationInputObservers()
        // Clear the document handler on reload so a stale closure can't route
        // file:// links to a store that no longer matches the new runtime state.
        Self.setOpenDocumentHandler(nil)

        if let app {
            ghostty_app_free(app)
            self.app = nil
        }

        if let config {
            ghostty_config_free(config)
            self.config = nil
        }

        resetConfigurationState()
        initialize()
        #if DEBUG
            logSurfaceCacheEvent("reload-finish")
        #endif
    }

    func initialize() {
        guard Self.initializeProcess() else {
            fail("ghostty_init failed")
            return
        }

        let terminalAppearance = terminalAppearanceProvider()
        logTerminalDiagnosticsAppearance(
            event: "runtime-initialize",
            preferences: terminalAppearance
        )
        guard
            let config = makeGhosttyConfig(
                terminalAppearance: terminalAppearance,
                reportFailures: true
            )
        else {
            return
        }

        var runtimeConfig = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: awesoMuxGhosttyWakeup,
            action_cb: awesoMuxGhosttyAction,
            read_clipboard_cb: awesoMuxGhosttyReadClipboard,
            confirm_read_clipboard_cb: awesoMuxGhosttyConfirmReadClipboard,
            write_clipboard_cb: awesoMuxGhosttyWriteClipboard,
            close_surface_cb: awesoMuxGhosttyCloseSurface
        )

        guard let app = ghostty_app_new(&runtimeConfig, config) else {
            ghostty_config_free(config)
            fail("ghostty_app_new failed")
            return
        }

        self.config = config
        self.app = app
        ghostty_app_set_focus(app, NSApp.isActive)
        registerApplicationInputObservers()
        // Applies the color scheme to the `app` handle now. The
        // `surfaceViews` loop inside `applyTerminalColorScheme` is a no-op
        // on first init because no surface can exist until `readiness`
        // flips to `.ready` below — keep this call ahead of the readiness
        // change so the app handle always has a scheme set before the
        // first surface spawns.
        applyTerminalColorScheme(terminalAppearance.terminalColorScheme)
        markRuntimeReady()
        startRuntimeMonitoring()
    }

    private func startRuntimeMonitoring() {
        eventLoopWatchdog = GhosttyEventLoopWatchdog(
            faultSource: eventLoopFaultSource,
            pendingWakeupAge: { [wakeupCoalescer] in
                wakeupCoalescer.pendingWakeupAge
            },
            onWedgeDetected: { [weak self] in
                self?.presentEventLoopWedgeAlert()
            }
        )
        eventLoopWatchdog?.start()
        diagnosticEventHandler(hasCompletedInitialization ? .terminalReloaded : .terminalReady)
        hasCompletedInitialization = true
        logConfigEnvironmentOnce()
        performanceSampler.startIfRequested { [weak self] in
            self?.surfaceViews.count ?? -1
        }
    }

    private func registerApplicationInputObservers() {
        unregisterApplicationInputObservers()

        let center = NotificationCenter.default
        applicationInputObserverTokens = [
            center.addObserver(
                forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.keyboardSelectionDidChange()
                }
            },
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applicationDidBecomeActive()
                }
            },
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applicationDidResignActive()
                }
            },
        ]
    }

    func unregisterApplicationInputObservers() {
        guard !applicationInputObserverTokens.isEmpty else {
            return
        }

        let center = NotificationCenter.default
        for token in applicationInputObserverTokens {
            center.removeObserver(token)
        }
        applicationInputObserverTokens.removeAll()
    }

    private func applicationDidBecomeActive() {
        guard let app else {
            return
        }

        ghostty_app_set_focus(app, true)
        // Returning to the Mac does not change the first responder.
        (NSApp.keyWindow?.firstResponder as? GhosttySurfaceNSView)?.nudgeAmxAttachAttention()
    }

    private func applicationDidResignActive() {
        guard let app else {
            return
        }

        ghostty_app_set_focus(app, false)
    }

    private func keyboardSelectionDidChange() {
        guard let app else {
            return
        }

        ghostty_app_keyboard_changed(app)
    }

    // Emitted once per process lifetime so per-capture interpretation
    // (INT-397) can record which side of the user-config override the
    // run was on without DEBUG-only diagnostics. `reload()` calls
    // `initialize()` again; we deliberately do NOT re-snapshot on
    // reload — capture protocols treat this line as a startup-only
    // marker. If user-config existence changes mid-session (rare), the
    // operator should relaunch awesoMux before the next capture rather
    // than rely on a stale log line. Trading per-reload log spam for a
    // possibly-stale field is the conscious choice; keep the guard.
    private func logConfigEnvironmentOnce() {
        guard !Self.didLogConfigEnvironment else { return }
        Self.didLogConfigEnvironment = true
        let env = GhosttyConfigEnvironment.snapshot()
        Self.configEnvironmentLogger.info(
            "ghostty-config-env \(env.logFields, privacy: .public)"
        )
    }

    /// Builds a finalized libghostty config via `GhosttyConfigManager`, applying
    /// the side effects the manager deliberately leaves to the coordinator:
    /// adopting the resolved background color (kept untouched when the config
    /// omits the key) and, on init, failing the runtime with the manager's
    /// verbatim message. Ownership of the returned config transfers to the caller.
    func makeGhosttyConfig(
        terminalAppearance: TerminalAppearancePreferences,
        reportFailures: Bool
    ) -> ghostty_config_t? {
        let manager = GhosttyConfigManager(
            clipboardWritePolicy: clipboardWritePolicyProvider(),
            confirmClipboardRead: confirmClipboardReadProvider(),
            copyOnSelect: copyOnSelectProvider(),
            terminalAppearance: terminalAppearance
        )
        switch manager.build(reportFailures: reportFailures) {
        case let .built(config, backgroundColor):
            recordConfiguration(config, backgroundColor: backgroundColor)
            logMenuBindingCollisionsIfAny(config: config)
            return config
        case let .failed(message):
            fail(message)
            return nil
        case .abandonedSilently:
            return nil
        }
    }

    // `internal` (not `private`) so `@testable` tests that need libghostty
    // initialized — `ghostty_config_new` segfaults otherwise — can run the
    // process-wide latch directly instead of constructing and discarding a
    // whole runtime just for the side effect. Idempotent.
    @discardableResult
    @MainActor
    static func initializeProcess() -> Bool {
        guard !didInitializeProcess else {
            return true
        }

        let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        didInitializeProcess = result == GHOSTTY_SUCCESS
        return didInitializeProcess
    }
}
