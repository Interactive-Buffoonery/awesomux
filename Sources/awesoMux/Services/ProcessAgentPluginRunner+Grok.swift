import AwesoMuxConfig
import Foundation

// MARK: - Grok path

extension ProcessAgentPluginRunner {
    // MARK: Status

    func grokStatus(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        await grokStatusReport(setup: liveSetup)
    }

    private func grokStatusReport(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        let setup = effectiveSetupForRecordedInstall(provider: .grok, current: liveSetup)
        let executable = resolvedExecutable(provider: .grok, setup: setup)
        let home = grokHome(setup: setup)

        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !grokDirectoryExists(home)
        {
            return AgentPluginStatusReport(status: .needsRepair(grokMissingHomeGuidance(home: home)), presence: .absent)
        }

        guard
            let ref = effectiveRefForRecordedInstall(provider: .grok, setup: setup)
                ?? (try? marketplaceRef(provider: .grok))
        else {
            return AgentPluginStatusReport(status: .unsupported("Bundled Grok plugin manifest is missing"))
        }

        let args = ["plugin", "list", "--json"]
        let result: CommandResult
        do {
            result = try await commandRunner.run(
                executable: executable,
                args: args,
                env: grokEnvironment(home: home),
                cwd: nil
            )
        } catch let error as CommandRunnerError {
            return grokProbeFailure(error, executable: executable)
        } catch {
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        }

        guard result.isSuccess else {
            return AgentPluginStatusReport(
                status: .needsRepair("grok plugin list failed; re-install may be required"),
                diagnostics: diagnostics(
                    executable: executable, args: args, result: result,
                    summary: "grok plugin list --json exited \(result.exitCode)"
                )
            )
        }

        return grokMapList(
            result.stdout,
            ref: ref,
            hasInstallRecord: installRecord(provider: .grok, setup: setup) != nil,
            allowedHome: home
        )
    }

    private func grokProbeFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatusReport {
        switch error {
        case .executableNotFound:
            return AgentPluginStatusReport(status: .unsupported("The grok CLI was not found at \(executable)"))
        case .spawnFailed(_, let reason):
            return AgentPluginStatusReport(status: .unsupported("grok could not be started at \(executable): \(reason)"))
        case .outputTruncated:
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        case .timedOut:
            return AgentPluginStatusReport(status: .unsupported("grok plugin list timed out"))
        }
    }

    private func grokMutationFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatus {
        switch error {
        case .executableNotFound:
            return .unsupported("The grok CLI was not found at \(executable)")
        case .spawnFailed(_, let reason):
            return .unsupported("grok could not be started at \(executable): \(reason)")
        case .outputTruncated:
            return .needsRepair(error.localizedDescription)
        case .timedOut:
            return .unsupported("grok timed out")
        }
    }

    private func grokMapList(
        _ stdout: String,
        ref: AgentPluginMarketplaceRef,
        hasInstallRecord: Bool,
        allowedHome: URL
    ) -> AgentPluginStatusReport {
        let entries: [GrokPluginListEntry]
        do {
            entries = try GrokPluginList.parse(stdout)
        } catch {
            return AgentPluginStatusReport(status: .unsupported("This grok version does not support plugin list --json"))
        }

        guard let entry = entries.first(where: { $0.matches(ref) }) else {
            return AgentPluginStatusReport(
                status: hasInstallRecord
                    ? .needsRepair("awesoMux's Grok plugin was installed but Grok reports no matching plugin; repair or remove it")
                    : .notInstalled,
                presence: .absent
            )
        }

        // `plugin list --json` may still report a disabled plugin as "installed";
        // it is the only non-interactive status source, so installed reads as enabled.
        switch entry.status?.lowercased() {
        case "disabled":
            return AgentPluginStatusReport(status: .disabled)
        case "error", "errored", "failed", "invalid":
            return AgentPluginStatusReport(
                status: .needsRepair("The Grok plugin reported status \(entry.status ?? "unknown")"),
                presence: .present
            )
        default:
            // Breakage outranks freshness: a structurally stale deploy
            // (snake_case events, missing directories) genuinely does not run,
            // so it must read Needs Repair even when the record also drifts —
            // and every pre-fingerprint legacy install has a missing digest,
            // which alone would otherwise mask breakage behind an update
            // offer. Only after the deployed hooks inspect healthy does
            // digest drift downgrade to an offer (INT-882): the plugin runs,
            // the bundle just ships newer source.
            if let guidance = GrokInstalledHooksInspector.repairGuidanceIfStale(
                pluginDirectoryPath: entry.path,
                allowedHome: allowedHome,
                fileManager: renderer.fileManager
            ) {
                return AgentPluginStatusReport(status: .needsRepair(guidance), presence: .present)
            }
            if let guidance = outdatedSourceContentGuidance(provider: .grok, configHome: allowedHome.path) {
                return AgentPluginStatusReport(status: .updateAvailable(guidance))
            }
            return AgentPluginStatusReport(status: .enabled)
        }
    }

    // MARK: Enable / install

    func grokEnableOrInstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let executable = resolvedExecutable(provider: .grok, setup: setup)
        let home = grokHome(setup: setup)

        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !grokDirectoryExists(home)
        {
            return AgentPluginActionOutcome(status: .needsRepair(grokMissingHomeGuidance(home: home)))
        }

        let tree: AgentPluginRenderedTree
        let ref: AgentPluginMarketplaceRef
        do {
            tree = try renderedTree(provider: .grok, setup: setup)
            ref = try AgentPluginMarketplaceRef.read(fromRenderedTreeAt: tree.marketplaceRootURL, fileManager: renderer.fileManager)
        } catch AgentPluginRunnerError.helperPathUnavailable {
            return AgentPluginActionOutcome(status: .unsupported("The bundled status helper could not be resolved"))
        } catch {
            return AgentPluginActionOutcome(status: .needsRepair("Rendering the Grok plugin failed: \(error.localizedDescription)"))
        }

        let pluginDirectory = grokPluginDirectory(tree: tree, ref: ref)
        let env = grokEnvironment(home: home)
        let steps: [MutationStep] = [
            MutationStep(["plugin", "validate", pluginDirectory.path], mutates: false),
            MutationStep(["plugin", "install", pluginDirectory.path, "--trust"]),
        ]
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: "Install failed partway through; use Repair to reconcile",
            mapCommandError: { grokMutationFailure($0, executable: $1) }
        ) {
            return failure
        }

        let recordWarning = recordInstallWarning(provider: .grok, setup: setup, tree: tree, ref: ref)
        return AgentPluginActionOutcome(
            status: .enabled,
            guidance: [recordWarning, "Restart open Grok sessions to pick this up"]
                .compactMap { $0 }
                .joined(separator: "\n")
        )
    }

    // MARK: Disable

    func grokDisable(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .grok, current: setup)
        let executable = resolvedExecutable(provider: .grok, setup: setup)
        let home = grokHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .grok, setup: setup)
                ?? (try? marketplaceRef(provider: .grok))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled Grok plugin manifest is missing"))
        }

        switch await runMutation(
            executable: executable,
            args: ["plugin", "disable", ref.pluginName],
            env: grokEnvironment(home: home),
            mapCommandError: { grokMutationFailure($0, executable: $1) }
        ) {
        case .success:
            return AgentPluginActionOutcome(status: .disabled)
        case .failure(let outcome):
            return outcome
        }
    }

    // MARK: Uninstall

    func grokUninstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .grok, current: setup)
        let executable = resolvedExecutable(provider: .grok, setup: setup)
        let home = grokHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .grok, setup: setup)
                ?? (try? marketplaceRef(provider: .grok))
        else {
            return AgentPluginActionOutcome(status: .unsupported("Bundled Grok plugin manifest is missing"))
        }

        switch await runMutation(
            executable: executable,
            args: ["plugin", "uninstall", ref.pluginName, "--confirm"],
            env: grokEnvironment(home: home),
            mapCommandError: { grokMutationFailure($0, executable: $1) }
        ) {
        case .success:
            try? removeInstallRecord(provider: .grok, setup: setup)
            return AgentPluginActionOutcome(status: .notInstalled)
        case .failure(let outcome):
            return outcome
        }
    }

    // MARK: Confirmation copy

    func grokConfirmationTitle(_ action: AgentPluginAction) -> String {
        switch action {
        case .enableOrInstall: "Install the Grok status plugin"
        case .update:
            String(localized: "Update the Grok status plugin", comment: "Confirm updating this status plugin")
        case .repair: "Repair the Grok status plugin"
        case .disable: "Disable the Grok status plugin"
        case .uninstall: "Remove the Grok status plugin"
        }
    }

    func grokCommandLines(_ action: AgentPluginAction, ref: AgentPluginMarketplaceRef) -> [String] {
        switch action {
        case .enableOrInstall, .repair, .update:
            [
                "grok plugin validate [generated awesoMux plugin path]",
                "grok plugin install [generated awesoMux plugin path] --trust",
            ]
        case .disable:
            ["grok plugin disable \(ref.pluginName)"]
        case .uninstall:
            ["grok plugin uninstall \(ref.pluginName) --confirm"]
        }
    }

    // MARK: GROK_HOME

    func grokHome(setup: AgentIntegrationSetup) -> URL {
        if let configHome = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines), !configHome.isEmpty {
            return URL(fileURLWithPath: (configHome as NSString).expandingTildeInPath)
        }
        return homeDirectoryURL.appending(path: ".grok", directoryHint: .isDirectory)
    }

    private func grokMissingHomeGuidance(home: URL) -> String {
        "GROK_HOME does not exist: \(home.path). Point the Config home field at an existing directory (or clear it for ~/.grok), then Repair"
    }

    private func grokEnvironment(home: URL) -> [String: String] {
        [
            "GROK_HOME": home.path,
            "PATH": mergedToolPath(),
        ]
    }

    private func grokPluginDirectory(
        tree: AgentPluginRenderedTree,
        ref: AgentPluginMarketplaceRef
    ) -> URL {
        tree.marketplaceRootURL
            .appending(path: "plugins", directoryHint: .isDirectory)
            .appending(path: ref.pluginName, directoryHint: .isDirectory)
    }

    private func grokDirectoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return renderer.fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
