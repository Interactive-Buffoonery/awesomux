import AwesoMuxConfig
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension AgentIntegrationInstallerTests {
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
                provider: .piAgent,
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
                try failingInstaller.uninstall(provider: .piAgent)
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
                provider: .piAgent,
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
                try failingInstaller.uninstall(provider: .piAgent)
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
