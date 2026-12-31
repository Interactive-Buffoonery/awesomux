import AwesoMuxConfig
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension AgentIntegrationInstallerTests {
    enum RejectsUnsupportedOrInvalidManifestCase: String, CaseIterable {
        case futureManifestVersionsAreRejected
        case rejectFutureManifestUnknownState = "futureManifestWithUnknownStateDoesNotRecover"
        case rejectNonemptyFutureManifest = "installRejectsNonemptyFutureManifestBeforeWriting"
        case rejectInvalidManifestBeforeWrite = "invalidManifestBlocksInstallBeforeWriting"
    }

    @Test(arguments: RejectsUnsupportedOrInvalidManifestCase.allCases)
    func rejectsUnsupportedOrInvalidManifest(_ scenario: RejectsUnsupportedOrInvalidManifestCase) throws {
        switch scenario {
        case .futureManifestVersionsAreRejected:
            try checkFutureManifestVersionsAreRejected()
        case .rejectFutureManifestUnknownState:
            try checkRejectFutureManifestUnknownState()
        case .rejectNonemptyFutureManifest:
            try checkRejectNonemptyFutureManifest()
        case .rejectInvalidManifestBeforeWrite:
            try checkRejectInvalidManifestBeforeWrite()
        }
    }

    private func checkFutureManifestVersionsAreRejected() throws {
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
    }

    private func checkRejectFutureManifestUnknownState() throws {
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
                try installer.install(provider: .piAgent, setup: setup, homeDirectory: home)
            }
            #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .piAgent, setup: setup).path))
        }
    }

    private func checkRejectNonemptyFutureManifest() throws {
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
            let record = Self.record(provider: .piAgent, installedPath: "/tmp/future-pi")
            try Self.writeManifest(
                .init(version: unsupportedVersion, records: [record]),
                to: installer.manifestURL
            )
            let setup = AgentIntegrationSetup(enabled: true)
            let home = directory.appending(path: "home", directoryHint: .isDirectory)

            #expect(throws: AgentIntegrationInstallerError.unsupportedManifestVersion(unsupportedVersion)) {
                try installer.install(provider: .piAgent, setup: setup, homeDirectory: home)
            }
            #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .piAgent, setup: setup).path))
            #expect(
                !FileManager.default.fileExists(
                    atPath: try installer.destinationFileURL(
                        provider: .piAgent,
                        homeDirectory: home
                    ).path))
        }
    }

    private func checkRejectInvalidManifestBeforeWrite() throws {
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
                        try installer.install(provider: .piAgent, setup: setup, homeDirectory: home)
                    }
                } else {
                    #expect(throws: AgentIntegrationInstallerError.installManifestUnreadable) {
                        try installer.install(provider: .piAgent, setup: setup, homeDirectory: home)
                    }
                }
                #expect(!FileManager.default.fileExists(atPath: installer.renderedFileURL(provider: .piAgent, setup: setup).path))
                #expect(
                    !FileManager.default.fileExists(
                        atPath: try installer.destinationFileURL(provider: .piAgent, homeDirectory: home).path
                    )
                )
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
                provider: .piAgent,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )

            #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
            #expect(try installer.loadManifest().records.map(\.provider) == [.piAgent])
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
}

private final class BackupPermissionFailingFileManager: FileManager {
    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if path.contains(".unsupported-v") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
