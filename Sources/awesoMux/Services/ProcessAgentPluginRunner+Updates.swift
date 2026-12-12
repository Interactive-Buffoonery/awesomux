import AwesoMuxConfig
import Foundation
import SecureFileIO

extension ProcessAgentPluginRunner {
    enum ClaudeUpdate {
        case reviewedInstall
        case localChanges
        case verified(URL)
    }

    /// Only a plugin loaded in place can update without executing an install,
    /// changing provider settings, or making a trust decision. One rendered
    /// tree serves all config homes, so a shared install needs explicit review.
    func claudeUpdate(setup: AgentIntegrationSetup) -> ClaudeUpdate {
        let manifest = loadInstallManifestReadOnly()
        let home = pluginConfigHome(provider: .claudeCode, setup: setup)
        let root = renderer.renderedTreeURL(provider: .claudeCode)
        guard setup.enabled, manifest.version == AgentPluginInstallManifest.currentVersion,
            let record = manifest.record(for: .claudeCode, configHome: home),
            AgentPluginInstallManifest.sameFolder(record.marketplaceRoot, root.path),
            record.binaryPath == resolvedExecutable(provider: .claudeCode, setup: setup),
            let helper = helperPathResolver(), record.helperPath == helper.path,
            renderer.fileManager.isExecutableFile(atPath: helper.path),
            let ref = try? marketplaceRef(provider: .claudeCode), record.pluginRef == ref,
            let installedDigest = record.sourceContentDigest,
            let current = AgentPluginSourceFingerprint.digest(provider: .claudeCode, resourcesDirectoryURL: renderer.resourcesDirectoryURL)
        else { return .reviewedInstall }

        let destination = root.appending(path: "plugins/\(ref.pluginName)", directoryHint: .isDirectory)
        var paths = AgentPluginSourceFingerprint.contentRelativePaths(for: .claudeCode)
        // Through 0.28 the receipt covered just the manifest and hooks.
        // Accept that exact layout only if its original digest still matches.
        let skill = AgentPluginSourceFingerprint.claudeDocumentSkillPath
        if !renderer.fileManager.fileExists(atPath: destination.appending(path: skill).path) {
            paths.removeAll { $0 == "plugins/\(ref.pluginName)/\(skill)" }
        }
        guard hasOnlyManagedFiles(at: root, paths: paths + [".claude-plugin/marketplace.json"]),
            let catalog = try? SecureFileReader.read(at: root.appending(path: ".claude-plugin/marketplace.json"), maximumBytes: 1_048_576),
            catalog.data
                == (try? Data(contentsOf: renderer.bundledTreeURL(provider: .claudeCode).appending(path: ".claude-plugin/marketplace.json")))
        else { return .localChanges }

        let observed = AgentPluginSourceFingerprint.digest(paths: paths) { path in
            guard
                let file = try? SecureFileReader.read(
                    at: root.appending(path: path), maximumBytes: 1_048_576, symlinkPolicy: .rejectFinalComponent)
            else { return nil }
            if AgentPluginProvider.claudeCode.helperPathFileRelativePaths.contains(path) {
                return renderer.sourceHooks(from: file.data, helperPath: helper.path)
            }
            return file.data
        }
        guard observed == installedDigest else {
            // A status check in an earlier version may already have replaced
            // the loaded copy without updating the receipt.
            return observed == current ? .reviewedInstall : .localChanges
        }
        guard current != installedDigest, manifest.records.count(where: { $0.provider == .claudeCode }) == 1 else {
            return .reviewedInstall
        }
        return .verified(destination)
    }

    private func hasOnlyManagedFiles(at root: URL, paths: [String]) -> Bool {
        // macOS can spell the same home /var or /private/var. Check the
        // app-owned directories themselves before following any child paths.
        let folders = [renderer.supportDirectoryURL, renderer.rootDirectoryURL, root.deletingLastPathComponent(), root]
        for folder in folders {
            let attributes = try? renderer.fileManager.attributesOfItem(atPath: folder.path)
            guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return false }
        }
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
            guard expected.remove(path) != nil,
                let type = entries.fileAttributes?[.type] as? FileAttributeType,
                type == (paths.contains(path) ? .typeRegular : .typeDirectory)
            else { return false }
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
