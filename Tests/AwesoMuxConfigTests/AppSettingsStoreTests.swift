import Foundation
import Testing
@testable import AwesoMuxConfig

@MainActor
@Suite("AppSettingsStore")
struct AppSettingsStoreTests {
    private let codec = TOMLConfigCodec()

    @Test("hand-written TOML survives Browser changes and ordinary settings saves")
    func terminalBrowserDisableReloadEnable() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let path = "/example/terminal-browser"
        try writeBrowserConfig(fixture, path: path)
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })
        store.bootstrap()

        store.updateLocalLinkDestination(.terminalBrowser)
        try #require(store.terminal.value.localLinkDestination == .terminalBrowser)
        store.updateTerminalBrowser(from: store.terminal.value, executable: nil, savedExecutable: path)
        store.reloadFromDisk()
        #expect(!store.isDiskConfigInvalid)
        #expect(store.terminal.value.terminalBrowserExecutable == nil)
        try #require(store.terminal.value.terminalBrowserSavedExecutable == path)
        #expect(store.terminal.value.localLinkDestination == .terminalBrowser)
        _ = try codec.decode(codec.encode(store.config))

        store.updateTerminalBrowser(from: store.terminal.value, executable: path, savedExecutable: nil)
        let bytes = try String(contentsOf: fixture.configURL, encoding: .utf8)
        let restored = try codec.decode(bytes)
        #expect(restored.terminal.terminalBrowserExecutable == path)
        #expect(restored.terminal.localLinkDestination == .terminalBrowser)
        #expect(try codec.decode("[terminal]\nlocal_link_destination = \"future\"").terminal.localLinkDestination == .ask)
        #expect(!bytes.contains("terminal_browser_saved_executable"))
        #expect(bytes.contains("# Keep this preference"))
        #expect(bytes.contains("# browser path"))
        #expect(bytes.contains("# local link choice"))
        #expect(bytes.contains("custom_note = \"\"\"\nfirst line\n\"\"\""))
        #expect(bytes.contains("custom_shell_integration = true"))
        #expect(bytes.contains("[custom]\nflag = true"))
        #expect(bytes.contains("# Keep the file header\n[appearance] # Keep the theme comment"))
        #expect(bytes.contains("[[custom.items]]\nname = \"keep me\""))

        #expect(store.config.unknownTerminalTableLines.contains("custom_shell_integration = true"))
        store.update { $0.terminal.copyOnSelect = .enabled }
        let ordinarySave = try String(contentsOf: fixture.configURL, encoding: .utf8)
        #expect(ordinarySave.contains("custom_shell_integration = true"))
        #expect(ordinarySave.contains("custom_note = \"\"\"\nfirst line\n\"\"\""))
        #expect(ordinarySave.contains(#"copy_on_select = "on""#))
        #expect(try codec.decode(ordinarySave).terminal.copyOnSelect == .enabled)
        #expect(try codec.decode(ordinarySave).terminal.localLinkDestination == .terminalBrowser)

        try checkHandwrittenConfig(fixture, store: store, path: path)
    }

    private func writeBrowserConfig(_ fixture: TemporaryAppSettingsFixture, path: String) throws {
        try fixture.writeConfig(
            """
            # Keep the file header
            [appearance] # Keep the theme comment
            theme = "dark"

            [terminal]

            \u{20}\u{20}\u{20}
            copy_on_select = "off"
            # Keep this preference
            terminal_browser_executable = "\(path)" # browser path
            terminal_browser_saved_executable = "/unused"
            local_link_destination = "ask" # local link choice
            custom_shell_integration = true
            custom_note = \"\"\"
            first line
            \"\"\"

            [custom]
            flag = true

            [[custom.items]]
            name = "keep me"
            """)
    }

    private func checkHandwrittenConfig(_ fixture: TemporaryAppSettingsFixture, store: AppSettingsStore, path: String) throws {
        for handwritten in [
            "terminal.terminal_browser_executable = \"\(path)\" # Browser setup",
            "terminal = { terminal_browser_executable = \"\(path)\", command_bridge_enabled = false } # Browser setup",
        ] {
            try fixture.writeConfig(handwritten + "\n[custom]\nflag = true\n")
            store.reloadFromDisk()
            try #require(store.terminal.value.terminalBrowserExecutable == path)
            store.updateTerminalBrowser(from: store.terminal.value, executable: nil, savedExecutable: path)
            try #require(store.terminal.value.terminalBrowserSavedExecutable == path)
            let saved = try String(contentsOf: fixture.configURL, encoding: .utf8)
            #expect(saved.contains("# Browser setup"))
            #expect(saved.contains("[custom]\nflag = true"))
        }
    }

    @Test("reload from disk preserves current config when TOML is invalid")
    func reloadFromDiskPreservesCurrentConfigWhenTOMLIsInvalid() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let currentConfig = AwesoMuxConfig(appearance: AppearanceConfig(theme: .light, accent: .green))
        try fixture.writeConfig(try codec.encodeString(currentConfig))
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })
        store.bootstrap()
        let invalidTOML = """
            [appearance]
            theme =
            """
        try fixture.writeConfig(invalidTOML)

        store.reloadFromDisk()
        let fileContents = try String(contentsOf: fixture.configURL, encoding: .utf8)

        #expect(store.config == currentConfig)
        #expect(store.loadSource == .invalidExistingFile)
        #expect(store.isDiskConfigInvalid)
        #expect(store.latestError != nil)
        #expect(fileContents == invalidTOML)
    }

    @Test("replace invalid file with current config overwrites disk and clears invalid state")
    func replaceInvalidFileWithCurrentConfigOverwritesDiskAndClearsInvalidState() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let currentConfig = AwesoMuxConfig(workspaces: WorkspaceConfig(defaultGroup: "Support"))
        try fixture.writeConfig(try codec.encodeString(currentConfig))
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })
        store.bootstrap()
        try fixture.writeConfig("[appearance]\ntheme =")
        store.reloadFromDisk()

        store.replaceInvalidFileWithCurrentConfig()
        let decoded = try codec.decode(Data(contentsOf: fixture.configURL))

        #expect(decoded == currentConfig)
        #expect(store.config == currentConfig)
        #expect(store.loadSource == .existingFile)
        #expect(store.latestError == nil)
        #expect(!store.isDiskConfigInvalid)
    }

    @Test("failed invalid-file replacement preserves v1 memory and invalid disk bytes")
    func failedReplacementPreservesMemoryAndDisk() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        var legacyConfig = AwesoMuxConfig.defaultValue
        legacyConfig.advanced.configSchemaVersion = 1
        try fixture.writeConfig(try codec.encodeString(legacyConfig))
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })
        store.bootstrap()
        let invalidBytes = Data("[appearance]\ntheme =".utf8)
        try invalidBytes.write(to: fixture.configURL)
        store.reloadFromDisk()
        let previous = store.config
        let failure = ConfigFileStoreError.cannotWrite(fixture.configURL, message: "denied")
        store.saveToDisk = { _ throws(ConfigFileStoreError) in throw failure }

        store.replaceInvalidFileWithCurrentConfig()

        #expect(store.config == previous)
        #expect(store.isDiskConfigInvalid)
        #expect(store.latestError == .save(failure))
        #expect(try Data(contentsOf: fixture.configURL) == invalidBytes)
    }

    @Test("GUI update while disk config is invalid does not clobber invalid file")
    func guiUpdateWhileDiskConfigIsInvalidDoesNotClobberInvalidFile() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let currentConfig = AwesoMuxConfig(notifications: NotificationConfig(muted: false, sound: true))
        try fixture.writeConfig(try codec.encodeString(currentConfig))
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })
        store.bootstrap()
        let invalidTOML = "[appearance]\ntheme ="
        try fixture.writeConfig(invalidTOML)
        store.reloadFromDisk()

        store.update { config in
            config.notifications.muted = true
        }
        let fileContents = try String(contentsOf: fixture.configURL, encoding: .utf8)

        #expect(store.config.notifications.muted)
        #expect(store.isDiskConfigInvalid)
        #expect(fileContents == invalidTOML)
    }

    @Test("save failure is surfaced and in-memory config is left unchanged")
    func saveFailureIsSurfaced() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let failure = ConfigFileStoreError.cannotWrite(fixture.configURL, message: "denied")
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })

        store.bootstrap()
        store.saveToDisk = { (_) throws(ConfigFileStoreError) in throw failure }
        store.update { config in
            config.notifications.muted = true
        }

        // Transactional update: a save failure does NOT leak the
        // mutation into in-memory state. The previous behaviour silently
        // diverged memory from disk; now they stay consistent and the
        // error surfaces.
        #expect(!store.config.notifications.muted)
        #expect(store.latestError == .save(failure))
    }

    @Test("invalid disk config is surfaced and not overwritten")
    func invalidDiskConfigIsSurfacedAndNotOverwritten() throws {
        let fixture = try TemporaryAppSettingsFixture()
        defer { fixture.cleanUp() }
        let invalidTOML = """
            [appearance]
            theme =
            """
        try fixture.writeConfig(invalidTOML)
        let store = AppSettingsStore(fileStore: fixture.store, legacySnapshotProvider: { nil })

        store.bootstrap()
        store.update { config in
            config.notifications.muted = true
        }
        let fileContents = try String(contentsOf: fixture.configURL, encoding: .utf8)

        #expect(store.config.notifications.muted)
        #expect(store.loadSource == .invalidExistingFile)
        #expect(store.isDiskConfigInvalid)
        #expect(store.latestError != nil)
        #expect(fileContents == invalidTOML)
    }
}

private struct TemporaryAppSettingsFixture {
    let homeURL: URL
    let configDirectoryURL: URL
    let configURL: URL
    let store: ConfigFileStore

    init() throws {
        homeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("awesomux-app-settings-tests-\(UUID().uuidString)", isDirectory: true)
        let resolver = ConfigPathResolver(homeDirectory: homeURL)
        configDirectoryURL = resolver.configDirectoryURL
        configURL = resolver.configFileURL
        store = ConfigFileStore(pathResolver: resolver)
    }

    func writeConfig(_ toml: String) throws {
        try FileManager.default.createDirectory(
            at: configDirectoryURL,
            withIntermediateDirectories: true
        )
        try toml.write(to: configURL, atomically: false, encoding: .utf8)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: homeURL)
    }
}
