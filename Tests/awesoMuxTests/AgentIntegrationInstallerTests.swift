import AwesoMuxConfig
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

@Suite("Agent integration installer")
struct AgentIntegrationInstallerTests {

    @Test("additional config folders are kept and block an install", arguments: [false, true])
    func additionalConfigHomesBlockInstall(recordNeedsRepair: Bool) async throws {
        try await Self.withTemporaryDirectory { directory in
            if recordNeedsRepair {
                let installer = AgentIntegrationInstaller(resourcesDirectoryURL: packageResourcesURL, supportDirectoryURL: directory)
                try FileManager.default.createDirectory(
                    at: installer.manifestURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let futureVersion = AgentIntegrationInstallManifest.currentVersion + 1
                try Data(#"{"records":[],"version":\#(futureVersion)}"#.utf8).write(to: installer.manifestURL)
            }
            let model = AgentIntegrationSettingsViewModel(homeDirectoryURL: directory)
            let original = AgentIntegrationSetup(enabled: true, additionalConfigHomes: ["/tmp/work-opencode"])
            let setup = model.normalizedSetup(original)
            #expect(setup == original)

            let probe = await AgentIntegrationProbeService(
                homeDirectoryURL: directory,
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory
            ).probe(provider: .openCode, setup: setup)
            #expect(probe.templateExists)
            #expect((probe.manifest != .missing) == recordNeedsRepair)
            #expect(!model.cardState(provider: .openCode, setup: setup, probe: probe).canInstall)
        }
    }

    @Test("re-render leaves an installed record pointing at its installed source")
    func rerenderLeavesInstalledRecordUnchanged() throws {
        try Self.withTemporaryDirectory { supportDirectory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: supportDirectory
            )
            let configHome = supportDirectory.appending(path: "opencode", directoryHint: .isDirectory)
            let setup = AgentIntegrationSetup(
                enabled: true,
                configHome: configHome.path
            )

            let home = supportDirectory.appending(path: "home", directoryHint: .isDirectory)
            _ = try installer.install(provider: .openCode, setup: setup, homeDirectory: home)
            let recordBefore = try #require(try installer.loadManifest().records.first)
            _ = try installer.render(
                provider: .openCode,
                setup: AgentIntegrationSetup(
                    enabled: true,
                    configHome: supportDirectory.appending(path: "other-opencode").path
                )
            )

            #expect(try installer.loadManifest().records == [recordBefore])
        }
    }

    @Test("separate profiles share one canonical install manifest")
    func profilesShareCanonicalManifest() throws {
        try Self.withTemporaryDirectory { directory in
            let installState = directory.appending(path: "global", directoryHint: .isDirectory)
            let production = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "production", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let development = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "development", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)

            let installed = try development.install(
                provider: .pi,
                setup: AgentIntegrationSetup(enabled: true),
                homeDirectory: home
            )

            #expect(production.manifestURL == development.manifestURL)
            #expect(
                production.renderedFileURL(provider: .pi, setup: .init(enabled: true))
                    != development.renderedFileURL(provider: .pi, setup: .init(enabled: true)))
            #expect(try production.loadManifest().records.first?.installedPath == installed.installedURL.path)
            #expect(try production.uninstall(provider: .pi) == installed.installedURL)
        }
    }

    @Test("a bare-init installer resolves install state beside its own support dir, out of the installed app's")
    func bareInitInstallStateFollowsRuntimeProfile() {
        // INT-882 regression: with no explicit directories the installer used
        // to pin install state to the production canonical path even in dev
        // builds, so a development run rewrote the installed app's manifest.
        let installer = AgentIntegrationInstaller()
        #expect(
            installer.installStateDirectoryURL
                == installer.supportDirectoryURL.appending(path: "AgentIntegrations", directoryHint: .isDirectory))
        #expect(
            installer.manifestURL
                == installer.installStateDirectoryURL.appending(path: "install-manifest.json"))
        #expect(
            installer.supportDirectoryURL
                != AppRuntimeProfile.production.supportDirectoryURL)
    }

    @Test("legacy development manifest imports only when canonical state is absent")
    func importsLegacyManifestWithoutOverwritingCanonicalState() throws {
        try Self.withTemporaryDirectory { directory in
            let canonical = directory.appending(path: "canonical", directoryHint: .isDirectory)
            let legacy = directory.appending(path: "legacy", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: canonical,
                legacyInstallStateDirectoryURL: legacy
            )
            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .pi, installedPath: "/tmp/legacy")]),
                to: legacy.appending(path: "install-manifest.json")
            )

            #expect(try installer.loadManifest().records.first?.installedPath == "/tmp/legacy")

            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .pi, installedPath: "/tmp/canonical")]),
                to: installer.manifestURL
            )
            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .pi, installedPath: "/tmp/new-legacy")]),
                to: legacy.appending(path: "install-manifest.json")
            )

            #expect(try installer.loadManifest().records.first?.installedPath == "/tmp/canonical")
        }
    }

    @Test("invalid legacy state does not poison canonical installs")
    func invalidLegacyManifestIsIgnored() throws {
        try Self.withTemporaryDirectory { directory in
            let canonical = directory.appending(path: "canonical", directoryHint: .isDirectory)
            let legacy = directory.appending(path: "legacy", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: canonical,
                legacyInstallStateDirectoryURL: legacy
            )
            let legacyManifestURL = legacy.appending(path: "install-manifest.json")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try Data(#"{"version":999,"records":[]}"#.utf8).write(to: legacyManifestURL)

            #expect(try installer.loadManifest() == .empty)
            #expect(!FileManager.default.fileExists(atPath: installer.manifestURL.path))

            let installed = try installer.install(
                provider: .openCode,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )
            #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
            #expect(try installer.loadManifest().records.count == 1)
        }
    }

    @Test("a concurrent global mutation fails without changing files")
    func globalMutationLockFailsClosed() async throws {
        try await Self.withTemporaryDirectory { directory in
            let installState = directory.appending(path: "global", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let lockHolder = try await Self.startExternalLockHolder(in: installState)
            defer {
                lockHolder.terminate()
                #expect(throws: Never.self) { try lockHolder.waitUntilExitEventually() }
            }
            let home = directory.appending(path: "home", directoryHint: .isDirectory)

            #expect(throws: AgentIntegrationInstallerError.installStateBusy) {
                try installer.install(
                    provider: .openCode,
                    setup: AgentIntegrationSetup(enabled: true),
                    homeDirectory: home
                )
            }
            #expect(!FileManager.default.fileExists(atPath: installer.manifestURL.path))
            #expect(
                !FileManager.default.fileExists(
                    atPath: try installer.destinationFileURL(
                        provider: .openCode,
                        homeDirectory: home
                    ).path))
        }
    }

    @Test("uninstall removes unchanged manifest-owned file")
    func uninstallRemovesUnchangedManifestOwnedFile() throws {
        try Self.withTemporaryDirectory { directory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let setup = AgentIntegrationSetup(enabled: true)
            let installed = try installer.install(
                provider: .openCode,
                setup: setup,
                homeDirectory: home
            )

            let removedURL = try installer.uninstall(provider: .openCode)

            #expect(removedURL == installed.installedURL)
            #expect(!FileManager.default.fileExists(atPath: installed.installedURL.path))
            let manifest = try installer.loadManifest()
            #expect(manifest.records.isEmpty)
        }
    }

    enum ModifiedOwnedFilesArePreservedCase: String, CaseIterable {
        case uninstallRefusesModifiedInstalledFile
        case failedReinstallKeepsModifiedPriorFileTracked
    }

    @Test(arguments: ModifiedOwnedFilesArePreservedCase.allCases)
    func modifiedOwnedFilesArePreserved(_ scenario: ModifiedOwnedFilesArePreservedCase) throws {
        switch scenario {
        case .uninstallRefusesModifiedInstalledFile:
            try Self.withTemporaryDirectory { directory in
                let installer = AgentIntegrationInstaller(
                    resourcesDirectoryURL: packageResourcesURL,
                    supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
                )
                let home = directory.appending(path: "home", directoryHint: .isDirectory)
                let setup = AgentIntegrationSetup(enabled: true)
                let installed = try installer.install(
                    provider: .pi,
                    setup: setup,
                    homeDirectory: home
                )
                try Data("// user edit\n".utf8).write(to: installed.installedURL)

                #expect(throws: AgentIntegrationInstallerError.installedFileModified(installed.installedURL)) {
                    try installer.uninstall(provider: .pi)
                }
                #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
            }
        case .failedReinstallKeepsModifiedPriorFileTracked:
            try Self.withTemporaryDirectory { directory in
                let installer = AgentIntegrationInstaller(
                    resourcesDirectoryURL: packageResourcesURL,
                    supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
                )
                let home = directory.appending(path: "home", directoryHint: .isDirectory)
                let firstConfigHome =
                    directory
                    .appending(path: "first", directoryHint: .isDirectory)
                    .appending(path: "opencode", directoryHint: .isDirectory)
                let secondConfigHome =
                    directory
                    .appending(path: "second", directoryHint: .isDirectory)
                    .appending(path: "opencode", directoryHint: .isDirectory)

                let first = try installer.install(
                    provider: .openCode,
                    setup: AgentIntegrationSetup(enabled: true, configHome: firstConfigHome.path),
                    homeDirectory: home
                )

                // A user edit to the installed file makes the orphan-removal step of
                // the next install refuse to delete it.
                try Data("// user edit\n".utf8).write(to: first.installedURL)

                // Reinstalling to a new config home moves the destination, which
                // forces removeManagedFile(first) to run and throw on the modified
                // file. render() ran first, but it must not have erased the prior
                // installedPath: the file is still on disk and must stay reachable
                // by the "Remove" recovery path.
                #expect(throws: AgentIntegrationInstallerError.installedFileModified(first.installedURL)) {
                    try installer.install(
                        provider: .openCode,
                        setup: AgentIntegrationSetup(enabled: true, configHome: secondConfigHome.path),
                        homeDirectory: home
                    )
                }

                #expect(FileManager.default.fileExists(atPath: first.installedURL.path))
                let record = try installer.loadManifest().records.first { $0.provider == .openCode }
                #expect(record?.installedPath == first.installedURL.path)

                // The manual-cleanup path is still wired: uninstall re-throws on the
                // modified file rather than silently losing track of it.
                #expect(throws: AgentIntegrationInstallerError.installedFileModified(first.installedURL)) {
                    try installer.uninstall(provider: .openCode)
                }
            }
        }
    }

    @Test("reinstall to a new config home succeeds after the bundled template changes")
    func reinstallToNewConfigHomeSurvivesTemplateBump() throws {
        try Self.withTemporaryDirectory { directory in
            // A mutable resources mirror lets the test bump the bundled template
            // between installs, mimicking an app update that ships a new template
            // version.
            let resources = directory.appending(path: "resources", directoryHint: .isDirectory)
            let templateRelativePath = AgentIntegrationInstallProvider.openCode.templateRelativePath
            let templateURL = resources.appending(path: templateRelativePath)
            try FileManager.default.createDirectory(
                at: templateURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let bundledTemplate = packageResourcesURL.appending(path: templateRelativePath)
            try FileManager.default.copyItem(at: bundledTemplate, to: templateURL)
            for partTemplateName in ["awesomux-opencode-tui.js.template", "awesomux-opencode-legacy.js.template"] {
                try FileManager.default.copyItem(
                    at: bundledTemplate.deletingLastPathComponent().appending(path: partTemplateName),
                    to: templateURL.deletingLastPathComponent().appending(path: partTemplateName)
                )
            }

            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: resources,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let firstConfigHome =
                directory
                .appending(path: "first", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)
            let secondConfigHome =
                directory
                .appending(path: "second", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)

            let first = try installer.install(
                provider: .openCode,
                setup: AgentIntegrationSetup(enabled: true, configHome: firstConfigHome.path),
                homeDirectory: home
            )
            #expect(FileManager.default.fileExists(atPath: first.installedURL.path))

            // Ship a new template version. The prior install's rendered copy still
            // reflects v1, so orphan removal must compare the old installed file
            // against that v1 rendered content, not the freshly rendered v2.
            try Data("// bundled template v2\n".utf8).write(to: templateURL)

            // The first install was unmodified by the user, so reinstalling to a
            // new config home must succeed rather than misreport the stale-template
            // file as user-modified.
            let second = try installer.install(
                provider: .openCode,
                setup: AgentIntegrationSetup(enabled: true, configHome: secondConfigHome.path),
                homeDirectory: home
            )

            #expect(first.installedURL.path != second.installedURL.path)
            #expect(!FileManager.default.fileExists(atPath: first.installedURL.path))
            #expect(FileManager.default.fileExists(atPath: second.installedURL.path))

            let openCodeRecords = try installer.loadManifest().records.filter { $0.provider == .openCode }
            #expect(openCodeRecords.count == 1)
            #expect(openCodeRecords.first?.installedPath == second.installedURL.path)

            // uninstall must also succeed: the recorded rendered copy now reflects
            // v2 and matches the v2 install on disk.
            let removed = try installer.uninstall(provider: .openCode)
            #expect(removed == second.installedURL)
            #expect(!FileManager.default.fileExists(atPath: second.installedURL.path))
        }
    }

    @Test("install preserves existing provider directory permissions")
    func installPreservesExistingProviderDirectoryPermissions() throws {
        try Self.withTemporaryDirectory { directory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let configHome =
                home
                .appending(path: ".config", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)
            let pluginsDirectory = configHome.appending(path: "plugins", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: pluginsDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: pluginsDirectory.path
            )

            let installed = try installer.install(
                provider: .openCode,
                setup: AgentIntegrationSetup(enabled: true, configHome: configHome.path),
                homeDirectory: home
            )

            #expect(try Self.permissions(at: pluginsDirectory) == 0o755)
            #expect(try Self.permissions(at: installed.installedURL) == 0o600)
        }
    }

    @Test("install fails when its existing private directory cannot be clamped")
    func installFailsWhenPrivateDirectoryCannotBeClamped() throws {
        try Self.withTemporaryDirectory { directory in
            let support = directory.appending(path: "support", directoryHint: .isDirectory)
            let privateDirectory = support.appending(path: "AgentIntegrations", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: privateDirectory.path
            )
            let installState = directory.appending(path: "install-state", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support,
                installStateDirectoryURL: installState,
                legacyInstallStateDirectoryURL: installState,
                fileManager: PermissionFailingFileManager(path: privateDirectory.path)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let configHome = home.appending(path: ".config/opencode", directoryHint: .isDirectory)
            let installedURL = configHome.appending(path: "plugins/awesomux-opencode-status/index.js")

            #expect {
                try installer.install(
                    provider: .openCode,
                    setup: AgentIntegrationSetup(enabled: true, configHome: configHome.path),
                    homeDirectory: home
                )
            } throws: { error in
                guard case let AgentIntegrationInstallerError.directoryPermissionsUpdateFailed(url, _) = error else { return false }
                return url == privateDirectory
            }
            #expect(!FileManager.default.fileExists(atPath: installedURL.path))
            #expect(try installer.loadManifest().records.isEmpty)
        }
    }

    @Test("failed manifest save rolls back a moved install")
    func failedManifestSaveRollsBackMovedInstall() throws {
        try Self.withTemporaryDirectory { directory in
            let support = directory.appending(path: "support", directoryHint: .isDirectory)
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let firstSetup = AgentIntegrationSetup(
                enabled: true,
                configHome: directory.appending(path: "first", directoryHint: .isDirectory).path
            )
            let secondSetup = AgentIntegrationSetup(
                enabled: true,
                configHome: directory.appending(path: "second", directoryHint: .isDirectory).path
            )
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support
            )
            let first = try installer.install(
                provider: .openCode,
                setup: firstSetup,
                homeDirectory: home
            )
            let originalData = try Data(contentsOf: first.installedURL)
            let failingInstaller = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support,
                manifestWriter: { _ in throw CocoaError(.fileWriteUnknown) }
            )
            let secondURL = try failingInstaller.destinationFileURL(
                provider: .openCode,
                homeDirectory: home,
                configuredConfigHome: secondSetup.configHome
            )

            #expect(throws: CocoaError.self) {
                try failingInstaller.install(
                    provider: .openCode,
                    setup: secondSetup,
                    homeDirectory: home
                )
            }

            #expect(try Data(contentsOf: first.installedURL) == originalData)
            #expect(!FileManager.default.fileExists(atPath: secondURL.path))
            #expect(try installer.loadManifest().records.first?.installedPath == first.installedURL.path)
        }
    }

    @Test("failed manifest save rolls back uninstall")
    func failedManifestSaveRollsBackUninstall() throws {
        try Self.withTemporaryDirectory { directory in
            let support = directory.appending(path: "support", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support
            )
            let installed = try installer.install(
                provider: .pi,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )
            let originalData = try Data(contentsOf: installed.installedURL)
            let failingInstaller = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support,
                manifestWriter: { _ in throw CocoaError(.fileWriteUnknown) }
            )

            #expect(throws: CocoaError.self) {
                try failingInstaller.uninstall(provider: .pi)
            }

            #expect(try Data(contentsOf: installed.installedURL) == originalData)
            #expect(try installer.loadManifest().records.first?.installedPath == installed.installedURL.path)
        }
    }

    @Test("failed uninstall rollback reports the filesystem divergence")
    func failedUninstallRollbackIsReported() throws {
        try Self.withTemporaryDirectory { directory in
            let support = directory.appending(path: "support", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support
            )
            let installed = try installer.install(
                provider: .pi,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )
            let installedDirectory = installed.installedURL.deletingLastPathComponent()
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: installedDirectory.path
                )
            }
            let failingInstaller = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support,
                manifestWriter: { _ in
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o500],
                        ofItemAtPath: installedDirectory.path
                    )
                    throw CocoaError(.fileWriteUnknown)
                }
            )

            do {
                try failingInstaller.uninstall(provider: .pi)
                Issue.record("expected rollback failure")
            } catch let error as AgentIntegrationInstallerError {
                guard case .fileRollbackFailed(let url, let operationError, let rollbackError) = error else {
                    Issue.record("expected fileRollbackFailed, got \(error)")
                    return
                }
                #expect(url == installed.installedURL)
                #expect(!operationError.isEmpty)
                #expect(!rollbackError.isEmpty)
            }

            #expect(!FileManager.default.fileExists(atPath: installed.installedURL.path))
            #expect(try installer.loadManifest().records.first?.installedPath == installed.installedURL.path)
        }
    }

    enum RejectsUnsupportedOrInvalidManifestCase: String, CaseIterable {
        case futureManifestVersionsAreRejected
        case futureManifestWithUnknownStateDoesNotRecover
        case installRejectsNonemptyFutureManifestBeforeWriting
        case invalidManifestBlocksInstallBeforeWriting
    }

    @Test(arguments: RejectsUnsupportedOrInvalidManifestCase.allCases)
    func rejectsUnsupportedOrInvalidManifest(_ scenario: RejectsUnsupportedOrInvalidManifestCase) throws {
        switch scenario {
        case .futureManifestVersionsAreRejected:
            try Self.withTemporaryDirectory { supportDirectory in
                let installer = AgentIntegrationInstaller(
                    resourcesDirectoryURL: packageResourcesURL,
                    supportDirectoryURL: supportDirectory
                )
                try FileManager.default.createDirectory(
                    at: installer.rootDirectoryURL,
                    withIntermediateDirectories: true
                )
                let unsupportedVersion = AgentIntegrationInstallManifest.currentVersion + 1
                let data = Data(#"{"records":[],"version":\#(unsupportedVersion)}"#.utf8)
                try data.write(to: installer.manifestURL)

                #expect(throws: AgentIntegrationInstallerError.unsupportedManifestVersion(unsupportedVersion)) {
                    try installer.loadManifest()
                }
            }
        case .futureManifestWithUnknownStateDoesNotRecover:
            try Self.withTemporaryDirectory { directory in
                let installer = AgentIntegrationInstaller(
                    resourcesDirectoryURL: packageResourcesURL,
                    supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
                )
                try FileManager.default.createDirectory(
                    at: installer.manifestURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let unsupportedVersion = AgentIntegrationInstallManifest.currentVersion + 1
                try Data(
                    #"{"ownership":{"pi":"installed"},"records":[],"version":\#(unsupportedVersion)}"#.utf8
                ).write(to: installer.manifestURL)
                let setup = AgentIntegrationSetup(enabled: true)
                let home = directory.appending(path: "home", directoryHint: .isDirectory)

                #expect(throws: AgentIntegrationInstallerError.unsupportedManifestVersion(unsupportedVersion)) {
                    try installer.install(provider: .pi, setup: setup, homeDirectory: home)
                }
                #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .pi, setup: setup).path))
            }
        case .installRejectsNonemptyFutureManifestBeforeWriting:
            try Self.withTemporaryDirectory { directory in
                let installer = AgentIntegrationInstaller(
                    resourcesDirectoryURL: packageResourcesURL,
                    supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
                )
                try FileManager.default.createDirectory(
                    at: installer.manifestURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let unsupportedVersion = AgentIntegrationInstallManifest.currentVersion + 1
                let record = Self.record(provider: .pi, installedPath: "/tmp/future-pi")
                try Self.writeManifest(
                    .init(version: unsupportedVersion, records: [record]),
                    to: installer.manifestURL
                )
                let setup = AgentIntegrationSetup(enabled: true)
                let home = directory.appending(path: "home", directoryHint: .isDirectory)

                #expect(throws: AgentIntegrationInstallerError.unsupportedManifestVersion(unsupportedVersion)) {
                    try installer.install(provider: .pi, setup: setup, homeDirectory: home)
                }
                #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .pi, setup: setup).path))
                #expect(
                    !FileManager.default.fileExists(
                        atPath: try installer.destinationFileURL(
                            provider: .pi,
                            homeDirectory: home
                        ).path))
            }
        case .invalidManifestBlocksInstallBeforeWriting:
            try Self.withTemporaryDirectory { directory in
                for invalidState in ["corrupt", "unreadable"] {
                    let support = directory.appending(path: invalidState, directoryHint: .isDirectory)
                    let installer = AgentIntegrationInstaller(
                        resourcesDirectoryURL: packageResourcesURL,
                        supportDirectoryURL: support
                    )
                    try FileManager.default.createDirectory(
                        at: installer.manifestURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if invalidState == "corrupt" {
                        try Data("not-json".utf8).write(to: installer.manifestURL)
                    } else {
                        try FileManager.default.createDirectory(at: installer.manifestURL, withIntermediateDirectories: true)
                    }
                    let setup = AgentIntegrationSetup(enabled: true)
                    let home = directory.appending(path: "home-\(invalidState)", directoryHint: .isDirectory)

                    if invalidState == "corrupt" {
                        #expect(throws: AgentIntegrationInstallerError.installManifestCorrupt) {
                            try installer.install(provider: .pi, setup: setup, homeDirectory: home)
                        }
                    } else {
                        #expect(throws: AgentIntegrationInstallerError.installManifestUnreadable) {
                            try installer.install(provider: .pi, setup: setup, homeDirectory: home)
                        }
                    }
                    #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .pi, setup: setup).path))
                    #expect(
                        !FileManager.default.fileExists(
                            atPath: try installer.destinationFileURL(provider: .pi, homeDirectory: home).path
                        )
                    )
                }
            }
        }
    }

    @Test("install backs up and recovers an empty future manifest")
    func installRecoversEmptyFutureManifest() throws {
        try Self.withTemporaryDirectory { directory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            try FileManager.default.createDirectory(
                at: installer.manifestURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let unsupportedVersion = AgentIntegrationInstallManifest.currentVersion + 1
            try Data(#"{"records":[],"version":\#(unsupportedVersion)}"#.utf8)
                .write(to: installer.manifestURL)

            let installed = try installer.install(
                provider: .pi,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )

            #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
            #expect(try installer.loadManifest().records.map(\.provider) == [.pi])
            let backups = try FileManager.default.contentsOfDirectory(
                at: installer.manifestURL.deletingLastPathComponent(),
                includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasPrefix("install-manifest.unsupported-v\(unsupportedVersion).backup") }
            #expect(backups.count == 1)
        }
    }

    @Test("failed backup setup preserves the canonical future manifest")
    func failedBackupSetupPreservesCanonicalManifest() throws {
        try Self.withTemporaryDirectory { directory in
            let manifestURL = directory.appending(path: "install-manifest.json")
            let unsupportedVersion = AgentIntegrationInstallManifest.currentVersion + 1
            let originalData = Data(#"{"records":[],"version":\#(unsupportedVersion)}"#.utf8)
            try originalData.write(to: manifestURL)
            let store = AgentInstallManifestStore<AgentIntegrationInstallManifest>(
                manifestURL: manifestURL,
                legacyManifestURL: manifestURL,
                fileManager: BackupPermissionFailingFileManager()
            )

            #expect(throws: CocoaError.self) {
                try store.loadForMutationRecoveringEmptyUnsupported()
            }

            #expect(try Data(contentsOf: manifestURL) == originalData)
            let backups = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.contains(".unsupported-v") }
            #expect(backups.isEmpty)
        }
    }







    private static func withTemporaryDirectory(_ operation: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-integration-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try operation(directory)
    }

    private static func withTemporaryDirectory(_ operation: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-integration-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await operation(directory)
    }

    private static func startExternalLockHolder(in directory: URL) async throws -> Process {
        let readyURL = directory.appending(path: "lock-ready")
        // Perl, not python3: /usr/bin/python3 resolves to Xcode's
        // Python.app bundle, which LaunchServices registers as a regular
        // foreground app — every run flashed an empty window on the desktop.
        // /usr/bin/perl is a plain executable and has flock built in.
        let script = """
            use strict;
            use warnings;
            use Fcntl qw(:flock);
            use File::Path qw(make_path);
            make_path($ARGV[0]);
            open(my $lock, ">>", "$ARGV[0]/.install-state.lock") or die $!;
            flock($lock, LOCK_EX) or die $!;
            open(my $ready, ">", $ARGV[1]) or die $!;
            close($ready);
            sleep 30;
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, directory.path, readyURL.path]
        try process.run()

        // The sentinel is written only after flock succeeds, so a generous
        // ceiling adds no latency to passing runs but absorbs scheduling
        // stalls under full-suite load (GH #29).
        try #require(
            await waitUntilEventually(deadline: .seconds(30)) {
                FileManager.default.fileExists(atPath: readyURL.path)
            }
        )
        return process
    }

    private static func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let rawPermissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return rawPermissions & 0o777
    }

    private static func record(
        provider: AgentIntegrationInstallProvider,
        installedPath: String
    ) -> AgentIntegrationInstallRecord {
        AgentIntegrationInstallRecord(
            provider: provider,
            binaryPath: nil,
            configHome: nil,
            templatePath: "/tmp/template",
            renderedPath: "/tmp/rendered",
            installedPath: installedPath
        )
    }

    private static func writeManifest(_ manifest: AgentIntegrationInstallManifest, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
    }
}

private final class BackupPermissionFailingFileManager: FileManager {
    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if path.contains(".unsupported-v") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

private final class PermissionFailingFileManager: FileManager {
    let path: String

    init(path: String) {
        self.path = path
        super.init()
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if path == self.path {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
