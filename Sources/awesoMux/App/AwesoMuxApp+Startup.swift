import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    static func removeLegacyAnalytics(in supportDirectoryURL: URL) {
        // Detached so synchronous file removal does not inherit MainActor;
        // capture the actor-isolated static logger first because Logger is Sendable.
        let logger = Self.logger
        Task.detached(priority: .utility) {
            do {
                try LegacyAnalyticsCleanup.removeData(in: supportDirectoryURL)
            } catch {
                logger.error("failed to remove legacy analytics data: \(error)")
            }
        }
    }

    static func initialPreferences(_ appSettingsStore: AppSettingsStore) -> TerminalAppearancePreferencesCache {
        let terminalAppearancePreferencesCache = TerminalAppearancePreferencesCache()
        let initialAppearance = appSettingsStore.appearance.value
        let persistedTerminalAppearance = TerminalAppearancePreferences(
            appearance: initialAppearance,
            effectiveTheme: terminalEffectiveTheme(for: initialAppearance)
        )
        terminalAppearancePreferencesCache.update(persistedTerminalAppearance)
        return terminalAppearancePreferencesCache
    }

    static func restoreSessions(
        _ appSettingsStore: AppSettingsStore, coordinator remoteMarkdownRefreshCoordinator: RemoteMarkdownRefreshCoordinator
    ) -> SessionPersistence.LoadResult {
        let loadResult: SessionPersistence.LoadResult
        if appSettingsStore.general.value.restoreWorkspaces {
            loadResult = SessionPersistence.load()
            // Seed saved-copy banners before views mount, or fetch when opted in.
            RemoteMarkdownTabRefresh.scheduleRestoreRefresh(
                for: loadResult.store,
                automaticallyRefresh: appSettingsStore.general.value.refreshRemoteMarkdownOnLaunch,
                coordinator: remoteMarkdownRefreshCoordinator
            )
        } else {
            let store = SessionStore()
            SessionPersistence.scheduleGeneratedDocumentPrune(keeping: store)
            loadResult = SessionPersistence.LoadResult(store: store, recoveryWarning: nil)
        }
        return loadResult
    }

    static func recordRestore(_ loadResult: SessionPersistence.LoadResult, events diagnosticEvents: LocalDiagnosticEventRecorder) {
        if let warning = loadResult.recoveryWarning {
            switch warning.kind {
            case .archivedSnapshot, .snapshotConflict:
                diagnosticEvents.record(.restoreArchived)
            case .sanitizedRestore:
                diagnosticEvents.record(.restoreSanitized)
            }
        }
    }

    static func initialTour() -> FirstRunTourController {
        // Recorded on first launch only; a config created later never brings Welcome back.
        let ghosttyEnvironment = GhosttyConfigEnvironment.snapshot()
        return FirstRunTourController(
            hasGhosttyConfig: FirstRunTourPolicy.hasGhosttyConfig(
                detectedNow: ghosttyEnvironment.userXDGConfigExists
                    || ghosttyEnvironment.userAppSupportConfigExists))
    }

    static func makeRuntime(
        _ appSettingsStore: AppSettingsStore, preferences terminalAppearancePreferencesCache: TerminalAppearancePreferencesCache,
        events diagnosticEvents: LocalDiagnosticEventRecorder
    ) -> GhosttyRuntime {
        GhosttyRuntime(
            terminalAppearanceProvider: {
                let appearance = appSettingsStore.appearance.value
                return terminalAppearancePreferencesCache.preferences(
                    for: appearance,
                    fallbackEffectiveTheme: terminalEffectiveTheme(for: appearance)
                )
            },
            initialClipboardWritePolicy: appSettingsStore.terminal.value.clipboardWritePolicy,
            initialConfirmClipboardRead: appSettingsStore.terminal.value.confirmClipboardRead,
            initialCopyOnSelect: appSettingsStore.terminal.value.copyOnSelect,
            initialCommandBridgeEnabled: appSettingsStore.terminal.value.commandBridgeEnabled,
            diagnosticEventHandler: { diagnosticEvents.record($0) }
        )
    }
}
