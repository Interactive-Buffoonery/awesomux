import AwesoMuxConfig
import Foundation
import SecureFileIO

extension ProcessAgentPluginRunner {
    enum ClaudeUpdate {
        case current
        case reviewedInstall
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

        // A missing child is safe to recreate only inside real app-owned
        // directories. Never follow a link while looking for a missing root.
        let missing: ClaudeUpdate = cachedCopies.isEmpty ? .reviewedInstall : .localChanges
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

        let legacy = AgentPluginMarketplaceRef.legacyClaude
        let hasLegacyFolder =
            (record == nil || record?.pluginRef == legacy)
            && renderer.fileManager.fileExists(atPath: root.appending(path: "plugins/\(legacy.pluginName)").path)
        let installedRef = hasLegacyFolder ? legacy : ref
        let prefix = "plugins/\(installedRef.pluginName)/"
        let destination = root.appending(path: prefix, directoryHint: .isDirectory)
        let skill = destination.appending(path: AgentPluginSourceFingerprint.claudeDocumentSkillPath)
        let paths = AgentPluginSourceFingerprint.claudePaths(
            pluginName: installedRef.pluginName, includesDocuments: renderer.fileManager.fileExists(atPath: skill.path)
        )
        let marketplace = AgentPluginSourceFingerprint.claudeMarketplacePath
        let allPaths = paths + [marketplace]
        func read(_ file: URL) -> Data? {
            (try? SecureFileReader.read(at: file, maximumBytes: 1_048_576, symlinkPolicy: .rejectFinalComponent))?.data
        }
        func installed(_ path: String) -> Data? {
            read(root.appending(path: path))
        }
        let complete = hasOnlyManagedFiles(at: root, paths: allPaths)
        guard complete || hasOnlyManagedFiles(at: root, paths: [marketplace]) else { return .localChanges }
        let catalog = installed(marketplace)
        let sameCatalog =
            catalog != nil
            && catalog == (try? Data(contentsOf: renderer.bundledTreeURL(provider: .claudeCode).appending(path: marketplace)))
        guard complete else { return sameCatalog ? missing : .localChanges }

        // Another profile's update or an older app's status check can
        // refresh the shared marketplace without changing this profile's
        // versioned cache. Verify that cache against its own receipt.
        func cacheMatchesReceipt(_ cache: URL) -> Bool {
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
            guard hasOnlyManagedFiles(at: cache, paths: cachePaths.map(relative)) else { return false }
            let format = record.renderedContentDigest == nil ? "1" : AgentPluginTemplateRenderer.renderFormatVersion
            let digest = AgentPluginSourceFingerprint.digest(paths: cachePaths, renderFormatVersion: format) { path in
                let file = relative(path)
                guard let data = read(cache.appending(path: file)) else { return nil }
                return file == "hooks/hooks.json" ? renderer.sourceHooks(from: data, helperPath: record.helperPath) : data
            }
            return digest == expected
        }

        for path in cachedCopies {
            guard path.hasPrefix("/") else { return .localChanges }
            let cache = URL(fileURLWithPath: path, isDirectory: true)
            let files = paths.map { String($0.dropFirst(prefix.count)) }
            let mirrorsMarket =
                hasOnlyManagedFiles(at: cache, paths: files)
                && files.allSatisfy { file in
                    guard let data = read(cache.appending(path: file)) else { return false }
                    return data == installed(prefix + file)
                }
            guard mirrorsMarket || cacheMatchesReceipt(cache) else { return .localChanges }
        }

        func source(_ path: String) -> Data? {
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
        let observed = AgentPluginSourceFingerprint.digest(paths: paths, content: source)
        if sameCatalog && observed == current { return .current }
        guard installedRef == ref, sameCatalog, let record, let observed, observed == record.sourceContentDigest else {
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
                return .reviewedInstall
            }
            // A changed renderer or catalog requires provider review. An exact
            // snapshot distinguishes a previous install from a local edit.
            if let expected = record?.renderedContentDigest,
                AgentPluginSourceFingerprint.digest(
                    paths: allPaths, renderFormatVersion: AgentPluginSourceFingerprint.snapshotVersion, content: installed) == expected
            {
                return .reviewedInstall
            }
            return .localChanges
        }
        // Check integrity before choosing either update path. The reviewed
        // installer also replaces the rendered files.
        guard setup.enabled, manifest.version == AgentPluginInstallManifest.currentVersion,
            AgentPluginInstallManifest.sameFolder(record.marketplaceRoot, root.path),
            record.binaryPath == resolvedExecutable(provider: .claudeCode, setup: setup),
            record.helperPath == helper.path, renderer.fileManager.isExecutableFile(atPath: helper.path),
            record.pluginRef == ref, (setup.additionalConfigHomes ?? []).isEmpty,
            manifest.records.count(where: { $0.provider == .claudeCode }) == 1
        else { return .reviewedInstall }
        return .verified(destination)
    }

    private func hasOnlyManagedFiles(at root: URL, paths: [String]) -> Bool {
        let attributes = try? renderer.fileManager.attributesOfItem(atPath: root.path)
        guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return false }
        let marketplace = paths.contains(AgentPluginSourceFingerprint.claudeMarketplacePath)
        var expected = Set(paths)
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                expected.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        guard let entries = renderer.fileManager.enumerator(atPath: root.path) else { return false }
        for case let path as String in entries {
            guard let type = entries.fileAttributes?[.type] as? FileAttributeType else { return false }
            // Both are outside the replacement directory. An empty plugins
            // folder is harmless if a previous installation was interrupted.
            if marketplace, path == ".DS_Store", type == .typeRegular { continue }
            if marketplace, path == "plugins", type == .typeDirectory, !expected.contains(path) { continue }
            guard expected.remove(path) != nil, type == (paths.contains(path) ? .typeRegular : .typeDirectory) else { return false }
        }
        return expected.isEmpty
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
