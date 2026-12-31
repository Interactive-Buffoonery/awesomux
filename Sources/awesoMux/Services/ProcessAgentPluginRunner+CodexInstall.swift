import AwesoMuxConfig
import Foundation

extension ProcessAgentPluginRunner {
    // MARK: Enable / install

    func codexEnableOrInstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let executable = resolvedExecutable(provider: .codex, setup: setup)
        let home = codexHome(setup: setup)

        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !directoryExists(home)
        {
            return AgentPluginActionOutcome(status: .needsRepair(codexMissingHomeGuidance(home: home)))
        }

        if codexManagedHooksOnly(home: home) {
            return AgentPluginActionOutcome(
                status: .unsupported(
                    "Codex is set to allow_managed_hooks_only; user hooks like awesoMux's are ignored in this environment"
                ))
        }

        let tree: AgentPluginRenderedTree
        let ref: AgentPluginMarketplaceRef
        do {
            tree = try renderedTree(provider: .codex, setup: setup)
            ref = try AgentPluginMarketplaceRef.read(fromRenderedTreeAt: tree.marketplaceRootURL, fileManager: renderer.fileManager)
        } catch AgentPluginRunnerError.helperPathUnavailable {
            return AgentPluginActionOutcome(status: .unsupported("The bundled status helper could not be resolved"))
        } catch {
            return AgentPluginActionOutcome(status: .needsRepair("Rendering the plugin tree failed: \(error.localizedDescription)"))
        }

        return await installCodex(setup: setup, executable: executable, home: home, tree: tree, ref: ref)
    }

    private func installCodex(
        setup: AgentIntegrationSetup, executable: String, home: URL, tree: AgentPluginRenderedTree, ref: AgentPluginMarketplaceRef
    ) async -> AgentPluginActionOutcome {
        let env = codexEnvironment(home: home)
        let steps: [MutationStep]
        do {
            steps = try await codexInstallSteps(setup: setup, executable: executable, env: env, tree: tree, ref: ref)
        } catch {
            return AgentPluginActionOutcome(status: .unsupported(error.localizedDescription))
        }
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: "Install failed partway through; use Repair to reconcile",
            mapCommandError: { codexMutationFailure($0, executable: $1) }
        ) {
            return failure
        }

        let recordWarning = recordInstallWarning(provider: .codex, setup: setup, tree: tree, ref: ref)

        // After install, set the hook enabled-state via config/batchWrite, keyed
        // on the exact `hooks/list` key. Discover the key,
        // then upsert.
        switch await codexSetEnabled(true, executable: executable, home: home, ref: ref) {
        case .success:
            return AgentPluginActionOutcome(
                status: .needsReview("Approve the awesoMux hook in Codex, then start a new thread to pick it up"),
                guidance: [recordWarning, "Codex requires approving the hook and starting a fresh thread"]
                    .compactMap { $0 }
                    .joined(separator: "\n")
            )
        case .failure(let outcome):
            return AgentPluginActionOutcome(
                status: .needsRepair(outcome.status.detail),
                guidance: outcome.guidance,
                diagnostics: outcome.diagnostics
            )
        }
    }

    private func codexInstallSteps(
        setup: AgentIntegrationSetup, executable: String, env: [String: String], tree: AgentPluginRenderedTree,
        ref: AgentPluginMarketplaceRef
    ) async throws -> [MutationStep] {
        var steps: [MutationStep] = []
        // `codex plugin add` keeps a same-version cached plugin intact. When the
        // rendered helper path or bundled source has drifted, remove the recorded
        // plugin first so Repair actually picks up the freshly rendered hooks.
        // The record is this folder's, so only its binary can differ from the
        // current settings.
        let staleRecord = staleCachedInstallRecord(provider: .codex, setup: setup, tree: tree)
        if let staleRecord {
            if let removal = try await staleCodexRemoval(staleRecord, setup: setup, executable: executable) {
                steps.append(removal)
            }
        } else if try await codexRegisteredCopyNeedsReplacement(
            ref: ref, executable: executable, env: env, renderedHooksURL: tree.hookConfigURLs.first)
        {
            // Deployed drift with no install record (out-of-band or
            // lost-manifest install). Without a removal the version-keyed add
            // would keep the stale copy in place forever — Repair must never be
            // a dead button (INT-882), so remove by our ref against the live
            // settings, mirroring the Claude record-less uninstall.
            steps.append(MutationStep(["plugin", "remove", ref.pluginRef]))
        }
        steps.append(MutationStep(["plugin", "marketplace", "add", tree.marketplaceRootURL.path]))
        steps.append(MutationStep(["plugin", "add", ref.pluginRef]))
        return steps
    }

    private func staleCodexRemoval(_ staleRecord: AgentPluginInstallRecord, setup: AgentIntegrationSetup, executable: String) async throws
        -> MutationStep?
    {
        let recordedSetup = effectiveSetupForRecordedInstall(provider: .codex, current: setup)
        var recordedExecutable = resolvedExecutable(provider: .codex, setup: recordedSetup)
        let recordedHome = codexHome(setup: recordedSetup)
        let recordedEnv = codexEnvironment(home: recordedHome)
        var installed: Bool
        do {
            installed = try await codexPluginInstalled(
                ref: staleRecord.pluginRef,
                executable: recordedExecutable,
                env: recordedEnv
            )
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            throw CommandRunnerError.outputTruncated(path, limit)
        } catch {
            // The recorded binary can disappear after a user updates a
            // custom Codex path. Retry with the live executable, still
            // targeting the recorded home where the stale cache resides.
            recordedExecutable = executable
            do {
                installed = try await codexPluginInstalled(ref: staleRecord.pluginRef, executable: executable, env: recordedEnv)
            } catch CommandRunnerError.outputTruncated(let path, let limit) {
                throw CommandRunnerError.outputTruncated(path, limit)
            } catch {
                installed = true
            }
        }
        guard installed else { return nil }
        return MutationStep(["plugin", "remove", staleRecord.pluginRef.pluginRef], executable: recordedExecutable, env: recordedEnv)
    }
    // MARK: Disable

    func codexDisable(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .codex, current: setup)
        let executable = resolvedExecutable(provider: .codex, setup: setup)
        let home = codexHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .codex, setup: setup)
                ?? (try? marketplaceRef(provider: .codex))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        switch await codexSetEnabled(false, executable: executable, home: home, ref: ref) {
        case .success:
            return AgentPluginActionOutcome(status: .disabled)
        case .failure(let outcome):
            return outcome
        }
    }

    // MARK: Uninstall

    func codexUninstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .codex, current: setup)
        let executable = resolvedExecutable(provider: .codex, setup: setup)
        let home = codexHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .codex, setup: setup)
                ?? (try? marketplaceRef(provider: .codex))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled marketplace catalog is missing"))
        }
        let env = codexEnvironment(home: home)
        let steps: [MutationStep] = [
            MutationStep(["plugin", "remove", ref.pluginRef]),
            MutationStep(["plugin", "marketplace", "remove", ref.marketplaceName]),
        ]
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: "Uninstall failed partway through; use Repair to reconcile",
            mapCommandError: { codexMutationFailure($0, executable: $1) }
        ) {
            return failure
        }
        try? removeInstallRecord(provider: .codex, setup: setup)
        return AgentPluginActionOutcome(status: .notInstalled)
    }

    // MARK: Confirmation copy

    func codexConfirmationTitle(_ action: AgentPluginAction) -> String {
        switch action {
        case .enableOrInstall: "Install the Codex status plugin"
        case .update:
            String(localized: "Update the Codex status plugin", comment: "Confirm updating this status plugin")
        case .repair: "Repair the Codex status plugin"
        case .disable: "Disable the Codex status plugin"
        case .uninstall: "Remove the Codex status plugin"
        }
    }

    func codexCommandLines(
        _ action: AgentPluginAction,
        ref: AgentPluginMarketplaceRef,
        codexHome: String,
        staleRecord: AgentPluginInstallRecord? = nil,
        staleExecutable: String? = nil,
        fallbackExecutable: String? = nil
    ) -> [String] {
        switch action {
        case .enableOrInstall, .repair, .update:
            var commands = [
                "CODEX_HOME=\(codexHome) codex plugin marketplace add [generated awesoMux marketplace path]",
                "CODEX_HOME=\(codexHome) codex plugin add \(ref.pluginRef)",
                "config/batchWrite hooks.state[<hook keys>] = { enabled: true } (upsert, reload)",
            ]
            if let staleRecord {
                let recordedExecutable = staleExecutable ?? "codex"
                var removal =
                    "CODEX_HOME=\(staleRecord.configHome) \(recordedExecutable) plugin remove \(staleRecord.pluginRef.pluginRef)"
                if let fallbackExecutable, fallbackExecutable != recordedExecutable {
                    removal += " (falls back to \(fallbackExecutable) if the recorded executable is unavailable)"
                }
                removal += " (only when replacing a stale install)"
                commands.insert(
                    removal,
                    at: 0
                )
            }
            return commands
        case .disable:
            return ["config/batchWrite hooks.state[<hook keys>] = { enabled: false } (upsert, reload)"]
        case .uninstall:
            return [
                "CODEX_HOME=\(codexHome) codex plugin remove \(ref.pluginRef)",
                "CODEX_HOME=\(codexHome) codex plugin marketplace remove \(ref.marketplaceName)",
            ]
        }
    }

    // MARK: CODEX_HOME

    func codexHome(setup: AgentIntegrationSetup) -> URL {
        AgentConfigHome.url(
            setup: setup,
            defaultDirectoryName: ".codex",
            homeDirectoryURL: homeDirectoryURL
        )
    }

    // MARK: Internals

    /// Maps a Codex CLI error to a status. Codex treats a timeout as Unsupported
    /// (the app-server / CLI is effectively unavailable), unlike Claude, which
    /// routes timeout to needsRepair.
    private func codexMutationFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatus {
        switch error {
        case .executableNotFound:
            return .unsupported("The codex CLI was not found at \(executable)")
        case .spawnFailed(_, let reason):
            return .unsupported("codex could not be started at \(executable): \(reason)")
        case .outputTruncated:
            return .needsRepair(error.localizedDescription)
        case .timedOut:
            return .unsupported("codex timed out")
        }
    }

    /// Read-only presence probe for a stale-cache replacement. An unreadable or
    /// unparseable list counts as installed: skipping cleanup in that state could
    /// preserve the stale same-version cache. A definitive empty `installed`
    /// array means an out-of-band removal already cleaned it up.
    func codexPluginInstalled(
        ref: AgentPluginMarketplaceRef,
        executable: String,
        env: [String: String]
    ) async throws -> Bool {
        let result: CommandResult
        do {
            result = try await commandRunner.run(
                executable: executable,
                args: CodexPluginList.arguments(for: ref),
                env: env,
                cwd: nil
            )
        } catch CommandRunnerError.executableNotFound(let path) {
            throw CommandRunnerError.executableNotFound(path)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            throw CommandRunnerError.outputTruncated(path, limit)
        } catch {
            return true
        }
        guard result.isSuccess, let plugins = try? CodexPluginList.parse(result.stdout) else {
            return true
        }
        return plugins.contains { $0.matches(ref) }
    }

    /// Sets the awesoMux hook's enabled-state by discovering its exact
    /// `hooks/list` key, then upserting `hooks.state[<key>] = {enabled}` via
    /// `config/batchWrite` (key from the wire, never
    /// reconstructed). One app-server session for read + write, closed via defer.
    private func codexSetEnabled(
        _ enabled: Bool,
        executable: String,
        home: URL,
        ref: AgentPluginMarketplaceRef
    ) async -> MutationResult {
        do {
            let client = try codexClientFactory(executable, home.path)
            defer { client.close() }

            let hooks = try await client.hooksList()
            let matchingHooks = hooks.filter { codexHookMatches($0, ref: ref) }
            guard !matchingHooks.isEmpty else {
                return .failure(AgentPluginActionOutcome(status: .needsRepair("No matching awesoMux hooks were found to update")))
            }

            let hookState = matchingHooks.reduce(into: [String: JSONValue]()) { result, hook in
                result[hook.key] = .object(["enabled": .bool(enabled)])
            }
            let write = CodexConfigWrite(
                keyPath: "hooks.state",
                value: .object(hookState),
                mergeStrategy: .upsert
            )
            try await client.configBatchWrite([write], reloadUserConfig: true)
            return .success
        } catch let error as CodexAppServerError {
            return .failure(AgentPluginActionOutcome(status: codexProbeFailure(error).status))
        } catch {
            return .failure(AgentPluginActionOutcome(status: .unsupported(error.localizedDescription)))
        }
    }

    func codexEnvironment(home: URL) -> [String: String] {
        [
            "CODEX_HOME": home.path,
            "PATH": mergedToolPath(),
        ]
    }

    func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return renderer.fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
