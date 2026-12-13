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
            recordedRef: recordedRef,
            executable: executable,
            args: args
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

    private func claudeMutationFailure(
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
    private func claudeFolderConflict(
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

    private var unverifiedClaudeFiles: AgentPluginStatus {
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
        recordedRef: AgentPluginMarketplaceRef?,
        executable: String,
        args: [String]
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

        var report = AgentPluginStatusReport(status: status, presence: .present)
        guard status.hasUpdate || status == .enabled else { return report }
        let root = renderer.renderedTreeURL(provider: .claudeCode)
        let expected = root.appending(path: "plugins/\(currentRef.pluginName)")
        let loadsInPlace = entry.readFromFolder.map { AgentPluginInstallManifest.sameFolder(expected.path, $0) } ?? false
        let listed = entries.filter { candidate in refs.contains { candidate.matches($0) } }
        // A confirmed install also replaces our rendered tree, including when
        // an older CLI can only identify a cache or an earlier plugin name.
        let caches = listed.compactMap { $0.readFromFolder == nil ? $0.installPath : nil }
        switch claudeUpdate(setup: setup, cachedCopies: caches) {
        case .verified
        where !legacy && loadsInPlace && entry.enabled && !entry.projectEnabled && entry.scope == "user"
            && entry.marketplace == currentRef.marketplaceName && entries.count(where: { $0.matches(currentRef) }) == 1:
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

    private func shouldRefreshUnrecordedClaudeInstall(_ record: AgentPluginInstallRecord?) -> Bool {
        record == nil && renderer.fileManager.isReadableFile(atPath: bundledClaudeDocumentSkillURL.path)
    }

    private func claudeDocumentSkillDiffers(at installPath: String) -> Bool {
        guard let bundled = try? Data(contentsOf: bundledClaudeDocumentSkillURL) else { return false }
        let deployedURL = URL(fileURLWithPath: installPath).appending(path: AgentPluginSourceFingerprint.claudeDocumentSkillPath)
        return (try? SecureFileReader.read(at: deployedURL, maximumBytes: 1_048_576))?.data != bundled
    }

    // MARK: Enable / install

    func claudeEnableOrInstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let executable = resolvedExecutable(provider: .claudeCode, setup: setup)

        guard let ref = try? marketplaceRef(provider: .claudeCode) else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        let env = claudeEnvironment(setup: setup)

        // validate → [uninstall stale install] → marketplace add → install. Each
        // is a distinct argv (the confirmation sheet pre-named them); a failure
        // at any step surfaces that step's diagnostics verbatim. `validate` is
        // read-only; the uninstall, marketplace-add, and install steps mutate,
        // so only they arm the repairable-failure path.
        //
        // The presence/deployed-copy probe always runs ahead of the mutations:
        // besides feeding the INT-651 clean-reinstall decision it carries the
        // deployed copy's `installPath`, whose content is compared against the
        // fresh render below. The version-keyed cache can serve months-old
        // content while every awesoMux-side record looks current (INT-882), so
        // record freshness alone cannot be trusted to skip the uninstall.
        let recordedSetupProbe = effectiveSetupForRecordedInstall(provider: .claudeCode, current: setup)
        var probeExecutable = resolvedExecutable(provider: .claudeCode, setup: recordedSetupProbe)
        let probeEnv = claudeEnvironment(setup: recordedSetupProbe)
        // The probe must look for the *recorded* install: the uninstall below
        // targets the recorded ref, so if a build ever renames the plugin or
        // marketplace id, probing the fresh ref would read the recorded install
        // as absent, skip its cleanup, and let the stale old-id cache survive a
        // "successful" reinstall with the record rewritten — exactly the silent
        // failure the clean-reinstall gate exists to prevent. Without a record
        // there is nothing recorded to target, so the fresh ref stands in.
        let record = installRecord(provider: .claudeCode, setup: setup)
        var probeRef = record?.pluginRef ?? ref
        let entries: [ClaudePluginListEntry]?
        do {
            entries = try await claudeInstalledEntries(executable: probeExecutable, env: probeEnv)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            return AgentPluginActionOutcome(status: .unsupported(CommandRunnerError.outputTruncated(path, limit).localizedDescription))
        } catch let error as CommandRunnerError where record == nil {
            return AgentPluginActionOutcome(status: claudeMutationFailure(error, executable: probeExecutable))
        } catch {
            // A recorded binary that cannot answer — gone entirely
            // (`executableNotFound`) or unspawnable (`spawnFailed`, e.g. an
            // arch mismatch after a machine migration) would gate off the one
            // operation that rewrites the record and heals the card, so fall
            // back to the live binary — still against the recorded config
            // home, where the stale copy actually lives. The probeExecutable
            // swap matters beyond the retry: the uninstall step below runs
            // through it, so pinning it to the recorded binary here would
            // abort every repair before install.
            probeExecutable = executable
            do {
                entries = try await claudeInstalledEntries(executable: executable, env: probeEnv)
            } catch CommandRunnerError.outputTruncated(let path, let limit) {
                return AgentPluginActionOutcome(status: .unsupported(CommandRunnerError.outputTruncated(path, limit).localizedDescription))
            } catch {
                entries = nil
            }
        }

        let firstRecord = shouldRefreshUnrecordedClaudeInstall(record)
        guard let entries else {
            return AgentPluginActionOutcome(
                status: .needsRepair(
                    String(
                        localized: "Could not verify the installed Claude plugin. Try Repair again.",
                        comment: "Plugin repair error when the Claude CLI could not report what is already installed."
                    )
                )
            )
        }
        // A confirmation can outlive the status report. Probe again before
        // rendering, since rendering itself replaces the shared marketplace.
        let refs = [ref, probeRef, .legacyClaude]
        if let conflict = claudeFolderConflict(entries, refs: refs) {
            return AgentPluginActionOutcome(status: conflict)
        }
        let listed = entries.filter { entry in refs.contains { entry.matches($0) } }
        // Claude may omit a broken plugin. A different config home can also
        // use this same marketplace even when this home has no installation.
        let caches = listed.compactMap { $0.readFromFolder == nil ? $0.installPath : nil }
        if case .localChanges = claudeUpdate(setup: setup, cachedCopies: caches) {
            return AgentPluginActionOutcome(status: unverifiedClaudeFiles)
        }

        let tree: AgentPluginRenderedTree
        do {
            tree = try renderedTree(provider: .claudeCode, setup: setup)
        } catch AgentPluginRunnerError.helperPathUnavailable {
            return AgentPluginActionOutcome(status: .unsupported("The bundled status helper could not be resolved"))
        } catch {
            return AgentPluginActionOutcome(status: .needsRepair("Rendering the plugin tree failed: \(error.localizedDescription)"))
        }
        let root = tree.marketplaceRootURL.path
        var installedEntry = entries.first(where: { $0.matches(probeRef) })
        let legacyEntry = entries.first(where: { $0.matches(.legacyClaude) })
        if installedEntry == nil, let legacyEntry {
            probeRef = .legacyClaude
            installedEntry = legacyEntry
        }

        var steps: [MutationStep] = [
            MutationStep(["plugin", "validate", root], mutates: false)
        ]
        if probeRef != .legacyClaude, legacyEntry != nil {
            steps.append(
                MutationStep(
                    ["plugin", "uninstall", AgentPluginMarketplaceRef.legacyClaude.pluginRef, "--scope", "user"],
                    executable: probeExecutable,
                    env: probeEnv
                )
            )
        }
        // `claude plugin install` keys its cache on the plugin manifest version,
        // which awesoMux never changes — reinstalling over an existing install
        // no-ops and keeps the previously baked hook config, including a dead
        // dev dist/ helper path (INT-651). A recorded install whose baked
        // content drifted must be uninstalled first so the install re-pulls the
        // fresh render. The uninstall targets the *recorded* install (its
        // executable, config home, and ref), and sits after the read-only
        // validate so a malformed render can never remove a working install.
        // Its failure aborts before install — recordInstall then never rewrites
        // the record, so the staleness gate re-fires on the next attempt
        // instead of being silenced by a "successful" no-op install.
        //
        // Record drift or deployed-copy drift can require a fresh install.
        // A definitively absent plugin skips the uninstall.
        let recordStale = staleCachedInstallRecord(provider: .claudeCode, record: record, helperPath: tree.helperPath)
        var deployedDrift = false
        if let installPath = installedEntry?.installPath {
            let hooksDiffer = await Self.deployedCopyDiffersFromRender(
                installPath: installPath,
                renderedHooksURL: tree.hookConfigURLs.first,
                fileManager: renderer.fileManager,
                ladderProbe: ladderProbe
            )
            deployedDrift = hooksDiffer || claudeDocumentSkillDiffers(at: installPath)
        }
        // A listed install without a path or record needs one refresh before
        // later status reads can use the newly written record.
        let needsFirstRecord = firstRecord && installedEntry != nil && installedEntry?.installPath == nil
        let identityDrift = probeRef != ref
        if recordStale != nil || deployedDrift || needsFirstRecord || identityDrift, installedEntry != nil {
            if identityDrift {
                steps.append(
                    MutationStep(
                        ["plugin", "uninstall", probeRef.pluginRef, "--scope", "user"],
                        executable: probeExecutable,
                        env: probeEnv
                    )
                )
            } else if let record {
                let recordedSetup = effectiveSetupForRecordedInstall(provider: .claudeCode, current: setup)
                let recordedEnv = claudeEnvironment(setup: recordedSetup)
                steps.append(
                    MutationStep(
                        ["plugin", "uninstall", record.pluginRef.pluginRef, "--scope", "user"],
                        executable: probeExecutable,
                        env: recordedEnv
                    )
                )
            } else {
                // An out-of-band install or lost manifest uses the live settings.
                steps.append(MutationStep(["plugin", "uninstall", probeRef.pluginRef, "--scope", "user"]))
            }
        }
        steps.append(MutationStep(["plugin", "marketplace", "add", root]))
        steps.append(MutationStep(["plugin", "install", ref.pluginRef, "--scope", "user"]))
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: "Install failed partway through; use Repair to reconcile",
            mapCommandError: { claudeMutationFailure($0, executable: $1) }
        ) {
            return failure
        }

        let recordWarning = recordInstallWarning(provider: .claudeCode, setup: setup, tree: tree, ref: ref)
        return AgentPluginActionOutcome(
            status: .enabled,
            guidance: [recordWarning, "Run /reload-plugins in an open Claude session, or restart it, to pick this up"]
                .compactMap { $0 }
                .joined(separator: "\n")
        )
    }

    // MARK: Disable

    func claudeDisable(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .claudeCode, current: setup)
        let executable = resolvedExecutable(provider: .claudeCode, setup: setup)
        guard
            let preferredRef = effectiveRefForRecordedInstall(provider: .claudeCode, setup: setup)
                ?? (try? marketplaceRef(provider: .claudeCode))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        let env = claudeEnvironment(setup: setup)
        let matches = await claudeExistingRefs(
            preferred: preferredRef,
            executable: executable,
            env: env
        )
        let refs =
            matches.isEmpty
            ? [preferredRef]
            : matches.filter { $0.entry.enabled }.map { $0.ref }
        // `disable` takes no scope.
        for ref in refs {
            switch await runMutation(
                executable: executable,
                args: ["plugin", "disable", ref.pluginRef],
                env: env,
                mapCommandError: { claudeMutationFailure($0, executable: $1) }
            ) {
            case .success:
                continue
            case .failure(let outcome):
                return outcome
            }
        }
        return AgentPluginActionOutcome(status: .disabled)
    }

    // MARK: Uninstall

    func claudeUninstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .claudeCode, current: setup)
        let executable = resolvedExecutable(provider: .claudeCode, setup: setup)
        guard
            let preferredRef = effectiveRefForRecordedInstall(provider: .claudeCode, setup: setup)
                ?? (try? marketplaceRef(provider: .claudeCode))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        let env = claudeEnvironment(setup: setup)
        let matches = await claudeExistingRefs(
            preferred: preferredRef,
            executable: executable,
            env: env
        )
        let refs = matches.isEmpty ? [preferredRef] : matches.map { $0.ref }

        // Full uninstall = uninstall plugin, then de-register marketplace.
        // `marketplace remove` takes `--scope user`; `uninstall`
        // takes `--scope user`.
        let steps =
            refs.map { ref in
                MutationStep(["plugin", "uninstall", ref.pluginRef, "--scope", "user"])
            } + [
                MutationStep(["plugin", "marketplace", "remove", preferredRef.marketplaceName, "--scope", "user"])
        ]
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: "Uninstall failed partway through; use Repair to reconcile",
            mapCommandError: { claudeMutationFailure($0, executable: $1) }
        ) {
            return failure
        }

        try? removeInstallRecord(provider: .claudeCode, setup: setup)
        return AgentPluginActionOutcome(status: .notInstalled)
    }

    // MARK: Confirmation copy

    func claudeConfirmationTitle(_ action: AgentPluginAction) -> String {
        switch action {
        case .enableOrInstall: "Install the Claude Code status plugin"
        case .update:
            String(localized: "Update the Claude Code status plugin", comment: "Confirm updating this status plugin")
        case .repair: "Repair the Claude Code status plugin"
        case .disable: "Disable the Claude Code status plugin"
        case .uninstall: "Remove the Claude Code status plugin"
        }
    }

    func claudeCommandLines(_ action: AgentPluginAction, ref: AgentPluginMarketplaceRef) -> [String] {
        let targetRefs = Self.uniqueRefs([ref, .legacyClaude])
        switch action {
        case .enableOrInstall, .repair, .update:
            return [
                "claude plugin validate [generated awesoMux marketplace path]",
                "claude plugin uninstall \(ref.pluginRef) --scope user (only when replacing a stale install)",
            ]
                + targetRefs.filter { $0 != ref }.map {
                    "claude plugin uninstall \($0.pluginRef) --scope user (only when the legacy install is present)"
                } + [
                "claude plugin marketplace add [generated awesoMux marketplace path]",
                "claude plugin install \(ref.pluginRef) --scope user",
            ]
        case .disable:
            return targetRefs.map {
                "claude plugin disable \($0.pluginRef) (only when installed and enabled)"
            }
        case .uninstall:
            return targetRefs.map {
                "claude plugin uninstall \($0.pluginRef) --scope user (only when installed)"
            } + [
                "claude plugin marketplace remove \(ref.marketplaceName) --scope user",
            ]
        }
    }

    // MARK: Internals

    /// Read-only presence + deployed-copy probe for the clean-reinstall path.
    /// Use one list snapshot for both plugin identities. A nil result leaves
    /// their presence unknown. Throw spawn errors so Repair can retry with the
    /// live binary when the recorded executable no longer works.
    private func claudeInstalledEntries(
        executable: String,
        env: [String: String]
    ) async throws -> [ClaudePluginListEntry]? {
        let result: CommandResult
        do {
            result = try await commandRunner.run(
                executable: executable,
                args: ["plugin", "list", "--json"],
                env: env,
                cwd: nil
            )
        } catch CommandRunnerError.executableNotFound(let path) {
            // Probe failures the caller can meaningfully react to: a recorded
            // binary that is gone — or present but cannot start (arch mismatch,
            // broken quarantine) — warrants a live-binary retry rather than
            // "installed".
            throw CommandRunnerError.executableNotFound(path)
        } catch CommandRunnerError.spawnFailed(let path, let reason) {
            throw CommandRunnerError.spawnFailed(path, reason: reason)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            throw CommandRunnerError.outputTruncated(path, limit)
        } catch {
            return nil
        }
        guard result.isSuccess else { return nil }
        return try? ClaudePluginList.parse(result.stdout)
    }

    private func claudeExistingRefs(
        preferred: AgentPluginMarketplaceRef,
        executable: String,
        env: [String: String]
    ) async -> [(ref: AgentPluginMarketplaceRef, entry: ClaudePluginListEntry)] {
        guard
            let result = try? await commandRunner.run(
                executable: executable,
                args: ["plugin", "list", "--json"],
                env: env,
                cwd: nil
            ),
            result.isSuccess,
            let entries = try? ClaudePluginList.parse(result.stdout)
        else {
            return []
        }
        let currentRef = try? marketplaceRef(provider: .claudeCode)
        return Self.uniqueRefs([preferred, currentRef, AgentPluginMarketplaceRef.legacyClaude].compactMap { $0 }).compactMap { ref in
            entries.first(where: { $0.matches(ref) }).map { entry in
                (ref: ref, entry: entry)
            }
        }
    }

    private static func uniqueRefs(_ refs: [AgentPluginMarketplaceRef]) -> [AgentPluginMarketplaceRef] {
        refs.reduce(into: []) { result, ref in
            if !result.contains(ref) {
                result.append(ref)
            }
        }
    }

    /// Whether the cache copy Claude actually executes differs from what this
    /// app would render today (INT-882). Environment-specific baked values are
    /// masked before comparing — bundle ids only when the copy's own ladder can
    /// still resolve a helper — so a dev↔release switch, which re-bakes the
    /// helper path and bundle id without changing hook behavior, does not read
    /// as permanent content drift. An unreadable deployed file returns
    /// `false` — without readable bytes there is no drift to prove, and the
    /// record-based gates still stand.
    static func deployedCopyDiffersFromRender(
        installPath: String,
        renderedHooksURL: URL?,
        fileManager: FileManager,
        ladderProbe: AgentPluginDeployedCopyInspector.LadderProbe?
    ) async -> Bool {
        await AgentPluginDeployedCopyInspector.deployedCopyFinding(
            installPath: installPath,
            renderedHooksURL: renderedHooksURL,
            fileManager: fileManager,
            ladderProbe: ladderProbe
        )?.differsFromCurrentRender ?? false
    }

    func claudeConfigHome(setup: AgentIntegrationSetup) -> URL {
        AgentConfigHome.url(
            setup: setup,
            defaultDirectoryName: ".claude",
            homeDirectoryURL: homeDirectoryURL
        )
    }

    /// Claude needs `claude` resolvable on `PATH`, and honors
    /// `CLAUDE_CONFIG_DIR` for the user settings directory. Forward only those
    /// keys so a custom config home affects every CLI op without inheriting the
    /// rest of the process environment.
    private func claudeEnvironment(setup: AgentIntegrationSetup) -> [String: String] {
        var env: [String: String] = ["PATH": mergedToolPath()]
        env["CLAUDE_CONFIG_DIR"] = claudeConfigHome(setup: setup).path
        return env
    }
}

// MARK: - Claude plugin list parsing

private struct ClaudePluginSettings: Decodable {
    let enabledPlugins: [String: Bool]?
}

/// One entry from `claude plugin list --json`. The shape carries at least a
/// name/ref, an enabled flag, and an `errors` array. We tolerate
/// either a flat `name@marketplace` field or split name/marketplace fields.
struct ClaudePluginListEntry: Decodable, Equatable, Sendable {
    var name: String?
    var marketplace: String?
    var enabled: Bool
    var errors: [String]
    /// Where the CLI deployed the plugin copy this entry executes (Claude
    /// snapshots the marketplace content into its own version-keyed cache).
    /// Optional: older CLI versions omit it, and absence simply disables
    /// deployed-copy verification rather than inventing a failure.
    var installPath: String?
    var readFromFolder: String?
    var scope: String?
    var projectEnabled = false

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case marketplace
        case enabled
        case errors
        case installPath
        case readFromFolder
        case projectEnabled
        case scope
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Claude Code 2.1.217+ emits a flat `id: "name@marketplace"` field
        // instead of separate name/marketplace keys (verified live against
        // `claude plugin list --json`); split it so `matches(_:)` keeps
        // working unmodified. Older CLI versions may still emit the split
        // fields, so prefer them when present and fall back to splitting id.
        if let rawName = try container.decodeIfPresent(String.self, forKey: .name) {
            name = rawName
            marketplace = try container.decodeIfPresent(String.self, forKey: .marketplace)
        } else if let id = try container.decodeIfPresent(String.self, forKey: .id) {
            // Require exactly two non-empty parts — omittingEmptySubsequences:
            // false so a boundary "@" (leading/trailing/doubled) produces an
            // empty part that fails the count/isEmpty checks instead of
            // silently misassigning name/marketplace (cross-model review
            // finding: the default split() drops empty parts, so "@market"
            // was silently parsed as name="market", marketplace=nil).
            let parts = id.split(separator: "@", omittingEmptySubsequences: false)
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                name = String(parts[0])
                marketplace = String(parts[1])
            } else {
                name = nil
                marketplace = nil
            }
        } else {
            name = nil
            marketplace = nil
        }
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        errors = try container.decodeIfPresent([String].self, forKey: .errors) ?? []
        installPath = try container.decodeIfPresent(String.self, forKey: .installPath)
        readFromFolder = try container.decodeIfPresent(String.self, forKey: .readFromFolder)
        scope = try container.decodeIfPresent(String.self, forKey: .scope)
        projectEnabled = try container.decodeIfPresent(Bool.self, forKey: .projectEnabled) ?? false
    }

    init(
        name: String?,
        marketplace: String?,
        enabled: Bool,
        errors: [String],
        installPath: String? = nil
    ) {
        self.name = name
        self.marketplace = marketplace
        self.enabled = enabled
        self.errors = errors
        self.installPath = installPath
    }

    /// Matches our plugin either by the `name@marketplace` ref or by the bare
    /// plugin name when the CLI reports name and marketplace separately.
    func matches(_ ref: AgentPluginMarketplaceRef) -> Bool {
        if let name {
            if name == ref.pluginRef { return true }
            if name == ref.pluginName {
                return marketplace == nil || marketplace == ref.marketplaceName
            }
        }
        return false
    }
}

enum ClaudePluginList {
    /// `claude plugin list --json` may emit either a top-level array of entries or
    /// an object whose `plugins` key holds them. Parse both; anything else throws.
    static func parse(_ stdout: String) throws -> [ClaudePluginListEntry] {
        let data = Data(stdout.utf8)
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([ClaudePluginListEntry].self, from: data) {
            return array
        }
        let wrapped = try decoder.decode(Wrapper.self, from: data)
        return wrapped.plugins
    }

    private struct Wrapper: Decodable {
        let plugins: [ClaudePluginListEntry]
    }
}
