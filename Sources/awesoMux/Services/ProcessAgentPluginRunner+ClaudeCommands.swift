import AwesoMuxConfig
import Foundation
import SecureFileIO

extension ProcessAgentPluginRunner {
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
                "claude plugin marketplace remove \(ref.marketplaceName) --scope user"
            ]
        }
    }

    // MARK: Internals

    /// Read-only presence + deployed-copy probe for the clean-reinstall path.
    /// Use one list snapshot for both plugin identities. A nil result leaves
    /// their presence unknown. Throw spawn errors so Repair can retry with the
    /// live binary when the recorded executable no longer works.
    func claudeInstalledEntries(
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

    static func uniqueRefs(_ refs: [AgentPluginMarketplaceRef]) -> [AgentPluginMarketplaceRef] {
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
    func claudeEnvironment(setup: AgentIntegrationSetup) -> [String: String] {
        var env: [String: String] = ["PATH": mergedToolPath()]
        env["CLAUDE_CONFIG_DIR"] = claudeConfigHome(setup: setup).path
        return env
    }
}
