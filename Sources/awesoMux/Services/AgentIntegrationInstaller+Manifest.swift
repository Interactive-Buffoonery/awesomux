import AwesoMuxConfig
import Foundation

extension AgentIntegrationInstaller {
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

    func saveManifest(_ manifest: AgentIntegrationInstallManifest) throws {
        var manifest = manifest
        manifest.version = AgentIntegrationInstallManifest.currentVersion
        if let manifestWriter {
            try manifestWriter(manifest)
            return
        }
        try manifestStore.save(manifest)
    }

    func loadManifestForMutationRecoveringEmptyUnsupported() throws
        -> AgentIntegrationInstallManifest
    {
        do {
            return try manifestStore.loadForMutationRecoveringEmptyUnsupported()
        } catch let error as AgentInstallManifestLoadError {
            throw installerError(for: error)
        }
    }

    func manifest(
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

    func acquireInstallStateLock() throws -> AgentIntegrationInstallStateLock {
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

    func createPrivateDirectory(_ url: URL) throws {
        try createDirectory(url, preservesExistingPermissions: false)
    }

    func createProviderDirectory(_ url: URL) throws {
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

    func writePrivateFile(_ data: Data, to url: URL) throws {
        try fileManager.writeOwnerOnlyFile(at: url, contents: data)
    }

    func stableSetupID(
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
