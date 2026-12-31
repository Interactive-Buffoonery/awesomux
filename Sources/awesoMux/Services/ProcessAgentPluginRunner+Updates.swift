import AwesoMuxConfig
import Foundation
import SecureFileIO

extension ProcessAgentPluginRunner {
    enum ClaudeUpdate {
        case current
        case reviewedInstall(missingFiles: Bool = false)
        case localChanges
        case verified(URL)
    }

    /// Only a plugin loaded in place can update without executing an install,
    /// changing provider settings, or making a trust decision. One rendered
    /// tree serves all config homes, so a shared install needs explicit review.
    func claudeUpdate(setup: AgentIntegrationSetup, cachedCopies: [String] = []) -> ClaudeUpdate {
        let manifest = loadInstallManifestReadOnly()
        let home = pluginConfigHome(provider: .claudeCode, setup: setup)
        let root = renderer.renderedTreeURL(provider: .claudeCode)
        let record = manifest.record(for: .claudeCode, configHome: home)
        guard let ref = try? marketplaceRef(provider: .claudeCode), let helper = helperPathResolver(),
            let current = AgentPluginSourceFingerprint.digest(provider: .claudeCode, resourcesDirectoryURL: renderer.resourcesDirectoryURL)
        else { return .localChanges }
        if let failure = claudeDirectoryFailure(root: root, cachedCopies: cachedCopies) { return failure }
        let legacy = AgentPluginMarketplaceRef.legacyClaude
        let hasLegacyFolder =
            (record == nil || record?.pluginRef == legacy)
            && renderer.fileManager.fileExists(atPath: root.appending(path: "plugins/\(legacy.pluginName)").path)
        let installedRef = hasLegacyFolder ? legacy : ref
        let prefix = "plugins/\(installedRef.pluginName)/"
        let destination = root.appending(path: prefix, directoryHint: .isDirectory)
        let marketplace = AgentPluginSourceFingerprint.claudeMarketplacePath
        let managed = AgentPluginSourceFingerprint.claudePaths(pluginName: installedRef.pluginName, includesDocuments: true)
        guard let absent = missingManagedFiles(at: root, paths: managed + [marketplace]) else { return .localChanges }
        // Early versions shipped without the document skill.
        let paths = AgentPluginSourceFingerprint.claudePaths(
            pluginName: installedRef.pluginName,
            includesDocuments: !absent.contains(prefix + AgentPluginSourceFingerprint.claudeDocumentSkillPath)
        )
        let allPaths = paths + [marketplace]
        func installed(_ path: String) -> Data? {
            readClaudeFile(root.appending(path: path))
        }
        let bundle = renderer.bundledTreeURL(provider: .claudeCode)
        let catalog = installed(marketplace)
        let sameCatalog = catalog != nil && catalog == (try? Data(contentsOf: bundle.appending(path: marketplace)))
        let installation = ClaudeInstallation(
            root: root, record: record, ref: ref, installedRef: installedRef, prefix: prefix, paths: paths, managed: managed,
            absent: absent, sameCatalog: sameCatalog, current: current, bundle: bundle)
        guard cachesAreIntact(cachedCopies, installation: installation, installed: installed) else { return .localChanges }
        func source(_ path: String) -> Data? {
            claudeSource(path, installation: installation, helper: helper, installed: installed)
        }
        let observed = AgentPluginSourceFingerprint.digest(paths: paths, content: source)
        if sameCatalog && observed == current { return .current }
        guard installedRef == ref, sameCatalog, let record, let observed, observed == record.sourceContentDigest else {
            return reviewClaudeInstallation(installation, allPaths: allPaths, installed: installed, source: source)
        }
        // Check integrity before choosing either update path. The reviewed
        // installer also replaces the rendered files.
        guard setup.enabled, manifest.version == AgentPluginInstallManifest.currentVersion,
            AgentPluginInstallManifest.sameFolder(record.marketplaceRoot, root.path),
            record.binaryPath == resolvedExecutable(provider: .claudeCode, setup: setup),
            record.helperPath == helper.path, renderer.fileManager.isExecutableFile(atPath: helper.path),
            record.pluginRef == ref, (setup.additionalConfigHomes ?? []).isEmpty,
            manifest.records.count(where: { $0.provider == .claudeCode }) == 1
        else { return .reviewedInstall() }
        return .verified(destination)
    }

    private struct ClaudeInstallation {
        let root: URL
        let record: AgentPluginInstallRecord?
        let ref: AgentPluginMarketplaceRef
        let installedRef: AgentPluginMarketplaceRef
        let prefix: String
        let paths: [String]
        let managed: [String]
        let absent: Set<String>
        let sameCatalog: Bool
        let current: String
        let bundle: URL
    }

    private func claudeDirectoryFailure(root: URL, cachedCopies: [String]) -> ClaudeUpdate? {
        // A missing child is safe to recreate only inside real app-owned
        // directories. Never follow a link while looking for a missing root.
        let missing: ClaudeUpdate = cachedCopies.isEmpty ? .reviewedInstall(missingFiles: true) : .localChanges
        for folder in [renderer.supportDirectoryURL, renderer.rootDirectoryURL, root.deletingLastPathComponent(), root] {
            do {
                let attributes = try renderer.fileManager.attributesOfItem(atPath: folder.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else { return .localChanges }
            } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                return missing
            } catch {
                return .localChanges
            }
        }
        return nil
    }

    private func readClaudeFile(_ file: URL) -> Data? {
        (try? SecureFileReader.read(at: file, maximumBytes: 1_048_576, symlinkPolicy: .rejectFinalComponent))?.data
    }

    private func cachesAreIntact(_ cachedCopies: [String], installation: ClaudeInstallation, installed: (String) -> Data?) -> Bool {
        let prefix = installation.prefix
        let paths = installation.paths
        for path in cachedCopies {
            guard path.hasPrefix("/") else { return false }
            let cache = URL(fileURLWithPath: path, isDirectory: true)
            let files = paths.map { String($0.dropFirst(prefix.count)) }
            let mirrorsMarket =
                missingManagedFiles(at: cache, paths: files)?.isEmpty == true
                && files.allSatisfy { file in
                    guard let data = readClaudeFile(cache.appending(path: file)) else { return false }
                    return data == installed(prefix + file)
                }
            guard mirrorsMarket || cacheMatchesReceipt(cache, installation: installation) else { return false }
        }
        return true
    }

        // Another profile's update or an older app's status check can
        // refresh the shared marketplace without changing this profile's
        // versioned cache. Verify that cache against its own receipt.
    private func cacheMatchesReceipt(_ cache: URL, installation: ClaudeInstallation) -> Bool {
        let record = installation.record
        let root = installation.root
        let ref = installation.ref
        let legacy = AgentPluginMarketplaceRef.legacyClaude
            guard let record, let expected = record.sourceContentDigest,
                record.pluginRef == ref || record.pluginRef == legacy,
                AgentPluginInstallManifest.sameFolder(record.marketplaceRoot, root.path)
            else { return false }
            let cachePaths = AgentPluginSourceFingerprint.claudePaths(
                pluginName: record.pluginName,
                includesDocuments: renderer.fileManager.fileExists(
                    atPath: cache.appending(path: AgentPluginSourceFingerprint.claudeDocumentSkillPath).path
                )
            )
            let prefix = "plugins/\(record.pluginName)/"
            func relative(_ path: String) -> String { String(path.dropFirst(prefix.count)) }
            guard missingManagedFiles(at: cache, paths: cachePaths.map(relative))?.isEmpty == true else { return false }
            let format = record.renderedContentDigest == nil ? "1" : AgentPluginTemplateRenderer.renderFormatVersion
            let digest = AgentPluginSourceFingerprint.digest(paths: cachePaths, renderFormatVersion: format) { path in
                let file = relative(path)
            guard let data = readClaudeFile(cache.appending(path: file)) else { return nil }
                return file == "hooks/hooks.json" ? renderer.sourceHooks(from: data, helperPath: record.helperPath) : data
            }
            return digest == expected
        }

    private func claudeSource(_ path: String, installation: ClaudeInstallation, helper: AgentHookHelperPath, installed: (String) -> Data?)
        -> Data?
    {
        let prefix = installation.prefix
        let record = installation.record
            guard let data = installed(path) else { return nil }
            if path == prefix + "hooks/hooks.json" {
                if let record, record.helperPath != helper.path {
                    let original = renderer.sourceHooks(from: data, helperPath: record.helperPath)
                    if original != nil || record.renderedContentDigest != nil { return original }
                }
                return renderer.sourceHooks(from: data, helperPath: helper.path)
            }
            return data
        }

    private func reviewClaudeInstallation(
        _ installation: ClaudeInstallation, allPaths: [String], installed: (String) -> Data?, source: (String) -> Data?
    ) -> ClaudeUpdate {
        let root = installation.root
        let record = installation.record
        let installedRef = installation.installedRef
        let legacy = AgentPluginMarketplaceRef.legacyClaude
        let absent = installation.absent
        let ref = installation.ref
        let marketplace = AgentPluginSourceFingerprint.claudeMarketplacePath
            // Remove leaves the generated marketplace behind. Without a
            // receipt, only exact shipped bytes qualify for a reviewed install.
            let matchesOrigin =
                record.map {
                    ($0.pluginRef == installedRef || $0.pluginRef == legacy)
                        && AgentPluginInstallManifest.sameFolder($0.marketplaceRoot, root.path)
                } ?? true
            if matchesOrigin, record?.renderedContentDigest == nil,
                let shipped = AgentPluginSourceFingerprint.digest(paths: allPaths, renderFormatVersion: "1", content: source),
                AgentPluginSourceFingerprint.earlierClaudeBundles.contains(shipped)
            {
                return .reviewedInstall()
            }
            // A changed renderer or catalog requires provider review. An exact
            // snapshot distinguishes a previous install from a local edit.
            if let expected = record?.renderedContentDigest,
                AgentPluginSourceFingerprint.digest(
                    paths: allPaths, renderFormatVersion: AgentPluginSourceFingerprint.snapshotVersion, content: installed) == expected
            {
                return .reviewedInstall()
            }
            // Reconstruct only missing files in memory. Every surviving byte
            // must still verify before a confirmed reinstall can replace it.
        if !absent.isEmpty, installedRef == ref, installation.sameCatalog || absent.contains(marketplace),
                let restored = AgentPluginSourceFingerprint.digest(
                paths: installation.managed,
                    content: { path in
                    absent.contains(path) ? try? Data(contentsOf: installation.bundle.appending(path: path)) : source(path)
                    })
            {
                let matchesReceipt =
                    record.map {
                        $0.pluginRef == ref && AgentPluginInstallManifest.sameFolder($0.marketplaceRoot, root.path)
                            && restored == $0.sourceContentDigest
                    } ?? false
            if restored == installation.current || matchesReceipt { return .reviewedInstall(missingFiles: true) }
            }
            return .localChanges
        }

    private func managedDirectories(for paths: [String]) -> Set<String> {
        var directories = Set<String>()
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                directories.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return directories
    }

    /// An unreadable directory, link or unexpected entry is not evidence
    /// that a file is missing. Reject the tree before following children.
    private func missingManagedFiles(at root: URL, paths: [String]) -> Set<String>? {
        let files = renderer.fileManager
        let attributes = try? files.attributesOfItem(atPath: root.path)
        guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return nil }
        let marketplace = paths.contains(AgentPluginSourceFingerprint.claudeMarketplacePath)
        var missing = Set(paths)
        let directories = managedDirectories(for: paths)
        var pending = [""]
        while let folder = pending.popLast() {
            let directory = folder.isEmpty ? root : root.appending(path: folder)
            guard let entries = try? files.contentsOfDirectory(atPath: directory.path) else { return nil }
            for name in entries {
                let path = folder.isEmpty ? name : folder + "/" + name
                let attributes = try? files.attributesOfItem(atPath: directory.appending(path: name).path)
                switch attributes?[.type] as? FileAttributeType {
                case .typeDirectory where directories.contains(path):
                    pending.append(path)
                case .typeRegular:
                    if marketplace && path == ".DS_Store" { continue }
                    guard missing.remove(path) != nil else { return nil }
                default: return nil
                }
            }
        }
        return missing
    }

    func updateClaudeInPlace(
        setup: AgentIntegrationSetup,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async -> AgentPluginActionOutcome {
        let deferred = AgentPluginActionOutcome(
            status: .updateAvailable(
                String(
                    localized: "Check status again before updating this plugin.",
                    comment: "A status plugin changed before an in-place update could start"
                )))
        guard let helper = helperPathResolver(), case .verified(let destination) = claudeUpdate(setup: setup) else { return deferred }
        let files = renderer.fileManager
        do {
            let stage = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
            defer { try? files.removeItem(at: stage) }
            let staging = AgentPluginTemplateRenderer(
                resourcesDirectoryURL: renderer.resourcesDirectoryURL, supportDirectoryURL: stage,
                fileManager: files, bundleIdentifier: renderer.bundleIdentifier
            )
            var tree = try staging.render(provider: .claudeCode, setup: setup, helperPath: helper)
            let ref = try AgentPluginMarketplaceRef.read(fromRenderedTreeAt: tree.marketplaceRootURL, fileManager: files)
            let plugin = tree.marketplaceRootURL.appending(path: "plugins/\(ref.pluginName)", directoryHint: .isDirectory)

            guard await stillCurrent(), !Task.isCancelled, case .verified(destination) = claudeUpdate(setup: setup) else { return deferred }
            _ = try files.replaceItemAt(destination, withItemAt: plugin, options: .usingNewMetadataOnly)
            tree.marketplaceRootURL = renderer.renderedTreeURL(provider: .claudeCode)
            let warning = recordInstallWarning(provider: .claudeCode, setup: setup, tree: tree, ref: ref)
            return AgentPluginActionOutcome(
                status: .enabled,
                guidance: warning
                    ?? String(
                        localized: "Updated. Run /reload-plugins in open Claude sessions or restart them.",
                        comment: "Claude status plugin updated in place"
                    ))
        } catch {
            return AgentPluginActionOutcome(
                status: .updateAvailable(
                    String(
                        localized: "Couldn’t update the status plugin. \(error.localizedDescription)",
                        comment: "The in-place status plugin update failed"
                    )))
        }
    }
}
