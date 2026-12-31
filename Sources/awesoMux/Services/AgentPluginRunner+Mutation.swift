import AwesoMuxConfig
import Foundation
import os

extension ProcessAgentPluginRunner {
    /// A single argv-mutation step: whether it changed provider state, so a later
    /// failure can be reported as repairable only when something was actually
    /// mutated. Providers that mutate at every step pass
    /// `mutates: true` throughout.
    struct MutationStep {
        var args: [String]
        var mutates: Bool
        /// Per-step overrides for a step that must target a different binary or
        /// environment than the rest of the sequence — the clean-reinstall
        /// uninstall (INT-651) runs against the *recorded* install, not the
        /// live settings. `nil` uses the sequence-wide values.
        var executable: String?
        var env: [String: String]?

        init(
            _ args: [String],
            mutates: Bool = true,
            executable: String? = nil,
            env: [String: String]? = nil
        ) {
            self.args = args
            self.mutates = mutates
            self.executable = executable
            self.env = env
        }
    }

    enum MutationResult {
        case success
        case failure(AgentPluginActionOutcome)
    }

    /// Runs one CLI mutation and maps its outcome. The `mapCommandError` closure is
    /// the only provider-specific piece: it turns a `CommandRunnerError` into a
    /// status, so Codex keeps timeout→Unsupported and Claude keeps
    /// timeout→needsRepair. The closure receives the executable the failed call
    /// actually ran — a step-level override may differ from the sequence-wide
    /// executable, and "not found at …" must name the right binary. A
    /// present-but-nonzero exit is shared: needsRepair with diagnostics attached.
    func runMutation(
        executable: String,
        args: [String],
        env: [String: String],
        mapCommandError: (CommandRunnerError, String) -> AgentPluginStatus
    ) async -> MutationResult {
        let result: CommandResult
        do {
            result = try await commandRunner.run(executable: executable, args: args, env: env, cwd: nil)
        } catch let error as CommandRunnerError {
            return .failure(AgentPluginActionOutcome(status: mapCommandError(error, executable)))
        } catch {
            return .failure(AgentPluginActionOutcome(status: .unsupported(error.localizedDescription)))
        }

        guard result.isSuccess else {
            return .failure(
                AgentPluginActionOutcome(
                    status: .needsRepair("The command failed; see diagnostics"),
                    diagnostics: diagnostics(
                        executable: executable, args: args, result: result,
                        summary: "\(executable) \(args.joined(separator: " ")) exited \(result.exitCode)"
                    )
                ))
        }
        return .success
    }

    /// Runs a sequence of mutation steps, stopping at the first failure. Once a
    /// state-changing step has succeeded, a later failure is reported as repairable
    /// (with `repairGuidance`) so the user can reconcile a partial install/uninstall
    /// rather than being stranded. Returns `nil` on success.
    func runMutationSteps(
        executable: String,
        steps: [MutationStep],
        env: [String: String],
        repairGuidance: String,
        mapCommandError: (CommandRunnerError, String) -> AgentPluginStatus
    ) async -> AgentPluginActionOutcome? {
        var didMutate = false
        for step in steps {
            switch await runMutation(
                executable: step.executable ?? executable,
                args: step.args,
                env: step.env ?? env,
                mapCommandError: mapCommandError
            ) {
            case .success:
                if step.mutates {
                    didMutate = true
                }
            case .failure(let outcome):
                return didMutate
                    ? outcome.asRepairableFailure(repairGuidance: repairGuidance)
                    : outcome
            }
        }
        return nil
    }

    func mergedToolPath(processPath: String? = nil) -> String {
        // The default (no override) merges the safe defaults with the *process*
        // PATH, which cannot change over a run — so it is computed once and cached
        // module-level. A test-supplied `processPath` bypasses the cache: it varies
        // per call and must never poison the shared value.
        if let processPath {
            return Self.mergeToolPath(processPath: processPath)
        }
        return cachedProcessMergedToolPath
    }

    static func mergeToolPath(processPath: String?) -> String {
        var entries = ProcessCommandRunner.defaultToolPath
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
        let existing = Set(entries)
        let extras = (processPath ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !existing.contains($0) }
        entries.append(contentsOf: extras)
        return entries.joined(separator: ":")
    }
}

/// Cached merge of the safe defaults with the live process `PATH`. Both inputs are
/// fixed for the lifetime of the process, so the dedup is done once here rather
/// than on every spawn (the runner is a value type, so this can't be a stored
/// property). Test overrides pass an explicit `processPath` and skip this.
private let cachedProcessMergedToolPath: String = ProcessAgentPluginRunner.mergeToolPath(
    processPath: ProcessInfo.processInfo.environment["PATH"]
)

// MARK: - AgentPluginRunnerError

enum AgentPluginRunnerError: Error, Equatable, Sendable {
    /// The running bundle exposes no helper path to bake (e.g. a unit-test host).
    /// Surfaces as `Unsupported` to the card.
    case helperPathUnavailable
}
