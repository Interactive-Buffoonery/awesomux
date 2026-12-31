import AwesoMuxConfig
import Foundation

// MARK: - Antigravity path

extension ProcessAgentPluginRunner {
    // MARK: Status

    func antigravityStatus(setup liveSetup: AgentIntegrationSetup) async -> AgentPluginStatusReport {
        await antigravityStatusReport(setup: liveSetup)
    }

    private func antigravityStatusReport(
        setup liveSetup: AgentIntegrationSetup
    ) async -> AgentPluginStatusReport {
        let setup = effectiveSetupForRecordedInstall(provider: .antigravity, current: liveSetup)
        let executable = resolvedExecutable(provider: .antigravity, setup: setup)
        let home = antigravityHome(setup: setup)

        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !antigravityDirectoryExists(home)
        {
            return AgentPluginStatusReport(
                status: .needsRepair(antigravityMissingHomeGuidance(home: home)),
                presence: .absent
            )
        }

        guard
            let ref = effectiveRefForRecordedInstall(provider: .antigravity, setup: setup)
                ?? (try? marketplaceRef(provider: .antigravity))
        else {
            return AgentPluginStatusReport(
                status: .unsupported(
                    String(
                        localized: "Bundled Antigravity plugin manifest is missing",
                        comment: "Antigravity integration status or repair guidance"))
            )
        }

        return await queryAntigravity(setup: setup, executable: executable, home: home, ref: ref)
    }

    private func queryAntigravity(setup: AgentIntegrationSetup, executable: String, home: URL, ref: AgentPluginMarketplaceRef) async
        -> AgentPluginStatusReport
    {
        let args = antigravityArgs(["plugin", "list", "--json"], home: home)
        let result: CommandResult
        do {
            result = try await commandRunner.run(
                executable: executable,
                args: args,
                env: antigravityEnvironment(home: home),
                cwd: nil
            )
        } catch let error as CommandRunnerError {
            return antigravityProbeFailure(error, executable: executable)
        } catch {
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        }

        guard result.isSuccess else {
            return AgentPluginStatusReport(
                status: .needsRepair(
                    String(
                        localized: "agy plugin list failed; re-install may be required",
                        comment: "Antigravity integration status or repair guidance")),
                diagnostics: diagnostics(
                    executable: executable,
                    args: args,
                    result: result,
                    summary: "agy plugin list --json exited \(result.exitCode)"
                )
            )
        }

        return antigravityMapList(
            result.stdout,
            ref: ref,
            hasInstallRecord: installRecord(provider: .antigravity, setup: setup) != nil,
            allowedHome: home
        )
    }

    private func antigravityProbeFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatusReport {
        switch error {
        case .executableNotFound:
            return AgentPluginStatusReport(
                status: .unsupported(
                    String(
                        localized: "The agy CLI was not found at \(executable)",
                        comment: "Antigravity integration status or repair guidance"))
            )
        case .spawnFailed(_, let reason):
            return AgentPluginStatusReport(
                status: .unsupported(
                    String(
                        localized: "agy could not be started at \(executable): \(reason)",
                        comment: "Antigravity integration status or repair guidance"))
            )
        case .outputTruncated:
            return AgentPluginStatusReport(status: .unsupported(error.localizedDescription))
        case .timedOut:
            return AgentPluginStatusReport(
                status: .unsupported(
                    String(localized: "agy plugin list timed out", comment: "Antigravity integration status or repair guidance")))
        }
    }

    private func antigravityMutationFailure(
        _ error: CommandRunnerError,
        executable: String
    ) -> AgentPluginStatus {
        switch error {
        case .executableNotFound:
            return .unsupported(
                String(
                    localized: "The agy CLI was not found at \(executable)", comment: "Antigravity integration status or repair guidance"))
        case .spawnFailed(_, let reason):
            return .unsupported(
                String(
                    localized: "agy could not be started at \(executable): \(reason)",
                    comment: "Antigravity integration status or repair guidance"))
        case .outputTruncated:
            return .needsRepair(error.localizedDescription)
        case .timedOut:
            return .unsupported(String(localized: "agy timed out", comment: "Antigravity integration status or repair guidance"))
        }
    }

    private func antigravityMapList(
        _ stdout: String,
        ref: AgentPluginMarketplaceRef,
        hasInstallRecord: Bool,
        allowedHome: URL
    ) -> AgentPluginStatusReport {
        let entries: [AntigravityPluginListEntry]
        do {
            entries = try AntigravityPluginList.parse(stdout)
        } catch {
            return AgentPluginStatusReport(
                status: .unsupported(
                    String(
                        localized: "This agy version does not support plugin list --json",
                        comment: "Antigravity integration status or repair guidance"))
            )
        }

        guard let entry = entries.first(where: { $0.matches(ref) }) else {
            return AgentPluginStatusReport(
                status: hasInstallRecord
                    ? .needsRepair(
                        String(
                            localized:
                                "awesoMux's Antigravity plugin was installed but Antigravity reports no matching plugin; repair or remove it",
                            comment: "Antigravity integration status or repair guidance")
                    )
                    : .notInstalled,
                presence: .absent
            )
        }

        if entry.enabled == false {
            return AgentPluginStatusReport(status: .disabled)
        }

        if let guidance = AntigravityInstalledHooksInspector.repairGuidanceIfStale(
            pluginDirectoryPath: entry.path,
            allowedHome: allowedHome,
            fileManager: renderer.fileManager
        ) {
            return AgentPluginStatusReport(status: .needsRepair(guidance), presence: .present)
        }

        if let guidance = outdatedSourceContentGuidance(
            provider: .antigravity,
            configHome: allowedHome.path
        ) {
            return AgentPluginStatusReport(status: .updateAvailable(guidance))
        }

        return AgentPluginStatusReport(status: .enabled)
    }

    // MARK: Enable / install

    func antigravityEnableOrInstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let executable = resolvedExecutable(provider: .antigravity, setup: setup)
        let home = antigravityHome(setup: setup)

        if let configured = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configured.isEmpty,
            !antigravityDirectoryExists(home)
        {
            return AgentPluginActionOutcome(
                status: .needsRepair(antigravityMissingHomeGuidance(home: home))
            )
        }

        let tree: AgentPluginRenderedTree
        let ref: AgentPluginMarketplaceRef
        do {
            tree = try renderedTree(provider: .antigravity, setup: setup)
            ref = try AgentPluginMarketplaceRef.read(
                fromRenderedTreeAt: tree.marketplaceRootURL,
                fileManager: renderer.fileManager
            )
        } catch AgentPluginRunnerError.helperPathUnavailable {
            return AgentPluginActionOutcome(
                status: .unsupported(
                    String(
                        localized: "The bundled status helper could not be resolved",
                        comment: "Antigravity integration status or repair guidance"))
            )
        } catch {
            return AgentPluginActionOutcome(
                status: .needsRepair(
                    String(
                        localized: "Rendering the Antigravity plugin failed: \(error.localizedDescription)",
                        comment: "Antigravity integration status or repair guidance")
                )
            )
        }

        return await installAntigravity(setup: setup, executable: executable, home: home, tree: tree, ref: ref)
    }

    private func installAntigravity(
        setup: AgentIntegrationSetup, executable: String, home: URL, tree: AgentPluginRenderedTree, ref: AgentPluginMarketplaceRef
    ) async -> AgentPluginActionOutcome {
        let pluginDirectory = antigravityPluginDirectory(tree: tree, ref: ref)
        let env = antigravityEnvironment(home: home)
        let steps: [MutationStep] = [
            MutationStep(
                antigravityArgs(["plugin", "validate", pluginDirectory.path], home: home),
                mutates: false
            ),
            MutationStep(
                antigravityArgs(["plugin", "install", pluginDirectory.path], home: home)
            ),
            MutationStep(
                antigravityArgs(["plugin", "enable", ref.pluginName], home: home)
            ),
        ]
        if let failure = await runMutationSteps(
            executable: executable,
            steps: steps,
            env: env,
            repairGuidance: String(
                localized: "Install failed partway through; use Repair to reconcile",
                comment: "Antigravity integration status or repair guidance"),
            mapCommandError: { antigravityMutationFailure($0, executable: $1) }
        ) {
            return failure
        }

        let recordWarning = recordInstallWarning(
            provider: .antigravity,
            setup: setup,
            tree: tree,
            ref: ref
        )
        return AgentPluginActionOutcome(
            status: .enabled,
            guidance: [
                recordWarning,
                String(
                    localized: "Restart open Antigravity sessions to pick this up",
                    comment: "Antigravity integration status or repair guidance"),
            ]
            .compactMap { $0 }
            .joined(separator: "\n")
        )
    }

    // MARK: Disable

    func antigravityDisable(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .antigravity, current: setup)
        let executable = resolvedExecutable(provider: .antigravity, setup: setup)
        let home = antigravityHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .antigravity, setup: setup)
                ?? (try? marketplaceRef(provider: .antigravity))
        else {
            return AgentPluginActionOutcome(
                status: .unsupported(
                    String(
                        localized: "Bundled Antigravity plugin manifest is missing",
                        comment: "Antigravity integration status or repair guidance"))
            )
        }

        switch await runMutation(
            executable: executable,
            args: antigravityArgs(["plugin", "disable", ref.pluginName], home: home),
            env: antigravityEnvironment(home: home),
            mapCommandError: { antigravityMutationFailure($0, executable: $1) }
        ) {
        case .success:
            return AgentPluginActionOutcome(status: .disabled)
        case .failure(let outcome):
            return outcome
        }
    }

    // MARK: Uninstall

    func antigravityUninstall(setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        let setup = effectiveSetupForRecordedInstall(provider: .antigravity, current: setup)
        let executable = resolvedExecutable(provider: .antigravity, setup: setup)
        let home = antigravityHome(setup: setup)
        guard
            let ref = effectiveRefForRecordedInstall(provider: .antigravity, setup: setup)
                ?? (try? marketplaceRef(provider: .antigravity))
        else {
            return AgentPluginActionOutcome(
                status: .unsupported(
                    String(
                        localized: "Bundled Antigravity plugin manifest is missing",
                        comment: "Antigravity integration status or repair guidance"))
            )
        }

        switch await runMutation(
            executable: executable,
            args: antigravityArgs(["plugin", "uninstall", ref.pluginName], home: home),
            env: antigravityEnvironment(home: home),
            mapCommandError: { antigravityMutationFailure($0, executable: $1) }
        ) {
        case .success:
            try? removeInstallRecord(provider: .antigravity, setup: setup)
            return AgentPluginActionOutcome(status: .notInstalled)
        case .failure(let outcome):
            return outcome
        }
    }

    // MARK: Config home

    func antigravityHome(setup: AgentIntegrationSetup) -> URL {
        AgentConfigHome.url(
            setup: setup,
            defaultDirectoryName: ".gemini",
            homeDirectoryURL: homeDirectoryURL
        )
    }

    private func antigravityArgs(_ subcommandArgs: [String], home: URL) -> [String] {
        ["--gemini_dir=\(home.path)"] + subcommandArgs
    }

    private func antigravityMissingHomeGuidance(home: URL) -> String {
        String(
            localized:
                "Antigravity config home does not exist: \(home.path). Point the Config home field at an existing directory (or clear it for ~/.gemini), then Repair",
            comment: "Antigravity integration status or repair guidance")
    }

    private func antigravityEnvironment(home: URL) -> [String: String] {
        [
            "PATH": mergedToolPath()
        ]
    }

    private func antigravityPluginDirectory(
        tree: AgentPluginRenderedTree,
        ref: AgentPluginMarketplaceRef
    ) -> URL {
        tree.marketplaceRootURL
            .appending(path: "plugins", directoryHint: .isDirectory)
            .appending(path: ref.pluginName, directoryHint: .isDirectory)
    }

    private func antigravityDirectoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return renderer.fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
