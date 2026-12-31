import AwesoMuxConfig
import Foundation
import SecureFileIO

extension ProcessAgentPluginRunner {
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
        let probeRef = record?.pluginRef ?? ref
        let entries: [ClaudePluginListEntry]?
        do {
            entries = try await probeClaudeInstall(
                executable: executable, probeExecutable: &probeExecutable, probeEnv: probeEnv, hasRecord: record != nil)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            return AgentPluginActionOutcome(status: .unsupported(CommandRunnerError.outputTruncated(path, limit).localizedDescription))
        } catch let error as CommandRunnerError {
            return AgentPluginActionOutcome(status: claudeMutationFailure(error, executable: probeExecutable))
        } catch {
            entries = nil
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
        let probe = ClaudeInstallProbe(
            executable: probeExecutable, environment: probeEnv, ref: probeRef, record: record, firstRecord: firstRecord, entries: entries)
        return await installClaude(setup: setup, ref: ref, executable: executable, env: env, probe: probe)
    }

    private struct ClaudeInstallProbe {
        let executable: String
        let environment: [String: String]
        let ref: AgentPluginMarketplaceRef
        let record: AgentPluginInstallRecord?
        let firstRecord: Bool
        let entries: [ClaudePluginListEntry]
    }

    private func probeClaudeInstall(executable: String, probeExecutable: inout String, probeEnv: [String: String], hasRecord: Bool)
        async throws -> [ClaudePluginListEntry]?
    {
        do {
            return try await claudeInstalledEntries(executable: probeExecutable, env: probeEnv)
        } catch let error as CommandRunnerError {
            if case .outputTruncated = error { throw error }
            if !hasRecord { throw error }
        } catch {
            // An unreadable listing gets one retry with the active executable.
        }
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
            return try await claudeInstalledEntries(executable: executable, env: probeEnv)
        } catch let error as CommandRunnerError {
            if case .outputTruncated = error { throw error }
            return nil
        } catch {
            return nil
        }
    }

    private func installClaude(
        setup: AgentIntegrationSetup, ref: AgentPluginMarketplaceRef, executable: String, env: [String: String], probe: ClaudeInstallProbe
    ) async -> AgentPluginActionOutcome {
        let entries = probe.entries
        let probeRef = probe.ref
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
        let steps = await claudeInstallSteps(setup: setup, ref: ref, tree: tree, probe: probe)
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

    private func initialClaudeSteps(root: String, removeLegacy: Bool, probe: ClaudeInstallProbe) -> [MutationStep] {
        var steps: [MutationStep] = [
            MutationStep(["plugin", "validate", root], mutates: false)
        ]
        if removeLegacy {
            steps.append(
                MutationStep(
                    ["plugin", "uninstall", AgentPluginMarketplaceRef.legacyClaude.pluginRef, "--scope", "user"],
                    executable: probe.executable,
                    env: probe.environment
                )
            )
        }
        return steps
    }

    private func claudeInstallSteps(
        setup: AgentIntegrationSetup, ref: AgentPluginMarketplaceRef, tree: AgentPluginRenderedTree, probe: ClaudeInstallProbe
    ) async -> [MutationStep] {
        let entries = probe.entries
        var probeRef = probe.ref
        let probeExecutable = probe.executable
        let probeEnv = probe.environment
        let record = probe.record
        let firstRecord = probe.firstRecord
        let root = tree.marketplaceRootURL.path
        var installedEntry = entries.first(where: { $0.matches(probeRef) })
        let legacyEntry = entries.first(where: { $0.matches(.legacyClaude) })
        if installedEntry == nil, let legacyEntry {
            probeRef = .legacyClaude
            installedEntry = legacyEntry
        }

        var steps = initialClaudeSteps(root: root, removeLegacy: probeRef != .legacyClaude && legacyEntry != nil, probe: probe)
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
        let deployedDrift = await claudeDeploymentDrift(installedEntry, tree: tree)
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
        return steps
    }

    private func claudeDeploymentDrift(_ installedEntry: ClaudePluginListEntry?, tree: AgentPluginRenderedTree) async -> Bool {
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
        return deployedDrift
    }
}
