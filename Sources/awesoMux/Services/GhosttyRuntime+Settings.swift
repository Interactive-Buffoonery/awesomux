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
    struct BridgeAttachPreflightEntry {
        let preflight: BridgeAttachPreflight
        var accessGeneration: UInt64
    }

    func applyTerminalAppearance(_ preferences: TerminalAppearancePreferences) {
        guard let app else {
            #if DEBUG
                Self.logger.debug("applyTerminalAppearance skipped: app not initialized")
            #endif
            return
        }
        guard
            let config = makeGhosttyConfig(
                terminalAppearance: preferences,
                reportFailures: false
            )
        else {
            #if DEBUG
                Self.logger.debug("applyTerminalAppearance skipped: config build returned nil")
            #endif
            return
        }

        defer { ghostty_config_free(config) }
        logTerminalDiagnosticsAppearance(
            event: "runtime-apply-appearance",
            preferences: preferences
        )
        ghostty_app_update_config(app, config)
        for surfaceView in surfaceViews.values {
            surfaceView.applyTerminalBackstopBackgroundColor()
        }
        applyTerminalColorScheme(preferences.terminalColorScheme)
    }

    enum ConfigurationReloadResult: Equatable {
        case applied(diagnostics: [String])
        case unavailable
        case unableToBuild
    }

    func applyTerminalSettings() {
        _ = reloadGhosttyConfiguration()
    }

    /// Updates existing surfaces without replacing the runtime or its clients.
    /// Presentation belongs to the app command; settings observers stay silent.
    func reloadGhosttyConfiguration() -> ConfigurationReloadResult {
        guard let app else { return .unavailable }
        guard
            let config = makeGhosttyConfig(
                terminalAppearance: terminalAppearanceProvider(),
                reportFailures: false
            )
        else {
            return .unableToBuild
        }

        defer { ghostty_config_free(config) }
        let diagnostics = GhosttyConfigManager.diagnostics(from: config)
        ghostty_app_update_config(app, config)
        for surfaceView in surfaceViews.values {
            surfaceView.applyTerminalBackstopBackgroundColor()
        }
        return .applied(diagnostics: diagnostics)
    }

    func configureOutputMarksAttentionProvider(
        _ provider: @escaping @MainActor () -> Bool
    ) {
        outputMarksAttentionProvider = provider
    }

    func configureClipboardWritePolicyProvider(
        _ provider: @escaping @MainActor () -> TerminalConfig.ClipboardWritePolicy
    ) {
        clipboardWritePolicyProvider = provider
    }

    func configureConfirmClipboardReadProvider(
        _ provider: @escaping @MainActor () -> Bool
    ) {
        confirmClipboardReadProvider = provider
    }

    func configureCopyOnSelectProvider(
        _ provider: @escaping @MainActor () -> TerminalConfig.CopyOnSelect
    ) {
        copyOnSelectProvider = provider
    }

    func configureCommandBridgeEnabledProvider(
        _ provider: @escaping @MainActor () -> Bool
    ) {
        commandBridgeEnabledProvider = provider
    }

    /// Live agent-integrations settings, read off the SwiftUI store the same way
    /// `commandBridgeEnabledProvider` reads the command-bridge toggle. Feeds per-event consent
    /// the read-model adapter evaluates at apply time (never a spawn-time snapshot).
    func configureAgentIntegrationsProvider(
        _ provider: @escaping @MainActor () -> AgentIntegrationsConfig
    ) {
        agentIntegrationsProvider = provider
    }

    @MainActor
    var agentIntegrations: AgentIntegrationsConfig {
        agentIntegrationsProvider()
    }

    /// The long-lived attach preflight for a remote bridge session, created on
    /// first attach and reused across every reattach (its `current` listener is
    /// the make-before-break handle). Built with the session-bound `makeListener`
    /// that stands up the supervisor/coordinator trio.
    @MainActor
    func bridgeAttachPreflight(
        for session: TerminalSessionID,
        paneID: TerminalPane.ID,
        workspaceSessionID: TerminalSession.ID,
        sessionStore: SessionStore
    ) -> BridgeAttachPreflight {
        if var existing = bridgeAttachPreflights[session] {
            existing.accessGeneration &+= 1
            bridgeAttachPreflights[session] = existing
            return existing.preflight
        }

        let preflight =
            bridgeAttachPreflightFactoryOverride?(session)
            ?? BridgeAttachPreflight(
                ledger: bridgeSocketLedger,
                makeListener: makeBridgeListener(
                    paneID: paneID,
                    workspaceSessionID: workspaceSessionID,
                    sessionStore: sessionStore
                ),
                stageGeneration: { [weak self] request, channel, listener, terminationBarrier in
                    await self?.bridgeGenerationRegistry?.stageForTermination(
                        BridgeGenerationRegistry.Generation(
                            controlPath: request.controlPath,
                            remote: request.remote,
                            channel: channel,
                            shutdown: listener.shutdown,
                            terminationBarrier: terminationBarrier
                        )
                    )
                },
                unstageGeneration: { [weak self] token in
                    await self?.bridgeGenerationRegistry?.discardStaged(token: token)
                }
            )
        bridgeAttachPreflights[session] = BridgeAttachPreflightEntry(
            preflight: preflight,
            accessGeneration: 1
        )
        return preflight
    }

    /// Retires a session's preflight on genuine close / re-point. The entry stays
    /// addressable until cancellation fully unwinds so a same-session recreation
    /// cannot create a second actor that races the shared ledger/state-file path.
    @MainActor
    func forgetBridgeAttachPreflight(for session: TerminalSessionID) {
        guard let retiring = bridgeAttachPreflights[session] else { return }
        Task { @MainActor [weak self] in
            guard
                let current = self?.bridgeAttachPreflights[session],
                current.preflight === retiring.preflight,
                current.accessGeneration == retiring.accessGeneration
            else {
                return
            }
            let canRemove = await retiring.preflight.cancelAndRetireIfIdle()
            guard
                canRemove,
                let current = self?.bridgeAttachPreflights[session],
                current.preflight === retiring.preflight,
                current.accessGeneration == retiring.accessGeneration
            else {
                return
            }
            self?.bridgeAttachPreflights.removeValue(forKey: session)
        }
    }

    /// Removes the live generation synchronously before retiring its preflight.
    /// The extracted generation remains captured by the asynchronous teardown,
    /// so a same-session replacement can register without orphaning the old
    /// listener when the preflight entry retires first.
    @MainActor
    func retireBridgeAttachPreflightAndGeneration(for session: TerminalSessionID) {
        let registry = bridgeGenerationRegistry
        let generation = registry?.takeGeneration(for: session)
        forgetBridgeAttachPreflight(for: session)
        guard let registry, let generation else { return }
        Task { await registry.tearDownExtracted(generation, for: session) }
    }

    /// Registers the closure that `openURL` calls when it detects a
    /// `file://*.md` link. `AppDelegate.bind` wires this to
    /// `sessionStore.openDocumentPane(fileURL:in:)` so the link opens
    /// in the active session without the runtime holding a direct store reference.
    /// Pass `nil` to clear the handler (e.g. on teardown).
    @MainActor
    func configureOpenDocumentHandler(_ handler: (@MainActor (URL) -> Void)?) {
        Self.setOpenDocumentHandler(handler)
    }

    /// Resolved at the moment the bell action handler decides whether
    /// to mark needs-attention. Exposed as a read-only main-actor
    /// property so the static C-callback can route through the surface
    /// view's runtime ref without bridging a `self` capture into the
    /// nonisolated callback.
    @MainActor
    var shouldOutputMarkAttention: Bool {
        outputMarksAttentionProvider()
    }

    @MainActor
    var clipboardWritePolicy: TerminalConfig.ClipboardWritePolicy {
        clipboardWritePolicyProvider()
    }

    @MainActor
    var shouldConfirmClipboardRead: Bool {
        confirmClipboardReadProvider()
    }

    @MainActor
    var isCommandBridgeEnabled: Bool {
        commandBridgeEnabledProvider()
    }

    func applyTerminalColorScheme(
        _ colorScheme: TerminalAppearancePreferences.TerminalColorScheme
    ) {
        guard let app else {
            return
        }

        let ghosttyColorScheme = Self.ghosttyColorScheme(for: colorScheme)
        logTerminalDiagnosticsColorScheme(
            target: "app-and-surfaces",
            colorScheme: colorScheme,
            surfaceCount: surfaceViews.count
        )
        ghostty_app_set_color_scheme(app, ghosttyColorScheme)
        for surfaceView in surfaceViews.values {
            surfaceView.applyTerminalColorScheme(ghosttyColorScheme)
        }
    }
}
