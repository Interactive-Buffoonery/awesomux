import AwesoMuxConfig
import Foundation
import SecureFileIO

// MARK: - Claude Code path

extension ProcessAgentPluginRunner {
    // MARK: Status

    func claudeStatus(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        let setup = effectiveSetupForRecordedInstall(provider: .claudeCode, current: liveSetup)
        let executable = resolvedExecutable(provider: .claudeCode, setup: setup)
        let recordedRef = effectiveRefForRecordedInstall(provider: .claudeCode, setup: setup)
        guard let currentRef = (try? marketplaceRef(provider: .claudeCode)) ?? recordedRef else {
            return AgentPluginStatusReport(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        let refs = Self.uniqueRefs([recordedRef, currentRef, AgentPluginMarketplaceRef.legacyClaude].compactMap { $0 })

        let args = ["plugin", "list", "--json"]
        let result: CommandResult
        do {
            result = try await commandRunner.run(
                executable: executable,
                args: args,
                env: claudeEnvironment(setup: setup),
                cwd: nil
            )
        } catch let error as CommandRunnerError {
            return claudeProbeFailure(error, executable: executable, args: args)
        } catch {
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        }

        guard result.isSuccess else {
            // A present binary that exits non-zero is an op failure (surface
            // stderr), but for a status read we degrade to repair guidance with
            // the diagnostics attached rather than blocking.
            return AgentPluginStatusReport(
                status: .needsRepair("claude plugin list failed; re-install may be required"),
                diagnostics: diagnostics(
                    executable: executable, args: args, result: result,
                    summary: "claude plugin list --json exited \(result.exitCode)"
                )
            )
        }

        return await claudeMapList(
            result.stdout,
            setup: liveSetup,
            refs: refs,
            currentRef: currentRef,
            recordedRef: recordedRef
        )
    }

    private func claudeProbeFailure(
        _ error: CommandRunnerError,
        executable: String,
        args: [String]
    ) -> AgentPluginStatusReport {
        switch error {
        case .executableNotFound:
            return AgentPluginStatusReport(status: .unsupported("The claude CLI was not found at \(executable)"))
        case .spawnFailed(_, let reason):
            return AgentPluginStatusReport(status: .unsupported("claude could not be started at \(executable): \(reason)"))
        case .outputTruncated:
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        case .timedOut:
            return AgentPluginStatusReport(status: .unsupported("claude plugin list timed out"))
        }
    }

    func claudeMutationFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatus {
        switch error {
        case .executableNotFound:
            return .unsupported("The claude CLI was not found at \(executable)")
        case .spawnFailed(_, let reason):
            return .unsupported("claude could not be started at \(executable): \(reason)")
        case .outputTruncated:
            return .needsRepair(error.localizedDescription)
        case .timedOut:
            return .needsRepair("The claude command timed out; use Repair to retry")
        }
    }

    /// Check every matching entry, including disabled and broken copies.
    /// An error must never turn a different installation into a Repair target.
    func claudeFolderConflict(
        _ entries: [ClaudePluginListEntry], refs: [AgentPluginMarketplaceRef]
    ) -> AgentPluginStatus? {
        let root = renderer.renderedTreeURL(provider: .claudeCode)
        for entry in entries {
            guard let folder = entry.readFromFolder, let ref = refs.first(where: { entry.matches($0) }) else { continue }
            let expected = root.appending(path: "plugins/\(ref.pluginName)")
            if !AgentPluginInstallManifest.sameFolder(expected.path, folder) {
                return .needsReview(
                    String(
                        localized:
                            "Claude loads this plugin from another folder. Update it there or remove it in Claude before installing the awesoMux copy.",
                        comment: "Keep a third-party Claude plugin installation intact"
                    ))
            }
        }
        return nil
    }

    var unverifiedClaudeFiles: AgentPluginStatus {
        .needsReview(
            String(
                localized:
                    "awesoMux can’t verify the installed files. To keep local changes, move the Plugin source folder aside before reinstalling.",
                comment: "Keep a customized Claude status plugin intact"
            ))
    }

    private func claudeMapList(
        _ stdout: String,
        setup: AgentIntegrationSetup,
        refs: [AgentPluginMarketplaceRef],
        currentRef: AgentPluginMarketplaceRef,
        recordedRef: AgentPluginMarketplaceRef?
    ) async -> AgentPluginStatusReport {
        let entries: [ClaudePluginListEntry]
        do {
            entries = try ClaudePluginList.parse(stdout)
        } catch {
            // No parseable JSON on stdout → `--json` unsupported on this version.
            return AgentPluginStatusReport(status: .unsupported("This claude version does not support plugin list --json"))
        }

        let matches = refs.compactMap { ref in
            entries.first(where: { $0.matches(ref) }).map { (ref, $0) }
        }
        guard !matches.isEmpty else {
            if claudeSettingsEnablePlugin(refs: refs, setup: setup) {
                return AgentPluginStatusReport(
                    status: .needsRepair(
                        "Claude settings enable the awesoMux status plugin, but Claude does not list it; Repair to reinstall it"
                    ),
                    presence: .absent
                )
            }
            return AgentPluginStatusReport(status: .notInstalled)
        }

        if let conflict = claudeFolderConflict(entries, refs: refs) {
            return AgentPluginStatusReport(status: conflict, presence: .present)
        }
        let (installedRef, entry) =
            matches.first(where: { $0.0 == currentRef })
            ?? matches[0]
        if !entry.errors.isEmpty {
            return AgentPluginStatusReport(
                status: .needsRepair("The plugin reported errors: \(entry.errors.joined(separator: "; "))"),
                presence: .present
            )
        }

        if !matches.contains(where: { $0.1.enabled }) {
            return AgentPluginStatusReport(status: .disabled)
        }

        let legacy =
            installedRef != currentRef || recordedRef.map({ $0 != currentRef }) == true
            || entries.contains { $0.matches(.legacyClaude) }
        let status: AgentPluginStatus
        if legacy {
            status = .updateAvailable(
                String(
                    localized: "Update the status plugin to its current identity while keeping the existing marketplace",
                    comment: "Claude legacy plugin identity update guidance"
                ))
        } else {
            status = await claudeInstallStatus(entry: entry, setup: setup)
        }

        let listed = entries.filter { candidate in refs.contains { candidate.matches($0) } }
        return claudeUpdateReport(status: status, setup: setup, entry: entry, listed: listed, identity: (currentRef, legacy))
    }

    private func claudeUpdateReport(
        status: AgentPluginStatus, setup: AgentIntegrationSetup, entry: ClaudePluginListEntry, listed: [ClaudePluginListEntry],
        identity: (current: AgentPluginMarketplaceRef, legacy: Bool)
    ) -> AgentPluginStatusReport {
        let (currentRef, legacy) = identity
        var report = AgentPluginStatusReport(status: status, presence: .present)
        guard status.hasUpdate || status == .enabled else { return report }
        let root = renderer.renderedTreeURL(provider: .claudeCode)
        let expected = root.appending(path: "plugins/\(currentRef.pluginName)")
        let loadsInPlace = entry.readFromFolder.map { AgentPluginInstallManifest.sameFolder(expected.path, $0) } ?? false
        // A confirmed install also replaces our rendered tree, including when
        // an older CLI can only identify a cache or an earlier plugin name.
        let caches = listed.compactMap { $0.readFromFolder == nil ? $0.installPath : nil }
        switch claudeUpdate(setup: setup, cachedCopies: caches) {
        case .verified
        where !legacy && loadsInPlace && entry.enabled && !entry.projectEnabled && entry.scope == "user"
            && entry.marketplace == currentRef.marketplaceName && listed.count(where: { $0.matches(currentRef) }) == 1:
            report.status = .updateAvailable(AgentPluginSourceFingerprint.outdatedInstallGuidance)
            report.canUpdateDirectly = true
        case .reviewedInstall(missingFiles: true) where loadsInPlace && status == .enabled:
            report.status = .needsRepair(
                String(
                    localized: "Some status plugin files are missing. Choose Repair to restore them.",
                    comment: "An in-place Claude plugin is incomplete but its remaining files match the installed version"
                ))
        case .verified, .reviewedInstall:
            if loadsInPlace && !legacy {
                report.status = .updateAvailable(AgentPluginSourceFingerprint.outdatedInstallGuidance)
            }
        case .localChanges where status.hasUpdate:
            report.status = unverifiedClaudeFiles
        case .current, .localChanges: break
        }
        return report
    }

    private func claudeInstallStatus(entry: ClaudePluginListEntry, setup: AgentIntegrationSetup) async -> AgentPluginStatus {
        // Prefer what Claude executes. Only consult the receipt if the
        // installed copy is unavailable, as on older CLI versions.
        if case .concluded(let status) = await claudeDeployedFreshness(entry: entry) { return status }
        if let guidance = outdatedSourceContentGuidance(provider: .claudeCode, configHome: claudeConfigHome(setup: setup).path) {
            return .updateAvailable(guidance)
        }
        if entry.installPath == nil, shouldRefreshUnrecordedClaudeInstall(installRecord(provider: .claudeCode, setup: setup)) {
            return .updateAvailable(AgentPluginSourceFingerprint.outdatedInstallGuidance)
        }
        return .enabled
    }

    /// Claude's list is authoritative except for its known omission of an
    /// enabled plugin whose marketplace can no longer resolve. The settings
    /// check is bounded and fail-closed so arbitrary user config cannot block a
    /// routine status probe or turn unreadable state into a repair claim.
    private func claudeSettingsEnablePlugin(
        refs: [AgentPluginMarketplaceRef],
        setup: AgentIntegrationSetup
    ) -> Bool {
        let settingsURL = claudeConfigHome(setup: setup).appending(path: "settings.json")
        guard
            let contents = try? SecureFileReader.read(
                at: settingsURL,
                maximumBytes: 1_048_576,
                symlinkPolicy: .resolve
            ),
            let settings = try? JSONDecoder().decode(ClaudePluginSettings.self, from: contents.data)
        else {
            return false
        }
        return refs.contains { settings.enabledPlugins?[$0.pluginRef] == true }
    }

    /// Outcome of comparing the entry's deployed cache copy against a fresh
    /// render. `inconclusive` means the comparison could not be performed (no
    /// `installPath`, unreadable deployed file, render unavailable) and the
    /// caller must fall back to record-based signals; any other outcome is the
    /// final word — including "verified current", which outranks stale record
    /// bookkeeping so a lagging digest can never nag about a healthy deploy.
    private enum ClaudeDeployedCheck {
        case inconclusive
        case concluded(AgentPluginStatus)
    }

    private func claudeDeployedFreshness(
        entry: ClaudePluginListEntry
    ) async -> ClaudeDeployedCheck {
        // Recent Claude versions load a local marketplace in place. Rendering
        // into that folder during a probe would install the update on check.
        guard let installPath = entry.readFromFolder ?? entry.installPath,
            let helper = helperPathResolver(),
            let hook = AgentPluginProvider.claudeCode.helperPathFileRelativePaths.first,
            let renderedData = try? renderer.bakedHooks(
                at: renderer.bundledTreeURL(provider: .claudeCode).appending(path: hook),
                helperPath: helper.path
            )
        else {
            return .inconclusive
        }
        let skillIsOutdated = claudeDocumentSkillDiffers(at: installPath)
        let update = ClaudeDeployedCheck.concluded(.updateAvailable(AgentPluginSourceFingerprint.outdatedInstallGuidance))
        let deployedURL = URL(fileURLWithPath: installPath)
            .appending(path: "hooks", directoryHint: .isDirectory)
            .appending(path: "hooks.json")
        guard
            let hooks = try? SecureFileReader.read(at: deployedURL, maximumBytes: 1_048_576),
            let finding = await AgentPluginDeployedCopyInspector.assess(
                deployedHooksData: hooks.data,
                renderedHooksData: renderedData,
                fileManager: renderer.fileManager,
                ladderProbe: ladderProbe
            )
        else {
            return skillIsOutdated ? update : .inconclusive
        }
        // Reachability outranks freshness: a deployed copy that byte-matches
        // today's render but cannot resolve a helper (this build's own helper
        // missing, Spotlight dead) is still broken and must read Needs Repair,
        // never a green "enabled" hiding behind matching content.
        if !finding.helperReachable {
            let deadPath = finding.firstBakedHelperPath ?? "a missing helper"
            return .concluded(
                .needsRepair(
                    "The installed status plugin's hook points at \(deadPath), which no longer exists; Repair to reinstall it from this copy of awesoMux"
                ))
        }
        if finding.differsFromCurrentRender || skillIsOutdated {
            return update
        }
        return .concluded(.enabled)
    }

    private var bundledClaudeDocumentSkillURL: URL {
        renderer.resourcesDirectoryURL
            .appending(path: AgentPluginProvider.claudeCode.bundledTreeRelativePath, directoryHint: .isDirectory)
            .appending(path: "plugins/awesomux-runtime-status", directoryHint: .isDirectory)
            .appending(path: AgentPluginSourceFingerprint.claudeDocumentSkillPath)
    }

    func shouldRefreshUnrecordedClaudeInstall(_ record: AgentPluginInstallRecord?) -> Bool {
        record == nil && renderer.fileManager.isReadableFile(atPath: bundledClaudeDocumentSkillURL.path)
    }

    func claudeDocumentSkillDiffers(at installPath: String) -> Bool {
        guard let bundled = try? Data(contentsOf: bundledClaudeDocumentSkillURL) else { return false }
        let deployedURL = URL(fileURLWithPath: installPath).appending(path: AgentPluginSourceFingerprint.claudeDocumentSkillPath)
        return (try? SecureFileReader.read(at: deployedURL, maximumBytes: 1_048_576))?.data != bundled
    }

}
