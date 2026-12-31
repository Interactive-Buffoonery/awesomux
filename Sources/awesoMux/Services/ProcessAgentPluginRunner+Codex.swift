import AwesoMuxConfig
import Foundation

// MARK: - Codex path

extension ProcessAgentPluginRunner {
    // MARK: Status

    func codexStatus(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        await codexStatusReport(setup: liveSetup)
    }

    private func codexStatusReport(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        let setup = effectiveSetupForRecordedInstall(provider: .codex, current: liveSetup)
        let executable = resolvedExecutable(provider: .codex, setup: setup)
        let home = codexHome(setup: setup)

        // A configured-but-missing home means nothing is installed there:
        // map to repair, not an error. An unset home resolves to
        // ~/.codex, which we do not require to pre-exist. The guidance points at
        // the CODEX_HOME field, not Repair: Repair re-reads the same configured
        // home and re-hits this guard, so the escape is to fix the path, not retry.
        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !directoryExists(home)
        {
            return AgentPluginStatusReport(status: .needsRepair(codexMissingHomeGuidance(home: home)), presence: .absent)
        }

        // `allow_managed_hooks_only` makes Codex ignore every user/project/session
        // hook — ours included — so the environment cannot host our hook at all
        // (→ Unsupported). Check before probing: it short-circuits a pointless
        // app-server spawn, and a healthy-looking hook would still never run
        // under the policy.
        if codexManagedHooksOnly(home: home) {
            return AgentPluginStatusReport(
                status: .unsupported(
                    "Codex is set to allow_managed_hooks_only; user hooks like awesoMux's are ignored in this environment"
                ))
        }

        guard
            let ref = effectiveRefForRecordedInstall(provider: .codex, setup: setup)
                ?? (try? marketplaceRef(provider: .codex))
        else {
            return AgentPluginStatusReport(status: .unsupported("Bundled marketplace catalog is missing"))
        }

        let hooks: [HookEntry]
        do {
            let client = try codexClientFactory(executable, home.path)
            defer { client.close() }
            hooks = try await client.hooksList()
        } catch let error as CodexAppServerError {
            return codexProbeFailure(error)
        } catch {
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        }

        return await codexMapHooks(
            hooks,
            ref: ref,
            hasInstallRecord: installRecord(provider: .codex, setup: setup) != nil,
            executable: executable,
            home: home
        )
    }

    /// Guidance for a configured-but-missing CODEX_HOME. It names the field, not
    /// Repair: Repair re-reads the same live home and re-hits the missing-home
    /// guard, so it no-ops and traps the user in a loop. Editing the CODEX_HOME
    /// field to an existing directory (or clearing it to fall back to ~/.codex) is
    /// the actual escape — Repair only works once the field points somewhere real.
    func codexMissingHomeGuidance(home: URL) -> String {
        "CODEX_HOME does not exist: \(home.path). Point the CODEX_HOME field at an existing directory (or clear it for ~/.codex), then Repair"
    }

    /// Best-effort read of the documented `allow_managed_hooks_only` flag in the
    /// user-scope `requirements.toml` under CODEX_HOME. A missing
    /// file means the policy is off; project/session-scoped requirements are out
    /// of reach here. A naive line scan, not a TOML parse — one boolean flag does
    /// not justify a parser dependency.
    func codexManagedHooksOnly(home: URL) -> Bool {
        let url = home.appending(path: "requirements.toml")
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: false) {
            let withoutComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let trimmed = withoutComment.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("allow_managed_hooks_only") else { continue }
            let value = trimmed.drop(while: { $0 != "=" }).dropFirst().trimmingCharacters(in: .whitespaces)
            if value == "true" {
                return true
            }
        }
        return false
    }

    func codexProbeFailure(_ error: CodexAppServerError) -> AgentPluginStatusReport {
        switch error {
        case .appServerUnavailable(let reason):
            return AgentPluginStatusReport(status: .unsupported("The codex app-server is unavailable: \(reason)"))
        case .methodNotFound(let method):
            return AgentPluginStatusReport(status: .unsupported("This codex version does not support \(method)"))
        case .rpcError(_, let message):
            return AgentPluginStatusReport(status: .needsRepair("codex hooks/list errored: \(message)"))
        case .connectionClosed, .requestTimedOut, .malformedResponse:
            return AgentPluginStatusReport(status: .unsupported("The codex app-server did not respond"))
        }
    }

    private func codexMapHooks(
        _ hooks: [HookEntry],
        ref: AgentPluginMarketplaceRef,
        hasInstallRecord: Bool,
        executable: String,
        home: URL
    ) async -> AgentPluginStatusReport {
        let matchingHooks = hooks.filter { codexHookMatches($0, ref: ref) }
        guard !matchingHooks.isEmpty else {
            // With a recorded install but no matching hook, the install drifted or
            // was removed out-of-band: repair (or remove) it rather than report
            // not-installed, which hides Remove and traps the user on Install-only
            // (pluginId configured but no matching hook → Needs repair).
            // Without a record, nothing was ever installed here.
            return AgentPluginStatusReport(
                status: hasInstallRecord
                    ? .needsRepair("awesoMux's Codex hook was installed but Codex reports no matching hook; repair or remove it")
                    : .notInstalled,
                presence: .absent
            )
        }

        if matchingHooks.allSatisfy({ !$0.enabled }) {
            // User disabled it; respect that. Offer enable, never auto-flip.
            return AgentPluginStatusReport(status: .disabled)
        }

        // Deliberate priority: a partially-disabled install outranks an untrusted
        // one. A disabled hook cannot run at all regardless of trust, so the
        // fundamental fix is Repair (re-enable), which must precede the Approve
        // that an untrusted-but-enabled hook would ask for. Order matters: this
        // disabled check sits before the trust checks below so a hook set that is
        // both partially disabled *and* untrusted reports needsRepair, not
        // needsReview.
        if matchingHooks.contains(where: { !$0.enabled }) {
            return AgentPluginStatusReport(
                status: .needsRepair("Some awesoMux Codex hooks are disabled or missing"),
                presence: .present
            )
        }

        if matchingHooks.contains(where: { $0.trustStatus == .untrusted }) {
            return AgentPluginStatusReport(status: .needsReview("Approve the awesoMux hook in Codex to let it run"))
        }

        if matchingHooks.contains(where: { $0.trustStatus == .modified }) {
            // Treat `modified` as needs-review; hash-comparison
            // repair (user edit vs. our render drift) is a follow-up.
            return AgentPluginStatusReport(status: .needsReview("The hook changed since it was approved; re-approve it in Codex"))
        }

        if let unknown = matchingHooks.compactMap({ hook -> String? in
            guard case .unknown(let value) = hook.trustStatus else { return nil }
            return value
        }).first {
            return AgentPluginStatusReport(
                status: .needsReview(
                    "Codex reported an unfamiliar hook trust state (\(unknown)); review the hook in Codex"
                ))
        }

        // Bundled source moved under the user (app update) outranks "enabled":
        // Updating installs the new hooks. Codex will then re-ask for trust.
        // Before offering that update, check the registered plugin directory's
        // deployed hooks: trust hashes are content-keyed, so Codex reports a
        // hook fully healthy even when its baked helper path points at a build
        // folder that no longer exists (INT-882). That dead-helper state is a
        // repair, not an update.
        do {
            if let deadHelperGuidance = try await codexRegisteredDeadHelperGuidance(
                executable: executable,
                home: home,
                ref: ref
            ) {
                return AgentPluginStatusReport(status: .needsRepair(deadHelperGuidance), presence: .present)
            }
        } catch {
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription), presence: .present)
        }

        if let guidance = outdatedSourceContentGuidance(provider: .codex, configHome: home.path) {
            return AgentPluginStatusReport(status: .updateAvailable(guidance))
        }

        return AgentPluginStatusReport(status: .enabled)
    }

    /// Reads the plugin directory Codex registered for our ref via
    /// a marketplace-scoped plugin list and checks whether its deployed hook config
    /// can still reach the awesoMuxAgentHook helper. Returns repair guidance
    /// when the helper is determinably unreachable, and `nil` whenever the
    /// check cannot be performed (no entry, unreadable list, unreadable file) —
    /// an unverifiable deploy must never flip a healthy install to repair.
    private func codexRegisteredDeadHelperGuidance(
        executable: String,
        home: URL,
        ref: AgentPluginMarketplaceRef
    ) async throws -> String? {
        let args = CodexPluginList.arguments(for: ref)
        let result: CommandResult
        do {
            result = try await commandRunner.run(executable: executable, args: args, env: codexEnvironment(home: home), cwd: nil)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            throw CommandRunnerError.outputTruncated(path, limit)
        } catch {
            return nil
        }
        guard
            result.isSuccess,
            let plugins = try? CodexPluginList.parse(result.stdout),
            let entry = plugins.first(where: { $0.matches(ref) }),
            let sourcePath = entry.sourcePath,
            !sourcePath.isEmpty
        else {
            return nil
        }
        let deployedHooksURL = URL(fileURLWithPath: sourcePath)
            .appending(path: "hooks", directoryHint: .isDirectory)
            .appending(path: "hooks.json")
        // A ladder-baked command self-heals through Spotlight, so only a copy
        // whose ladder provably cannot resolve (or whose baked path is gone
        // with no resolvable fallback) can strand on a dead helper.
        guard
            let finding = await AgentPluginDeployedCopyInspector.helperReachability(
                deployedHooksURL: deployedHooksURL,
                fileManager: renderer.fileManager,
                ladderProbe: ladderProbe
            ),
            !finding.helperReachable
        else {
            return nil
        }
        let deadPath = finding.firstBakedHelperPath ?? "a missing helper"
        return
            "The registered status hook's command points at \(deadPath), which no longer exists; Repair to reinstall it from this copy of awesoMux"
    }

    /// Record-less replacement gate for the clean-reinstall flow (INT-882):
    /// with no install record there is no staleness bookkeeping, so inspect the
    /// plugin directory Codex registers for our fresh ref. A copy whose
    /// deployed hooks drifted from this render — or whose helper can no longer
    /// be resolved — would survive a version-keyed re-add unchanged, so Repair
    /// must remove it first. Unprovable states (unreadable list, unreadable or
    /// missing deployed hooks) leave the copy alone, matching the fail-open
    /// direction of every other deployed-copy check.
    func codexRegisteredCopyNeedsReplacement(
        ref: AgentPluginMarketplaceRef,
        executable: String,
        env: [String: String],
        renderedHooksURL: URL?
    ) async throws -> Bool {
        guard let renderedHooksURL else {
            return false
        }
        let args = CodexPluginList.arguments(for: ref)
        let result: CommandResult
        do {
            result = try await commandRunner.run(executable: executable, args: args, env: env, cwd: nil)
        } catch CommandRunnerError.outputTruncated(let path, let limit) {
            throw CommandRunnerError.outputTruncated(path, limit)
        } catch {
            return false
        }
        guard
            result.isSuccess,
            let plugins = try? CodexPluginList.parse(result.stdout),
            let entry = plugins.first(where: { $0.matches(ref) }),
            let sourcePath = entry.sourcePath,
            !sourcePath.isEmpty
        else {
            return false
        }
        guard
            let finding = await AgentPluginDeployedCopyInspector.deployedCopyFinding(
                installPath: sourcePath,
                renderedHooksURL: renderedHooksURL,
                fileManager: renderer.fileManager,
                ladderProbe: ladderProbe
            )
        else {
            return false
        }
        return finding.differsFromCurrentRender || !finding.helperReachable
    }

    /// Matches by `pluginId == <plugin>@<marketplace>` first, by the
    /// bare plugin name for older builds, then by the command only when
    /// `pluginId` is absent.
    func codexHookMatches(_ hook: HookEntry, ref: AgentPluginMarketplaceRef) -> Bool {
        if hook.pluginId == ref.pluginRef {
            return true
        }
        if let pluginId = hook.pluginId, pluginId == ref.pluginName {
            return true
        }
        guard hook.pluginId == nil, let command = hook.command else {
            return false
        }
        return command.contains(AgentRuntimeEnvironment.hookExecutableName)
            && command.contains("--provider codex")
    }

}
