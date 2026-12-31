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
    #if DEBUG
        nonisolated static let logger = Logger(
            subsystem: "com.interactivebuffoonery.awesomux",
            category: "GhosttyRuntimeMemory"
        )
    #endif

    nonisolated static let configEnvironmentLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "GhosttyConfigEnvironment"
    )

    nonisolated private static let terminalDiagnosticsLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "TerminalDiagnostics"
    )

    nonisolated private static let terminalDiagnosticsEnabled =
        TerminalDiagnosticsConfiguration.isEnabled()

    func logTerminalDiagnosticsAppearance(
        event: String,
        preferences: TerminalAppearancePreferences
    ) {
        guard Self.terminalDiagnosticsEnabled else { return }

        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=\(event, privacy: .public) \
            \(preferences.diagnosticSummary.logFields, privacy: .public)
            """
        )
    }

    func logTerminalDiagnosticsSurfaceSpawn(
        terminalAppearance: TerminalAppearancePreferences,
        environment: [String: String]
    ) {
        guard Self.terminalDiagnosticsEnabled else { return }

        let environmentSnapshot = TerminalDiagnosticEnvironmentSnapshot(environment: environment)
        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=surface-spawn \
            \(terminalAppearance.diagnosticSummary.logFields, privacy: .public) \
            \(environmentSnapshot.logFields, privacy: .public)
            """
        )
    }

    func logTerminalDiagnosticsColorScheme(
        target: String,
        colorScheme: TerminalAppearancePreferences.TerminalColorScheme,
        surfaceCount: Int
    ) {
        guard Self.terminalDiagnosticsEnabled else { return }

        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=color-scheme-apply \
            target=\(target, privacy: .public) \
            scheme=\(Self.logValue(for: colorScheme), privacy: .public) \
            surface_count=\(surfaceCount, privacy: .public)
            """
        )
    }

    private static func logValue(
        for colorScheme: TerminalAppearancePreferences.TerminalColorScheme
    ) -> String {
        switch colorScheme {
        case .light: "light"
        case .dark: "dark"
        }
    }

    static func ghosttyColorScheme(
        for colorScheme: TerminalAppearancePreferences.TerminalColorScheme
    ) -> ghostty_color_scheme_e {
        switch colorScheme {
        case .light: GHOSTTY_COLOR_SCHEME_LIGHT
        case .dark: GHOSTTY_COLOR_SCHEME_DARK
        }
    }

    #if DEBUG
        /// Logs cache activity and memory usage, marking unavailable memory samples explicitly.
        func logSurfaceCacheEvent(
            _ event: String,
            sessionID: TerminalSession.ID? = nil,
            paneID: TerminalPane.ID? = nil
        ) {
            let session = sessionID?.uuidString ?? "-"
            let pane = paneID?.uuidString ?? "-"
            let memory = ProcessMemorySnapshot.capture()
            let snapshotOK = memory != nil

            Self.logger.debug(
                """
                surface-cache event=\(event, privacy: .public) \
                session=\(session, privacy: .public) \
                pane=\(pane, privacy: .public) \
                surfaces=\(self.surfaceViews.count, privacy: .public) \
                snapshot_ok=\(snapshotOK, privacy: .public) \
                resident_bytes=\(memory?.residentBytes ?? 0, privacy: .public) \
                phys_footprint_bytes=\(memory?.physFootprintBytes ?? 0, privacy: .public)
                """
            )
        }

    #endif
}
extension GhosttyRuntime {
    // Recovery uses reload(), which tears down every open pane.
    // This watchdog only detects wedges where a wakeup arrives
    // but its tick Task cannot run while the watchdog's main-queue timer
    // still can (stuck coalescer latch, priority inversion) — a wedge
    // that blocks the main thread itself (the original #562
    // system-freeze) is undetectable here, as is a background loop that
    // dies and stops producing wakeups entirely.
    // reload()'s efficacy against a genuine libxev wedge is also
    // unverified (no safe way to test without deliberately reproducing
    // a system freeze).
    static let eventLoopWedgeAlertBody = String(
        localized: "awesoMux's terminal engine has stopped responding. Restarting it will reload all open panes.",
        comment: "Body text for the alert offering to recover from a wedged terminal event loop"
    )

    private static let wedgeLogger = Logger(
        subsystem: "awesomux.ghostty",
        category: "event-loop-watchdog"
    )

    func presentEventLoopWedgeAlert() {
        Self.wedgeLogger.fault("event loop wedge detected; presenting restart alert")
        // Restart tears down every open pane, so it must not be the
        // Return-key default — same hazard the quit-risk alert guards.
        let restart = NSAlert.confirmDestructive(
            title: String(
                localized: "Terminal Engine Unresponsive",
                comment: "Title for the alert offering to recover from a wedged terminal event loop"
            ),
            body: Self.eventLoopWedgeAlertBody,
            keyboardHint: String(
                localized: "Press ⌘Return to restart. Esc dismisses.",
                comment: "Keyboard hint on the wedged terminal event loop alert"
            ),
            destructiveTitle: String(
                localized: "Restart Terminal Engine",
                comment: "Button: recover from a wedged terminal event loop by reloading it"
            ),
            cancelTitle: String(
                localized: "Not Now",
                comment: "Button: dismiss the wedged terminal event loop alert without acting"
            )
        )
        if restart {
            Self.wedgeLogger.fault("user chose restart; reloading terminal engine")
            reload()
        }
    }
}
