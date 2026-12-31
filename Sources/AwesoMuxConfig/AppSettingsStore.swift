import Foundation
import Observation

/// Persistence coordinator + per-section observable façade.
///
/// Holds one `@Observable` slice per section (general / appearance /
/// notifications / agents / keyboard / workspaces / advanced) so SwiftUI views can
/// depend on the section they actually read instead of invalidating
/// across the whole settings tree on any change. Coordinates file I/O
/// (bootstrap, save, watcher reload) and exposes the composed
/// `AwesoMuxConfig` as a computed property for back-compat with code that
/// wants the whole-tree view.
@MainActor
@Observable
public final class AppSettingsStore {
    public let general: GeneralStore
    public let appearance: AppearanceStore
    public let notifications: NotificationStore
    public let agents: AgentStore
    public let agentIntegrations: AgentIntegrationsStore
    public let keyboard: KeyboardStore
    public let terminal: TerminalStore
    public let workspaces: WorkspaceStore
    public let advanced: AdvancedStore

    public private(set) var loadSource: ConfigLoadSource?
    public private(set) var latestError: AppSettingsStoreError?
    public private(set) var isDiskConfigInvalid: Bool
    public private(set) var isExternalReloadPending: Bool

    public let configURL: URL

    private let fileStore: ConfigFileStore
    /// Test seam for the save path; production always writes through
    /// `fileStore.save`. Kept as a closure instead of a protocol because
    /// save failure is the only behavior tests need to fake.
    @ObservationIgnored var saveToDisk: (AwesoMuxConfig) throws(ConfigFileStoreError) -> Void
    private let legacySnapshotProvider: () -> LegacySettingsSnapshot?
    private let diagnosticEventHandler: (AppSettingsDiagnosticEvent) -> Void
    private let watchDebounceNanoseconds: UInt64
    @ObservationIgnored private var watchGeneration = UUID()
    @ObservationIgnored private var watcher: ConfigDirectoryWatcher?
    @ObservationIgnored private var watchedReloadTask: Task<Void, Never>?
    /// Tracks `unknownTopLevelTables` from the most recently observed
    /// disk state so persists from section updates round-trip extras.
    @ObservationIgnored private var unknownTopLevelTables: [String: String] = [:]
    /// Same pass-through for unknown owned-section body lines. Without this, a
    /// UI settings change rebuilds the config from the section stores with empty
    /// values here and silently drops a user's hand-written section keys — the
    /// codec preserves them on a direct round-trip, but the store is what the
    /// save path actually serializes.
    @ObservationIgnored private var unknownTerminalTableLines: String = ""
    @ObservationIgnored private var terminalTableLineLayout: [SectionLineLayout] = []
    @ObservationIgnored private var unknownAppearanceTableLines: String = ""
    @ObservationIgnored private var appearanceTableLineLayout: [SectionLineLayout] = []

    /// The composed `AwesoMuxConfig` snapshot. Reading this depends on
    /// every section store; views that want granular invalidation should
    /// read individual section stores instead (e.g.
    /// `appSettingsStore.appearance.value.theme`).
    public var config: AwesoMuxConfig {
        var snapshot = AwesoMuxConfig(
            general: general.value,
            appearance: appearance.value,
            notifications: notifications.value,
            agents: agents.value,
            agentIntegrations: agentIntegrations.value,
            keyboard: keyboard.value,
            terminal: terminal.value,
            workspaces: workspaces.value,
            advanced: advanced.value,
            unknownTopLevelTables: unknownTopLevelTables,
            unknownTerminalTableLines: unknownTerminalTableLines,
            unknownAppearanceTableLines: unknownAppearanceTableLines
        )
        snapshot.terminalTableLineLayout = terminalTableLineLayout
        snapshot.appearanceTableLineLayout = appearanceTableLineLayout
        return snapshot
    }

    public init(
        fileStore: ConfigFileStore = ConfigFileStore(),
        initialConfig: AwesoMuxConfig = .defaultValue,
        watchDebounceNanoseconds: UInt64 = 200_000_000,
        diagnosticEventHandler: @escaping (AppSettingsDiagnosticEvent) -> Void = { _ in },
        legacySnapshotProvider: @escaping () -> LegacySettingsSnapshot? = {
            LegacySettingsSnapshot(persistedUserDefaults: .standard)
        }
    ) {
        self.general = SectionSlice(initialConfig.general, keyPath: \.general)
        self.appearance = SectionSlice(initialConfig.appearance, keyPath: \.appearance)
        self.notifications = SectionSlice(initialConfig.notifications, keyPath: \.notifications)
        self.agents = SectionSlice(initialConfig.agents, keyPath: \.agents)
        self.agentIntegrations = SectionSlice(initialConfig.agentIntegrations, keyPath: \.agentIntegrations)
        self.keyboard = SectionSlice(initialConfig.keyboard, keyPath: \.keyboard)
        self.terminal = SectionSlice(initialConfig.terminal, keyPath: \.terminal)
        self.workspaces = SectionSlice(initialConfig.workspaces, keyPath: \.workspaces)
        self.advanced = SectionSlice(initialConfig.advanced, keyPath: \.advanced)
        self.unknownTopLevelTables = initialConfig.unknownTopLevelTables
        self.unknownTerminalTableLines = initialConfig.unknownTerminalTableLines
        self.terminalTableLineLayout = initialConfig.terminalTableLineLayout
        self.unknownAppearanceTableLines = initialConfig.unknownAppearanceTableLines
        self.appearanceTableLineLayout = initialConfig.appearanceTableLineLayout
        self.fileStore = fileStore
        self.saveToDisk = fileStore.save
        self.loadSource = nil
        self.latestError = nil
        self.isDiskConfigInvalid = false
        self.isExternalReloadPending = false
        self.configURL = fileStore.configURL
        self.legacySnapshotProvider = legacySnapshotProvider
        self.diagnosticEventHandler = diagnosticEventHandler
        self.watchDebounceNanoseconds = watchDebounceNanoseconds
        self.general.coordinator = self
        self.appearance.coordinator = self
        self.notifications.coordinator = self
        self.agents.coordinator = self
        self.agentIntegrations.coordinator = self
        self.keyboard.coordinator = self
        self.terminal.coordinator = self
        self.workspaces.coordinator = self
        self.advanced.coordinator = self
    }

    deinit {
        watcher?.cancel()
        watchedReloadTask?.cancel()
    }

    public func bootstrap() {
        do {
            applyLoadResult(try fileStore.bootstrap(legacySnapshot: legacySnapshotProvider()))
        } catch {
            loadSource = nil
            latestError = .save(error)
            isDiskConfigInvalid = false
        }
    }

    /// Whole-tree mutation entrypoint kept for back-compat. New code
    /// should prefer per-section `appSettingsStore.appearance.update { ... }`
    /// which gives finer-grained invalidation.
    ///
    /// Transactional: the in-memory section stores are updated only after
    /// the candidate config saves successfully. A validation error in
    /// `fileStore.save` does NOT leak a bad value into in-memory state,
    /// which keeps the next reload-from-disk a clean fallback rather than
    /// a silent diverger.
    public func update(_ transform: (inout AwesoMuxConfig) -> Void) {
        var working = config
        transform(&working)
        guard let accepted = attemptPersist(working) else { return }
        apply(accepted)
    }

    public func updateTerminalBrowser(
        from previous: TerminalConfig,
        executable: String?,
        savedExecutable: String?
    ) {
        // A hand edit can arrive before the file watcher delivers its reload.
        let disk = fileStore.load()
        applyLoadResult(disk)
        guard let current = disk.config?.terminal,
            current.terminalBrowserExecutable == previous.terminalBrowserExecutable,
            current.terminalBrowserSavedExecutable == previous.terminalBrowserSavedExecutable,
            current.terminalBrowserExecutable != executable || current.terminalBrowserSavedExecutable != savedExecutable
        else { return }
        do {
            try fileStore.updateTerminalBrowser(from: previous, executable: executable, savedExecutable: savedExecutable)
            applyLoadResult(fileStore.load())
        } catch {
            applyLoadResult(fileStore.load())
            latestError = .save(error)
        }
    }

    public func updateLocalLinkDestination(_ destination: TerminalConfig.LocalLinkDestination) {
        let disk = fileStore.load()
        applyLoadResult(disk)
        guard let current = disk.config?.terminal, current.localLinkDestination != destination else { return }
        do {
            try fileStore.updateTerminalBrowser(
                from: current, executable: current.terminalBrowserExecutable,
                savedExecutable: current.terminalBrowserSavedExecutable, linkDestination: destination)
            applyLoadResult(fileStore.load())
        } catch {
            applyLoadResult(fileStore.load())
            latestError = .save(error)
        }
    }

    /// Called by section stores with a CANDIDATE composed config. Returns
    /// the accepted config when the section store should commit its new value.
    /// A nil result leaves the section store unchanged after a save failure.
    func attemptPersist(_ candidate: AwesoMuxConfig) -> AwesoMuxConfig? {
        guard !isDiskConfigInvalid else {
            // Disk is currently flagged invalid; UI still allows tweaks
            // (they'll persist once the user clears the invalid-file
            // banner via Replace). Permit the section-store mutation
            // through without writing to disk.
            return candidate
        }

        // Saving writes current keys. Keeping an older schema marker would
        // make future loads repeat migrations.
        var withCurrentSchema = candidate
        withCurrentSchema.advanced.configSchemaVersion = AdvancedConfig.supportedConfigSchemaVersion

        do {
            try saveToDisk(withCurrentSchema)
            latestError = nil
            return withCurrentSchema
        } catch {
            latestError = .save(error)
            return nil
        }
    }

    public func reloadFromDisk() {
        reloadFromDisk(trigger: .manual)
    }

    private func reloadFromDisk(trigger: AppSettingsDiagnosticTrigger) {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            // Manual deletion of the config file is an unambiguous
            // "I want this gone" gesture — reset to defaults rather
            // than re-writing the user's in-memory state to disk.
            diagnosticEventHandler(
                resetToDefaultsAndWriteFile()
                    ? .resetAfterDeletion
                    : .resetAfterDeletionRejected
            )
            return
        }

        let result = fileStore.load()
        applyLoadResult(result)
        diagnosticEventHandler(
            result.config == nil
                ? .reloadRejected(trigger: trigger)
                : .reloadSucceeded(trigger: trigger)
        )
    }

    public func replaceInvalidFileWithCurrentConfig() {
        do {
            var accepted = config
            accepted.advanced.configSchemaVersion = AdvancedConfig.supportedConfigSchemaVersion
            try saveToDisk(accepted)
            apply(accepted)
            latestError = nil
            isDiskConfigInvalid = false
            loadSource = .existingFile
        } catch {
            latestError = .save(error)
        }
    }

}

extension AppSettingsStore {
    public func startWatching() {
        guard watcher == nil else {
            return
        }

        let generation = UUID()
        watchGeneration = generation
        watcher = ConfigDirectoryWatcher(
            fileStore: fileStore,
            onChange: { [weak self] in
                Task { @MainActor in
                    guard let self, self.watchGeneration == generation else { return }
                    self.scheduleWatchedReload()
                }
            }
        )
    }

    public func stopWatching() {
        watchGeneration = UUID()
        watcher?.cancel()
        watcher = nil
        watchedReloadTask?.cancel()
        watchedReloadTask = nil
        isExternalReloadPending = false
    }

    func handleWatchedConfigDirectoryChange() {
        isExternalReloadPending = false

        // Compare sections in `apply` to suppress watcher echoes. Size and
        // timestamp alone can miss an in-place edit within the same second.
        reloadFromDisk(trigger: .watcher)
    }

    private func applyLoadResult(_ result: ConfigLoadResult) {
        loadSource = result.source

        if let loadedConfig = result.config {
            apply(loadedConfig)
            latestError = nil
            isDiskConfigInvalid = false
            return
        }

        isDiskConfigInvalid = result.source == .invalidExistingFile
        latestError = result.error.map(AppSettingsStoreError.load)
    }

    func apply(_ newConfig: AwesoMuxConfig) {
        if general.value != newConfig.general { general.value = newConfig.general }
        if appearance.value != newConfig.appearance { appearance.value = newConfig.appearance }
        if notifications.value != newConfig.notifications { notifications.value = newConfig.notifications }
        if agents.value != newConfig.agents { agents.value = newConfig.agents }
        if agentIntegrations.value != newConfig.agentIntegrations {
            agentIntegrations.value = newConfig.agentIntegrations
        }
        if keyboard.value != newConfig.keyboard { keyboard.value = newConfig.keyboard }
        if terminal.value != newConfig.terminal { terminal.value = newConfig.terminal }
        if workspaces.value != newConfig.workspaces { workspaces.value = newConfig.workspaces }
        if advanced.value != newConfig.advanced { advanced.value = newConfig.advanced }
        unknownTopLevelTables = newConfig.unknownTopLevelTables
        unknownTerminalTableLines = newConfig.unknownTerminalTableLines
        terminalTableLineLayout = newConfig.terminalTableLineLayout
        unknownAppearanceTableLines = newConfig.unknownAppearanceTableLines
        appearanceTableLineLayout = newConfig.appearanceTableLineLayout
    }

    private func scheduleWatchedReload() {
        watchedReloadTask?.cancel()
        isExternalReloadPending = true
        watchedReloadTask = Task { @MainActor [weak self, watchDebounceNanoseconds] in
            do {
                try await Task.sleep(nanoseconds: watchDebounceNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }
            self?.handleWatchedConfigDirectoryChange()
        }
    }

    /// Writes the default config to disk AND replaces the in-memory
    /// section values with defaults. Triggered when the watcher notices
    /// a file deletion: the user removed config.toml from
    /// Finder/terminal, and that gesture means "factory reset" —
    /// preserving the current in-memory state would violate the user's
    /// intent.
    private func resetToDefaultsAndWriteFile() -> Bool {
        let defaults: AwesoMuxConfig = .defaultValue
        do {
            try saveToDisk(defaults)
            apply(defaults)
            latestError = nil
            isDiskConfigInvalid = false
            loadSource = .createdDefault
            return true
        } catch {
            latestError = .save(error)
            return false
        }
    }
}

public enum AppSettingsDiagnosticTrigger: Equatable, Sendable {
    case manual
    case watcher
}

public enum AppSettingsDiagnosticEvent: Equatable, Sendable {
    case reloadSucceeded(trigger: AppSettingsDiagnosticTrigger)
    case reloadRejected(trigger: AppSettingsDiagnosticTrigger)
    case resetAfterDeletion
    case resetAfterDeletionRejected
}

public enum AppSettingsStoreError: Error, Equatable, Sendable {
    case load(ConfigLoadError)
    case save(ConfigFileStoreError)

    public var displayText: String {
        switch self {
        case .load(let error): return error.displayText
        case .save(let error): return error.displayText
        }
    }
}
