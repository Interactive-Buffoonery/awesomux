import AwesoMuxConfig
import Foundation

extension AgentIntegrationInstaller {
    enum UpdateState: Equatable, Sendable {
        case current, available, repair, modified, unsupportedFolders
    }

    /// Only a complete install at this setup's original destination qualifies.
    /// Recheck under the install lock before replacing any file.
    func updateState(
        provider: AgentIntegrationInstallProvider, setup: AgentIntegrationSetup, homeDirectory: URL
    ) -> UpdateState {
        guard (setup.additionalConfigHomes ?? []).isEmpty else { return .unsupportedFolders }
        guard setup.enabled,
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
            var changed = false
            var missing = false
            for ((source, file), baseline) in zip(
                templateFiles(provider: provider, templateURL: templateURL(provider: provider), entryURL: entry),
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

    // Parent folders may be linked into a dotfiles checkout. Check the file
    // itself here and the OpenCode package directory in validatePackageDirectory.
    private func checkedContents(_ file: URL) -> Data? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumTemplateCompareByteCount
        else { return nil }
        return try? Data(contentsOf: file)
    }

    private func isOpenCodePackageEntry(_ url: URL) -> Bool {
        url.lastPathComponent == "index.js" && url.deletingLastPathComponent().lastPathComponent == "awesomux-opencode-status"
    }

    func managedFiles(at entry: URL) -> [URL] {
        isOpenCodePackageEntry(entry)
            ? [entry, entry.deletingLastPathComponent().appending(path: "tui.js"), openCodeBridgeURL(for: entry)]
            : [entry]
    }

    private func openCodeBridgeURL(for entry: URL) -> URL {
        entry.deletingLastPathComponent().deletingLastPathComponent().appending(path: "awesomux-opencode-status.js")
    }

    func templateFiles(provider: AgentIntegrationInstallProvider, templateURL: URL, entryURL: URL) -> [(URL, URL)] {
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

    func snapshots(at entry: URL) throws -> [FileSnapshot] {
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

    func removeManagedFile(at installedURL: URL, renderedPath: String) throws {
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

    func existingFileData(at url: URL) throws -> Data? {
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

    func throwAfterRollingBack(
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

    struct FileSnapshot {
        var data: Data?
        var url: URL
    }
}
