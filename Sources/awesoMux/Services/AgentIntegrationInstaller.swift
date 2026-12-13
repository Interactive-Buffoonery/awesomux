import AwesoMuxConfig
import Foundation

enum AgentIntegrationInstallProvider: String, Codable, CaseIterable, Hashable, Sendable {
    case openCode = "open_code"
    case pi

    var templateRelativePath: String {
        switch self {
        case .openCode:
            "AgentIntegrations/open_code/awesomux-opencode-status.js.template"
        case .pi:
            "AgentIntegrations/pi/awesomux-pi-status.ts.template"
        }
    }

    var renderedFileName: String {
        switch self {
        case .openCode:
            "awesomux-opencode-status/index.js"
        case .pi:
            "awesomux-pi-status.ts"
        }
    }

    func globalConfigHome(homeDirectory: URL) -> URL {
        switch self {
        case .openCode:
            homeDirectory
                .appending(path: ".config", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)
        case .pi:
            homeDirectory
                .appending(path: ".pi", directoryHint: .isDirectory)
                .appending(path: "agent", directoryHint: .isDirectory)
        }
    }

    func globalExtensionDirectory(configHome: URL) -> URL {
        switch self {
        case .openCode:
            configHome.appending(path: "plugins", directoryHint: .isDirectory)
        case .pi:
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

    private var manifestStore: AgentInstallManifestStore<AgentIntegrationInstallManifest> {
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

        var manifest: AgentIntegrationInstallManifest
        if updateOnly {
            manifest = try manifestStore.loadCurrentAssumingLock()
            guard !Task.isCancelled, updateState(provider: provider, setup: setup, homeDirectory: homeDirectory) == .available
            else { throw AgentIntegrationInstallerError.installStateUnavailable }
        } else {
            try manifestStore.importLegacyIfNeededAssumingLock()
            manifest = try loadManifestForMutationRecoveringEmptyUnsupported()
        }
        let renderedSnapshots = try snapshots(at: renderedFileURL(provider: provider, setup: setup))
        let renderedInstall: AgentIntegrationRenderedInstall
        let installedURL = try destinationFileURL(
            provider: provider,
            homeDirectory: homeDirectory,
            configuredConfigHome: setup.configHome
        )
        let priorRecord = manifest.records.first { $0.matchesSetup(provider: provider) }
        let priorInstalledPath = priorRecord?.installedPath
        let priorRenderedPath = priorRecord?.renderedPath
        let priorInstalledURL = priorInstalledPath.map { URL(fileURLWithPath: $0) }
        let destinationSnapshots = try snapshots(at: installedURL)
        let priorSnapshots = priorInstalledURL == installedURL ? [] : try priorInstalledURL.map { try snapshots(at: $0) } ?? []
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

            let record = AgentIntegrationInstallRecord(
                provider: provider,
                binaryPath: normalizedOptional(setup.binaryPath),
                configHome: normalizedOptional(setup.configHome),
                templatePath: renderedInstall.templateURL.path,
                renderedPath: renderedInstall.renderedURL.path,
                installedPath: installedURL.path
            )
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

    enum UpdateState: Equatable, Sendable {
        case current, available, repair, modified
    }

    /// Only a complete install at this setup's original destination qualifies.
    /// Recheck under the install lock before replacing any file.
    func updateState(
        provider: AgentIntegrationInstallProvider, setup: AgentIntegrationSetup, homeDirectory: URL
    ) -> UpdateState {
        guard setup.enabled, (setup.additionalConfigHomes ?? []).isEmpty,
            case .loaded(let manifest) = loadManifestState(),
            manifest.version == AgentIntegrationInstallManifest.currentVersion,
            manifest.records.count(where: { $0.provider == provider }) == 1,
            let record = manifest.records.first(where: { $0.provider == provider }),
            record.binaryPath == normalizedOptional(setup.binaryPath),
            record.configHome == normalizedOptional(setup.configHome),
            let entry = try? destinationFileURL(provider: provider, homeDirectory: homeDirectory, configuredConfigHome: setup.configHome),
            record.installedPath == entry.path
        else { return .repair }
        let rendered = renderedFileURL(provider: provider, setup: setup)
        guard record.renderedPath == rendered.path,
            (try? fileManager.attributesOfItem(atPath: manifestURL.path)[.type]) as? FileAttributeType == .typeRegular
        else { return .repair }
        do {
            try validatePackageDirectory(at: entry)
            try validatePackageDirectory(at: rendered)
            // The configured home can point into a dotfiles checkout. Only
            // resolve that prefix, keeping the managed directories and files literal.
            let configHome = try configHomeURL(setup.configHome, defaultURL: provider.globalConfigHome(homeDirectory: homeDirectory))
            let resolvedEntry = provider.globalExtensionDirectory(configHome: configHome.resolvingSymlinksInPath())
                .appending(path: provider.renderedFileName)
            var changed = false
            var missing = false
            for ((source, file), baseline) in zip(
                templateFiles(provider: provider, templateURL: templateURL(provider: provider), entryURL: resolvedEntry),
                managedFiles(at: rendered)
            ) {
                guard fileManager.fileExists(atPath: file.path) else {
                    missing = true
                    continue
                }
                guard let installed = checkedContents(file), let original = checkedContents(baseline), installed == original,
                    let bundled = checkedContents(source)
                else { return .modified }
                if installed != bundled { changed = true }
            }
            if missing { return .repair }
            return changed ? .available : .current
        } catch {
            return .modified
        }
    }

    private func checkedContents(_ file: URL) -> Data? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumTemplateCompareByteCount,
            file.resolvingSymlinksInPath().path == file.standardizedFileURL.path
        else { return nil }
        return try? Data(contentsOf: file)
    }

    private func isOpenCodePackageEntry(_ url: URL) -> Bool {
        url.lastPathComponent == "index.js" && url.deletingLastPathComponent().lastPathComponent == "awesomux-opencode-status"
    }

    private func managedFiles(at entry: URL) -> [URL] {
        isOpenCodePackageEntry(entry)
            ? [entry, entry.deletingLastPathComponent().appending(path: "tui.js"), openCodeBridgeURL(for: entry)]
            : [entry]
    }

    private func openCodeBridgeURL(for entry: URL) -> URL {
        entry.deletingLastPathComponent().deletingLastPathComponent().appending(path: "awesomux-opencode-status.js")
    }

    private func templateFiles(provider: AgentIntegrationInstallProvider, templateURL: URL, entryURL: URL) -> [(URL, URL)] {
        var files = [(templateURL, entryURL)]
        if provider == .openCode {
            files.append(
                (
                    templateURL.deletingLastPathComponent().appending(path: "awesomux-opencode-tui.js.template"),
                    entryURL.deletingLastPathComponent().appending(path: "tui.js")
                ))
            files.append(
                (
                    templateURL.deletingLastPathComponent().appending(path: "awesomux-opencode-legacy.js.template"),
                    openCodeBridgeURL(for: entryURL)
                ))
        }
        return files
    }

    private func validatePackageDirectory(at entry: URL) throws {
        guard isOpenCodePackageEntry(entry) else { return }
        let bridge = openCodeBridgeURL(for: entry)
        if (try? fileManager.attributesOfItem(atPath: bridge.path)[.type]) as? FileAttributeType == .typeSymbolicLink {
            throw AgentIntegrationInstallerError.installedFileModified(bridge)
        }
        let directory = entry.deletingLastPathComponent()
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else {
            throw AgentIntegrationInstallerError.installedFileModified(directory)
        }
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
        for file in files {
            guard ["index.js", "tui.js"].contains(file.lastPathComponent),
                try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
            else { throw AgentIntegrationInstallerError.installedFileModified(file) }
        }
    }

    private func snapshots(at entry: URL) throws -> [FileSnapshot] {
        try validatePackageDirectory(at: entry)
        return try managedFiles(at: entry).map { file in
            if let attributes = try? fileManager.attributesOfItem(atPath: file.path),
                attributes[.type] as? FileAttributeType != .typeRegular
            {
                throw AgentIntegrationInstallerError.installedFileModified(file)
            }
            return FileSnapshot(data: try existingFileData(at: file), url: file)
        }
    }

    private func removeManagedFile(at installedURL: URL, renderedPath: String) throws {
        try validatePackageDirectory(at: installedURL)
        let renderedURL = URL(fileURLWithPath: renderedPath)
        let files = managedFiles(at: installedURL)
        let sources = managedFiles(at: renderedURL)
        guard files.count == sources.count else {
            throw AgentIntegrationInstallerError.installedFileModified(installedURL)
        }
        // Validate every part before removing any, so a modified client cannot
        // leave the server part removed while its manifest still claims both.
        for (file, source) in zip(files, sources) where fileManager.fileExists(atPath: file.path) {
            guard let expected = try existingFileData(at: source), try Data(contentsOf: file) == expected else {
                throw AgentIntegrationInstallerError.installedFileModified(file)
            }
        }
        for file in files where fileManager.fileExists(atPath: file.path) {
            try fileManager.removeItem(at: file)
        }
        if isOpenCodePackageEntry(installedURL), fileManager.fileExists(atPath: installedURL.deletingLastPathComponent().path) {
            try fileManager.removeItem(at: installedURL.deletingLastPathComponent())
        }
    }

    private func existingFileData(at url: URL) throws -> Data? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    private func restoreFile(_ data: Data?, at url: URL) throws {
        if let data {
            try createProviderDirectory(url.deletingLastPathComponent())
            try writePrivateFile(data, to: url)
        } else if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        let directory = url.deletingLastPathComponent()
        if data == nil, directory.lastPathComponent == "awesomux-opencode-status",
            fileManager.fileExists(atPath: directory.path),
            try fileManager.contentsOfDirectory(atPath: directory.path).isEmpty
        {
            try fileManager.removeItem(at: directory)
        }
    }

    private func throwAfterRollingBack(
        _ snapshots: [FileSnapshot],
        operationError: Error
    ) throws -> Never {
        var firstFailure: (url: URL, error: Error)?
        for snapshot in snapshots {
            do {
                try restoreFile(snapshot.data, at: snapshot.url)
            } catch {
                if firstFailure == nil {
                    firstFailure = (snapshot.url, error)
                }
            }
        }

        if let firstFailure {
            throw AgentIntegrationInstallerError.fileRollbackFailed(
                firstFailure.url,
                operationError: operationError.localizedDescription,
                rollbackError: firstFailure.error.localizedDescription
            )
        }
        throw operationError
    }

    private struct FileSnapshot {
        var data: Data?
        var url: URL
    }

    func destinationFileURL(
        provider: AgentIntegrationInstallProvider,
        homeDirectory: URL,
        configuredConfigHome: String? = nil
    ) throws -> URL {
        let configHome = try configHomeURL(
            configuredConfigHome,
            defaultURL: provider.globalConfigHome(homeDirectory: homeDirectory)
        )
        let directory = provider.globalExtensionDirectory(configHome: configHome)
        return directory.appending(path: provider.renderedFileName)
    }

    func validateExecutablePath(_ path: String?) throws -> URL? {
        guard let path = normalizedOptional(path) else {
            return nil
        }
        guard path.hasPrefix("/") else {
            throw AgentIntegrationInstallerError.invalidPath(path)
        }

        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AgentIntegrationInstallerError.executableNotFound(url)
        }
        guard !isDirectory.boolValue else {
            throw AgentIntegrationInstallerError.executableIsDirectory(url)
        }
        guard fileManager.isExecutableFile(atPath: url.path) else {
            throw AgentIntegrationInstallerError.executableNotExecutable(url)
        }

        return url
    }

    func validateConfigHomePath(_ path: String?) throws -> URL? {
        guard let path = normalizedOptional(path) else {
            return nil
        }
        return try configHomeURL(path, defaultURL: nil)
    }

    func loadManifest() throws -> AgentIntegrationInstallManifest {
        try manifest(from: manifestStore.loadState())
    }

    func loadManifestState() -> AgentInstallManifestLoadState<AgentIntegrationInstallManifest> {
        manifestStore.loadStateReadOnly()
    }

    private func saveManifest(_ manifest: AgentIntegrationInstallManifest) throws {
        var manifest = manifest
        manifest.version = AgentIntegrationInstallManifest.currentVersion
        if let manifestWriter {
            try manifestWriter(manifest)
            return
        }
        try manifestStore.save(manifest)
    }

    private func loadManifestForMutationRecoveringEmptyUnsupported() throws
        -> AgentIntegrationInstallManifest
    {
        do {
            return try manifestStore.loadForMutationRecoveringEmptyUnsupported()
        } catch let error as AgentInstallManifestLoadError {
            throw installerError(for: error)
        }
    }

    private func manifest(
        from state: AgentInstallManifestLoadState<AgentIntegrationInstallManifest>
    ) throws -> AgentIntegrationInstallManifest {
        switch state {
        case .missing:
            return .empty
        case .loaded(let manifest):
            return manifest
        case .failed(let error):
            throw installerError(for: error)
        }
    }

    private func installerError(
        for error: AgentInstallManifestLoadError
    ) -> AgentIntegrationInstallerError {
        switch error {
        case .unreadable:
            .installManifestUnreadable
        case .corrupt:
            .installManifestCorrupt
        case .busy:
            .installStateBusy
        case .unavailable:
            .installStateUnavailable
        case .recoverableUnsupportedVersion(let version):
            .unsupportedManifestVersion(version)
        case .unsupportedVersion(let version):
            .unsupportedManifestVersion(version)
        }
    }

    private func acquireInstallStateLock() throws -> AgentIntegrationInstallStateLock {
        do {
            return try AgentIntegrationInstallStateLock.acquire(
                in: installStateDirectoryURL,
                fileManager: fileManager
            )
        } catch AgentIntegrationInstallStateLockError.busy {
            throw AgentIntegrationInstallerError.installStateBusy
        }
    }

    private func configHomeURL(_ path: String?, defaultURL: URL?) throws -> URL {
        guard let path = normalizedOptional(path) else {
            if let defaultURL {
                return defaultURL
            }
            throw AgentIntegrationInstallerError.invalidPath("")
        }
        guard path.hasPrefix("/") else {
            throw AgentIntegrationInstallerError.invalidPath(path)
        }

        let url = URL(fileURLWithPath: path, isDirectory: true)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        {
            throw AgentIntegrationInstallerError.configHomeIsNotDirectory(url)
        }
        return url
    }

    private func createPrivateDirectory(_ url: URL) throws {
        try createDirectory(url, preservesExistingPermissions: false)
    }

    private func createProviderDirectory(_ url: URL) throws {
        try createDirectory(url, preservesExistingPermissions: true)
    }

    private func createDirectory(_ url: URL, preservesExistingPermissions: Bool) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw AgentIntegrationInstallerError.configHomeIsNotDirectory(url)
            }
            if !preservesExistingPermissions {
                do {
                    try fileManager.setOwnerOnlyPermissions(onDirectoryAt: url)
                } catch {
                    throw AgentIntegrationInstallerError.directoryPermissionsUpdateFailed(
                        url,
                        error.localizedDescription
                    )
                }
            }
        } else {
            try fileManager.createOwnerOnlyDirectory(at: url)
        }
    }

    private func writePrivateFile(_ data: Data, to url: URL) throws {
        try fileManager.writeOwnerOnlyFile(at: url, contents: data)
    }

    private func stableSetupID(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup
    ) -> String {
        let key = [
            provider.rawValue,
            normalizedOptional(setup.binaryPath) ?? "",
            normalizedOptional(setup.configHome) ?? "",
        ].joined(separator: "\u{1F}")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    func normalizedOptional(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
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
