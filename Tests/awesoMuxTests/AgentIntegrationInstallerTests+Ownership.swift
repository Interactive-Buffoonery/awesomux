import AwesoMuxConfig
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension AgentIntegrationInstallerTests {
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
        case failedReinstallTracksModifiedFile = "failedReinstallKeepsModifiedPriorFileTracked"
    }

    @Test(arguments: ModifiedOwnedFilesArePreservedCase.allCases)
    func modifiedOwnedFilesArePreserved(_ scenario: ModifiedOwnedFilesArePreservedCase) throws {
        switch scenario {
        case .uninstallRefusesModifiedInstalledFile:
            try checkUninstallRefusesModifiedInstalledFile()
        case .failedReinstallTracksModifiedFile:
            try checkFailedReinstallTracksModifiedFile()
        }
    }

    private func checkUninstallRefusesModifiedInstalledFile() throws {
        try Self.withTemporaryDirectory { directory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let setup = AgentIntegrationSetup(enabled: true)
            let installed = try installer.install(
                provider: .piAgent,
                setup: setup,
                homeDirectory: home
            )
            try Data("// user edit\n".utf8).write(to: installed.installedURL)

            #expect(throws: AgentIntegrationInstallerError.installedFileModified(installed.installedURL)) {
                try installer.uninstall(provider: .piAgent)
            }
            #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
        }
    }

    private func checkFailedReinstallTracksModifiedFile() throws {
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
}
