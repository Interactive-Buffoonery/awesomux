import AppKit
import AwesoMuxConfig
import DesignSystem
import Foundation
import GhosttyKit
import os
import SwiftUI

extension GhosttyConfigManager {
    /// Outcome of loading one overlay: it applied, it was abandoned silently
    /// (required overlay on a re-apply), or it failed with the verbatim message
    /// the runtime surfaces (required overlay on init).
    enum OverlayLoadOutcome: Equatable {
        case applied
        case abandoned
        case failed(message: String)
    }

    /// `internal` so the fail-closed-on-rejected-overlay behavior can be unit
    /// tested directly with an injected bad key — the one config failure path
    /// reachable in a test. The Bool reports whether the overlay applied, which
    /// is all the best-effort defaults overlay needs.
    @discardableResult
    func loadConfigContents(
        _ contents: String,
        into config: ghostty_config_t,
        filePrefix: String,
        failureMode: ConfigLoadFailureMode
    ) -> Bool {
        loadOverlay(contents, into: config, filePrefix: filePrefix, failureMode: failureMode) == .applied
    }

    // Issue #800 tracks a direct `ghostty_config_load_string`
    // call once libghostty upstream exposes one. The temp-file dance is
    // CWE-377-adjacent and adds two synchronous main-actor disk writes
    // per config build.
    func loadOverlay(
        _ contents: String,
        into config: ghostty_config_t,
        filePrefix: String,
        failureMode: ConfigLoadFailureMode
    ) -> OverlayLoadOutcome {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(filePrefix)-\(UUID().uuidString).conf")

        do {
            try contents.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }

            let firstNewDiagnosticIndex = ghostty_config_diagnostics_count(config)
            url.path.withCString { path in
                ghostty_config_load_file(config, path)
            }
            // `ghostty_config_load_file` returns void; a key it rejects surfaces only
            // as a diagnostic. These overlays are awesoMux-generated (never user
            // config), so any new diagnostic means our own overlay was rejected — fail
            // closed for required overlays so a renamed/removed key (e.g.
            // `clipboard-write`) can't silently fall back to libghostty's default.
            let overlayRejected = logNewConfigDiagnostics(
                config,
                startingAt: firstNewDiagnosticIndex,
                source: filePrefix
            )
            guard overlayRejected else { return .applied }
            return resolveOverlayFailure(
                failureMode,
                source: filePrefix,
                reason: "rejected by libghostty"
            )
        } catch {
            if case .logWarning = failureMode {
                Self.configLoadLogger.warning(
                    "awesoMux Ghostty config load failed source=\(filePrefix, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
            return resolveOverlayFailure(
                failureMode,
                source: filePrefix,
                reason: error.localizedDescription
            )
        }
    }

    private func resolveOverlayFailure(
        _ failureMode: ConfigLoadFailureMode,
        source: String,
        reason: String
    ) -> OverlayLoadOutcome {
        switch Self.overlayFailureResolution(for: failureMode) {
        case .tolerate:
            return .applied
        case .abandon:
            return .abandoned
        case .abandonAndFail:
            return .failed(message: "awesoMux Ghostty config load failed source=\(source): \(reason)")
        }
    }

    /// Logs every diagnostic libghostty appended since `firstNewDiagnosticIndex` and
    /// returns whether any were appended (i.e. whether this overlay was rejected).
    @discardableResult
    private func logNewConfigDiagnostics(
        _ config: ghostty_config_t,
        startingAt firstNewDiagnosticIndex: UInt32,
        source: String
    ) -> Bool {
        let count = ghostty_config_diagnostics_count(config)
        guard count > firstNewDiagnosticIndex else { return false }

        for index in firstNewDiagnosticIndex..<count {
            let diag = ghostty_config_get_diagnostic(config, index)
            let message = String(cString: diag.message)
            Self.configLoadLogger.warning(
                "ghostty config diagnostic source=\(source, privacy: .public) message=\(message, privacy: .public)"
            )
        }
        return true
    }
}
