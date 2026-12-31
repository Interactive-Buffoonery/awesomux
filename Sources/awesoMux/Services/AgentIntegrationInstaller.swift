import AwesoMuxConfig
import Foundation

enum AgentIntegrationInstallProvider: String, Codable, CaseIterable, Hashable, Sendable {
    case openCode = "open_code"
    case piAgent = "pi"

    var templateRelativePath: String {
        switch self {
        case .openCode:
            "AgentIntegrations/open_code/awesomux-opencode-status.js.template"
        case .piAgent:
            "AgentIntegrations/pi/awesomux-pi-status.ts.template"
        }
    }

    var renderedFileName: String {
        switch self {
        case .openCode:
            "awesomux-opencode-status/index.js"
        case .piAgent:
            "awesomux-pi-status.ts"
        }
    }

    func globalConfigHome(homeDirectory: URL) -> URL {
        switch self {
        case .openCode:
            homeDirectory
                .appending(path: ".config", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)
        case .piAgent:
            homeDirectory
                .appending(path: ".pi", directoryHint: .isDirectory)
                .appending(path: "agent", directoryHint: .isDirectory)
        }
    }

    func globalExtensionDirectory(configHome: URL) -> URL {
        switch self {
        case .openCode:
            configHome.appending(path: "plugins", directoryHint: .isDirectory)
        case .piAgent:
            configHome.appending(path: "extensions", directoryHint: .isDirectory)
        }
    }

}

struct AgentIntegrationInstallRecord: Codable, Equatable, Sendable {
    var provider: AgentIntegrationInstallProvider
    var binaryPath: String?
    var configHome: String?
    var templatePath: String
    var renderedPath: String
    var installedPath: String?
}

struct AgentIntegrationInstallManifest: AgentInstallManifest, Equatable, Sendable {
    var version: Int
    var records: [AgentIntegrationInstallRecord]

    // Older installers only own one file and cannot safely remove a package.
    static let currentVersion = 2
    static let empty = AgentIntegrationInstallManifest(
        version: currentVersion,
        records: []
    )

}

struct AgentIntegrationRenderedInstall: Equatable, Sendable {
    var provider: AgentIntegrationInstallProvider
    var templateURL: URL
    var renderedURL: URL
    var manifestURL: URL
}

struct AgentIntegrationInstalledTemplate: Equatable, Sendable {
    var renderedInstall: AgentIntegrationRenderedInstall
    var installedURL: URL
}

enum AgentIntegrationInstallerError: Error, Equatable, Sendable {
    case providerDisabled(AgentIntegrationInstallProvider)
    case missingTemplate(URL)
    case invalidPath(String)
    case executableNotFound(URL)
    case executableIsDirectory(URL)
    case executableNotExecutable(URL)
    case configHomeIsNotDirectory(URL)
    case directoryPermissionsUpdateFailed(URL, String)
    case installManifestUnreadable
    case installManifestCorrupt
    case installStateUnavailable
    case unsupportedManifestVersion(Int)
    case installedFileModified(URL)
    case fileRollbackFailed(URL, operationError: String, rollbackError: String)
    case installStateBusy
}

struct AgentIntegrationInstaller {
    var resourcesDirectoryURL: URL
    var supportDirectoryURL: URL
    var installStateDirectoryURL: URL
    var legacyInstallStateDirectoryURL: URL
    var fileManager: FileManager
    var manifestWriter: ((AgentIntegrationInstallManifest) throws -> Void)?

    init(
        resourcesDirectoryURL: URL = Bundle.main.resourceURL ?? Bundle.main.bundleURL,
        supportDirectoryURL: URL? = nil,
        installStateDirectoryURL: URL? = nil,
        legacyInstallStateDirectoryURL: URL? = nil,
        fileManager: FileManager = .default,
        manifestWriter: ((AgentIntegrationInstallManifest) throws -> Void)? = nil
    ) {
        let resolvedSupportDirectoryURL = supportDirectoryURL ?? SessionPersistence.supportDirectoryURL
        // Default the install-state location to the *running profile's* support
        // directory, not a hardcoded production path (INT-882): a development
        // build that fell through to the canonical production directory would
        // read and rewrite the installed app's install manifest while baking
        // its own dist/ helper paths into provider installs — each build then
        // saw the other's records as drift and nagged for reinstalls.
        let resolvedInstallStateDirectoryURL =
            installStateDirectoryURL
            ?? supportDirectoryURL?.appending(path: "AgentIntegrations", directoryHint: .isDirectory)
            ?? resolvedSupportDirectoryURL.appending(path: "AgentIntegrations", directoryHint: .isDirectory)
        self.resourcesDirectoryURL = resourcesDirectoryURL
        self.supportDirectoryURL = resolvedSupportDirectoryURL
        self.installStateDirectoryURL = resolvedInstallStateDirectoryURL
        self.legacyInstallStateDirectoryURL =
            legacyInstallStateDirectoryURL
            ?? (supportDirectoryURL == nil && installStateDirectoryURL == nil
                ? AgentIntegrationInstallStateLocation.legacyDevelopmentDirectoryURL
                : resolvedInstallStateDirectoryURL)
        self.fileManager = fileManager
        self.manifestWriter = manifestWriter
    }

    var rootDirectoryURL: URL {
        supportDirectoryURL.appending(path: "AgentIntegrations", directoryHint: .isDirectory)
    }

    var manifestURL: URL {
        installStateDirectoryURL.appending(path: "install-manifest.json")
    }

    var manifestStore: AgentInstallManifestStore<AgentIntegrationInstallManifest> {
        AgentInstallManifestStore(
            manifestURL: manifestURL,
            legacyManifestURL: legacyInstallStateDirectoryURL.appending(path: "install-manifest.json"),
            fileManager: fileManager
        )
    }

    func templateURL(provider: AgentIntegrationInstallProvider) -> URL {
        resourcesDirectoryURL.appending(path: provider.templateRelativePath)
    }

    func renderedFileURL(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup
    ) -> URL {
        rootDirectoryURL
            .appending(path: "rendered", directoryHint: .isDirectory)
            .appending(path: provider.rawValue, directoryHint: .isDirectory)
            .appending(path: stableSetupID(provider: provider, setup: setup), directoryHint: .isDirectory)
            .appending(path: provider.renderedFileName)
    }

    func render(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup
    ) throws -> AgentIntegrationRenderedInstall {
        guard setup.enabled else {
            throw AgentIntegrationInstallerError.providerDisabled(provider)
        }

        let templateURL = templateURL(provider: provider)
        guard fileManager.fileExists(atPath: templateURL.path) else {
            throw AgentIntegrationInstallerError.missingTemplate(templateURL)
        }

        try createPrivateDirectory(rootDirectoryURL)
        let renderedURL = renderedFileURL(provider: provider, setup: setup)
        try createPrivateDirectory(renderedURL.deletingLastPathComponent())
        for (source, destination) in templateFiles(provider: provider, templateURL: templateURL, entryURL: renderedURL) {
            guard fileManager.fileExists(atPath: source.path) else {
                throw AgentIntegrationInstallerError.missingTemplate(source)
            }
            try writePrivateFile(Data(contentsOf: source), to: destination)
        }

        return AgentIntegrationRenderedInstall(
            provider: provider,
            templateURL: templateURL,
            renderedURL: renderedURL,
            manifestURL: manifestURL
        )
    }

    func install(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup,
        homeDirectory: URL,
        updateOnly: Bool = false
    ) throws -> AgentIntegrationInstalledTemplate {
        guard setup.enabled else {
            throw AgentIntegrationInstallerError.providerDisabled(provider)
        }

        _ = try validateExecutablePath(setup.binaryPath)

        let lock = try acquireInstallStateLock()
        defer { lock.release() }

        var manifest = try installationManifest(provider: provider, setup: setup, homeDirectory: homeDirectory, updateOnly: updateOnly)
        let renderedSnapshots = try snapshots(at: renderedFileURL(provider: provider, setup: setup))
        let renderedInstall: AgentIntegrationRenderedInstall
        let installedURL = try destinationFileURL(
            provider: provider,
            homeDirectory: homeDirectory,
            configuredConfigHome: setup.configHome
        )
        let priorRecord = manifest.records.first { $0.matchesSetup(provider: provider) }
        let priorRenderedPath = priorRecord?.renderedPath
        let priorInstalledURL = (priorRecord?.installedPath).map { URL(fileURLWithPath: $0) }
        let destinationSnapshots = try snapshots(at: installedURL)
        let priorSnapshots = priorInstalledURL == installedURL ? [] : try priorInstalledURL.map { try snapshots(at: $0) } ?? []
        try verifyDestination(destinationSnapshots, priorInstalledURL: priorInstalledURL, priorRenderedPath: priorRenderedPath)
        if updateOnly {
            guard !Task.isCancelled, destinationSnapshots.allSatisfy({ $0.data != nil }),
                updateState(provider: provider, setup: setup, homeDirectory: homeDirectory) == .available
            else { throw AgentIntegrationInstallerError.installStateUnavailable }
        }

        do {
            // A single Remove button tracks one installed file per setup, so when an
            // install lands at a new path (e.g. a changed config home moves the
            // global destination) the previously tracked file would otherwise be
            // orphaned beyond reach of uninstall. Remove the old managed file first,
            // honoring the same modified-file safety check, before recording the new
            // location.
            if let priorInstalledURL, let priorRenderedPath,
                priorInstalledURL.resolvingSymlinksInPath() != installedURL.resolvingSymlinksInPath()
            {
                try removeManagedFile(
                    at: priorInstalledURL,
                    renderedPath: priorRenderedPath
                )
            }

            // Remove legacy installs before rendering: the V1 rendered filename
            // is also the new bridge filename for the same setup.
            renderedInstall = try render(provider: provider, setup: setup)
            try createProviderDirectory(installedURL.deletingLastPathComponent())
            for (source, destination) in zip(managedFiles(at: renderedInstall.renderedURL), managedFiles(at: installedURL)) {
                try writePrivateFile(Data(contentsOf: source), to: destination)
            }

            let record = installationRecord(provider: provider, setup: setup, renderedInstall: renderedInstall, installedURL: installedURL)
            manifest.upsert(record)
            try saveManifest(manifest)
        } catch let operationError {
            let rollback = destinationSnapshots + priorSnapshots + renderedSnapshots
            try throwAfterRollingBack(rollback, operationError: operationError)
        }

        return AgentIntegrationInstalledTemplate(
            renderedInstall: renderedInstall,
            installedURL: installedURL
        )
    }

    private func installationRecord(
        provider: AgentIntegrationInstallProvider, setup: AgentIntegrationSetup, renderedInstall: AgentIntegrationRenderedInstall,
        installedURL: URL
    ) -> AgentIntegrationInstallRecord {
        return AgentIntegrationInstallRecord(
            provider: provider,
            binaryPath: normalizedOptional(setup.binaryPath),
            configHome: normalizedOptional(setup.configHome),
            templatePath: renderedInstall.templateURL.path,
            renderedPath: renderedInstall.renderedURL.path,
            installedPath: installedURL.path
        )
    }

    private func verifyDestination(_ destinationSnapshots: [FileSnapshot], priorInstalledURL: URL?, priorRenderedPath: String?) throws {
        // A fresh render would erase the evidence needed to distinguish an
        // app update from a local edit. Check every surviving part first,
        // including the single-file OpenCode install that became the bridge.
        let previousFiles = priorInstalledURL.map { managedFiles(at: $0).map { $0.resolvingSymlinksInPath() } } ?? []
        let previousSources = priorRenderedPath.map { managedFiles(at: URL(fileURLWithPath: $0)) } ?? []
        for snapshot in destinationSnapshots where snapshot.data != nil {
            guard let index = previousFiles.firstIndex(of: snapshot.url.resolvingSymlinksInPath()), previousSources.indices.contains(index),
                let expected = try existingFileData(at: previousSources[index]), expected == snapshot.data
            else { throw AgentIntegrationInstallerError.installedFileModified(snapshot.url) }
        }
    }

    private func installationManifest(
        provider: AgentIntegrationInstallProvider, setup: AgentIntegrationSetup, homeDirectory: URL, updateOnly: Bool
    ) throws -> AgentIntegrationInstallManifest {
        var manifest: AgentIntegrationInstallManifest
        if updateOnly {
            manifest = try manifestStore.loadCurrentAssumingLock()
            guard !Task.isCancelled, updateState(provider: provider, setup: setup, homeDirectory: homeDirectory) == .available
            else { throw AgentIntegrationInstallerError.installStateUnavailable }
        } else {
            try manifestStore.importLegacyIfNeededAssumingLock()
            manifest = try loadManifestForMutationRecoveringEmptyUnsupported()
        }
        return manifest
    }

    @discardableResult
    func uninstall(provider: AgentIntegrationInstallProvider) throws -> URL? {
        let lock = try acquireInstallStateLock()
        defer { lock.release() }
        try manifestStore.importLegacyIfNeededAssumingLock()
        var manifest = try loadManifestForMutationRecoveringEmptyUnsupported()
        guard
            let index = manifest.records.firstIndex(where: {
                $0.matchesSetup(provider: provider)
            })
        else {
            return nil
        }
        guard let installedPath = manifest.records[index].installedPath else {
            return nil
        }

        let installedURL = URL(fileURLWithPath: installedPath)
        let installedSnapshots = try snapshots(at: installedURL)
        do {
            try removeManagedFile(at: installedURL, renderedPath: manifest.records[index].renderedPath)
            manifest.records.remove(at: index)
            try saveManifest(manifest)
        } catch let operationError {
            try throwAfterRollingBack(
                installedSnapshots,
                operationError: operationError
            )
        }
        return installedURL
    }

    /// Cap for status-time install/template reads (availability guard).
    static let maximumTemplateCompareByteCount = 512 * 1024
}

private extension AgentIntegrationInstallManifest {
    mutating func upsert(_ record: AgentIntegrationInstallRecord) {
        version = Self.currentVersion
        if let index = records.firstIndex(where: { $0.provider == record.provider }) {
            records[index] = record
        } else {
            records.append(record)
        }
    }
}

private extension AgentIntegrationInstallRecord {
    // Installs are global-only and one-per-provider, so the provider alone is
    // the manifest identity. Binary path and config home are attributes of that
    // single record; changing the config home moves the install rather than
    // creating a second record, which keeps the prior file reachable by the
    // orphan-removal step in `install`.
    func matchesSetup(provider: AgentIntegrationInstallProvider) -> Bool {
        self.provider == provider
    }
}
