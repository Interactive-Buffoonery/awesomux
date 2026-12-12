import AwesoMuxConfig
import Foundation
import os

// MARK: - AgentPluginRunner

/// Orchestrates install/status/enable/disable/uninstall for the CLI-driven agent
/// providers (Claude Code, Codex), composing the INT-519 primitives —
/// `CommandRunner`, the Codex app-server client, and `AgentPluginTemplateRenderer`
/// — into the operations the settings cards drive. See ADR-0012.
///
/// The consent boundary (decision 1) lives here: `status(provider:setup:)` runs
/// only read-only probes (`claude plugin list --json`, Codex `hooks/list`,
/// `codex doctor`) and compares bundled hooks in memory. Mutations
/// (`marketplace add`, `install`, `enable`/`disable`, `uninstall`,
/// `config/batchWrite`) happen only through the explicit action ops. Nothing in a
/// status read writes provider state.
protocol AgentPluginRunner: Sendable {
    func status(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginStatusReport

    func enableOrInstall(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome

    func repair(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome

    func update(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup,
        verifiedOnly: Bool,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async -> AgentPluginActionOutcome

    func disable(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome

    func uninstall(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome

    /// The exact targets a mutation will touch, as data the confirmation sheet
    /// renders verbatim. Pure: computes paths and refs without writing anything
    /// (no render, no CLI), so it never crosses the consent boundary.
    func confirmation(
        for action: AgentPluginAction,
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) -> AgentPluginConfirmation

    /// The resolved config folder a setup targets; install records key on it.
    func pluginConfigHome(provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> String

    /// Folders with an awesoMux install record, so installs outside the
    /// configured folders stay visible and removable.
    func recordedConfigHomes(provider: AgentPluginProvider) -> [String]

    func canCheckForUpdates(provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> Bool
}

// MARK: - AgentPluginAction

/// The mutating operations gated behind the confirmation sheet.
enum AgentPluginAction: Equatable, Sendable {
    case enableOrInstall
    case repair
    case update(verifiedOnly: Bool)
    case disable
    case uninstall
}

// MARK: - AgentPluginConfirmation

/// What a mutation will touch, surfaced before the user confirms. The command
/// lines are human-readable intent strings, not the literal argv (the runner owns
/// argv); they name the executable and the resolved target so the sheet shows
/// "what runs where".
struct AgentPluginConfirmation: Equatable, Sendable {
    var action: AgentPluginAction
    var title: String
    var executablePath: String
    /// The config target(s) the op affects — Claude `--scope user` settings home,
    /// or the resolved Codex `CODEX_HOME`.
    var configTargets: [String]
    /// Human command-intent lines rendered verbatim, e.g.
    /// "claude plugin install awesomux-runtime-status@awesomux-claude --scope user".
    var commandLines: [String]
}

// MARK: - CodexAppServerClientFactory

/// Spawns a fresh app-server client per Codex op (decision 3, spawn-per-op). Prod
/// wires `ProcessCodexAppServerClient.spawning`; tests inject a closure returning
/// a `StubCodexAppServerClient`. Throws `CodexAppServerError.appServerUnavailable`
/// when the subcommand cannot be started — the version-skew → `Unsupported` path.
typealias CodexAppServerClientFactory =
    @Sendable (
        _ codexExecutable: String,
        _ codexHome: String
    ) throws -> CodexAppServerClient

// MARK: - ProcessAgentPluginRunner

struct ProcessAgentPluginRunner: AgentPluginRunner {
    var commandRunner: CommandRunner
    var renderer: AgentPluginTemplateRenderer
    var codexClientFactory: CodexAppServerClientFactory
    var homeDirectoryURL: URL
    var helperPathResolver: @Sendable () -> AgentHookHelperPath?
    /// Resolves a Spotlight bundle identifier baked into a deployed
    /// runtime-resolution ladder to whether an executable helper sits behind it
    /// (INT-882). Reachability and drift-masking decisions consult this instead
    /// of sniffing for `mdfind` text, which a dead dev deploy also carries.
    var ladderProbe: AgentPluginDeployedCopyInspector.LadderProbe
    var installStateDirectoryURL: URL
    var legacyInstallStateDirectoryURL: URL

    private static let logger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "AgentPluginRunner"
    )

    init(
        commandRunner: CommandRunner = ProcessCommandRunner(),
        renderer: AgentPluginTemplateRenderer? = nil,
        codexClientFactory: @escaping CodexAppServerClientFactory = { executable, home in
            // Resolve a bare `codex` against the same PATH the CLI mutation path
            // uses (defaults + live process PATH), so status and enable/uninstall
            // find the binary in the same places. Defaulting the transport to the
            // defaults-only PATH would let enable succeed while status reports the
            // binary missing for a codex installed via nvm/asdf.
            try ProcessCodexAppServerClient.spawning(
                codexExecutable: executable,
                codexHome: home,
                searchPath: ProcessAgentPluginRunner.mergeToolPath(
                    processPath: ProcessInfo.processInfo.environment["PATH"]
                )
            )
        },
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        helperPathResolver: @escaping @Sendable () -> AgentHookHelperPath? = { AgentHookHelperPath.resolve() },
        ladderProbe: @escaping AgentPluginDeployedCopyInspector.LadderProbe = AgentPluginDeployedCopyInspector.systemLadderProbe,
        installStateDirectoryURL: URL? = nil,
        legacyInstallStateDirectoryURL: URL? = nil
    ) {
        let resolvedRenderer = renderer ?? AgentPluginTemplateRenderer()
        // Default the install-state location to the rendered tree's own root,
        // not a hardcoded production path (INT-882): the bare init the settings
        // view model uses used to pin every build — development worktree builds
        // included — to the installed app's plugin-install manifest while
        // rendering into their own profile directory. Each build then saw the
        // other's records as drift (or masked real drift), driving the recurring
        // reinstall nag. The default renderer resolves to the running profile's
        // support directory, so this keeps records and rendered trees in the
        // same scope; an explicitly injected renderer still owns the location
        // for test isolation.
        let resolvedInstallStateDirectoryURL =
            installStateDirectoryURL ?? resolvedRenderer.rootDirectoryURL
        self.commandRunner = commandRunner
        self.renderer = resolvedRenderer
        self.codexClientFactory = codexClientFactory
        self.homeDirectoryURL = homeDirectoryURL
        self.helperPathResolver = helperPathResolver
        self.ladderProbe = ladderProbe
        self.installStateDirectoryURL = resolvedInstallStateDirectoryURL
        self.legacyInstallStateDirectoryURL =
            legacyInstallStateDirectoryURL
            ?? (renderer == nil && installStateDirectoryURL == nil
                ? AgentIntegrationInstallStateLocation.legacyDevelopmentDirectoryURL
                : resolvedInstallStateDirectoryURL)
    }

    // MARK: Status

    /// A background check must not launch a previous install's executable
    /// after the user has switched to a different one in Settings.
    func canCheckForUpdates(provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> Bool {
        guard setup.enabled, let record = installRecord(provider: provider, setup: setup) else { return false }
        return record.binaryPath == resolvedExecutable(provider: provider, setup: setup)
    }

    func status(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginStatusReport {
        var report: AgentPluginStatusReport
        switch provider {
        case .claudeCode:
            report = await claudeStatus(setup: setup)
        case .codex:
            report = await codexStatus(setup: setup)
        case .grok:
            report = await grokStatus(setup: setup)
        case .antigravity:
            report = await antigravityStatus(setup: setup)
        }
        report.note = Self.mergedStatusNote(report.note, installManifestLoadWarning())
        return report
    }

    private static func mergedStatusNote(_ existing: String?, _ addition: String?) -> String? {
        guard let addition else { return existing }
        guard let existing, !existing.isEmpty else { return addition }
        return existing + "\n" + addition
    }

    // MARK: Actions

    func enableOrInstall(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome {
        await withInstallStateLock {
            await installAssumingLock(provider: provider, setup: setup)
        }
    }

    private func installAssumingLock(provider: AgentPluginProvider, setup: AgentIntegrationSetup) async -> AgentPluginActionOutcome {
        switch provider {
        case .claudeCode: await claudeEnableOrInstall(setup: setup)
        case .codex: await codexEnableOrInstall(setup: setup)
        case .grok: await grokEnableOrInstall(setup: setup)
        case .antigravity: await antigravityEnableOrInstall(setup: setup)
        }
    }

    func update(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup,
        verifiedOnly: Bool,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async -> AgentPluginActionOutcome {
        guard setup.enabled else { return AgentPluginActionOutcome(status: .notConfigured) }
        return await withInstallStateLock(isUpdate: true) {
            let latest = await status(provider: provider, setup: setup)
            guard latest.status.hasUpdate, !Task.isCancelled, await stillCurrent() else {
                return AgentPluginActionOutcome(status: latest.status, diagnostics: latest.diagnostics)
            }
            if verifiedOnly {
                guard provider == .claudeCode, latest.canUpdateDirectly else { return AgentPluginActionOutcome(status: latest.status) }
                return await updateClaudeInPlace(setup: setup, stillCurrent: stillCurrent)
            }
            // Only a reviewed provider confirmation can reach this path.
            return await installAssumingLock(provider: provider, setup: setup)
        }
    }

    func repair(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome {
        // Repair re-renders and re-installs in place; the enable/install path is
        // idempotent (`marketplace add` re-validates, `install` re-enables), so it
        // doubles as repair.
        await enableOrInstall(provider: provider, setup: setup)
    }

    func disable(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome {
        await withInstallStateLock {
            switch provider {
            case .claudeCode:
                await claudeDisable(setup: setup)
            case .codex:
                await codexDisable(setup: setup)
            case .grok:
                await grokDisable(setup: setup)
            case .antigravity:
                await antigravityDisable(setup: setup)
            }
        }
    }

    func uninstall(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) async -> AgentPluginActionOutcome {
        await withInstallStateLock {
            switch provider {
            case .claudeCode:
                await claudeUninstall(setup: setup)
            case .codex:
                await codexUninstall(setup: setup)
            case .grok:
                await grokUninstall(setup: setup)
            case .antigravity:
                await antigravityUninstall(setup: setup)
            }
        }
    }

    private static let busyInstallMessage = String(
        localized: "Another awesoMux instance is changing agent integrations; try again",
        comment: "CLI agent plugin install state lock contention action error"
    )

    private func busyInstallOutcome(isUpdate: Bool) -> AgentPluginActionOutcome {
        let message = Self.busyInstallMessage
        guard isUpdate else { return AgentPluginActionOutcome(status: .needsRepair(message)) }
        return AgentPluginActionOutcome(status: .updateAvailable(AgentPluginSourceFingerprint.outdatedInstallGuidance), guidance: message)
    }

    private func withInstallStateLock(
        isUpdate: Bool = false,
        _ operation: () async -> AgentPluginActionOutcome
    ) async -> AgentPluginActionOutcome {
        do {
            let lock = try AgentIntegrationInstallStateLock.acquire(
                in: installStateDirectoryURL,
                fileManager: renderer.fileManager
            )
            defer { lock.release() }
            try prepareInstallManifestForMutation()
            return await operation()
        } catch AgentIntegrationInstallStateLockError.busy {
            return busyInstallOutcome(isUpdate: isUpdate)
        } catch let error as AgentInstallManifestLoadError {
            let message =
                switch error {
                case .unreadable:
                    String(
                        localized: "The global integration install record could not be read",
                        comment: "Unreadable CLI agent plugin install manifest action error"
                    )
                case .corrupt:
                    String(
                        localized: "The global integration install record is corrupt",
                        comment: "Corrupt CLI agent plugin install manifest action error"
                    )
                case .busy: Self.busyInstallMessage
                case .unavailable:
                    String(
                        localized: "The global integration install state is temporarily unavailable",
                        comment: "Unavailable CLI agent plugin install state action error"
                    )
                case .recoverableUnsupportedVersion(let version), .unsupportedVersion(let version):
                    String(
                        localized: "Install record format \(version) is not supported by this version of awesoMux",
                        comment: "Unsupported CLI agent plugin install manifest action error"
                    )
                }
            if case .busy = error { return busyInstallOutcome(isUpdate: isUpdate) }
            return AgentPluginActionOutcome(status: .needsRepair(message))
        } catch {
            return AgentPluginActionOutcome(
                status: .needsRepair("The global integration install state is unavailable: \(error.localizedDescription)")
            )
        }
    }

    // MARK: Confirmation

    func confirmation(
        for action: AgentPluginAction,
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) -> AgentPluginConfirmation {
        let executable = resolvedExecutable(provider: provider, setup: setup)
        // Derive the ref from the rendered manifest if present; otherwise fall
        // back to the bundled tree's manifest. Reading a manifest is not a
        // mutation — confirmation must not render or shell out.
        let ref =
            (try? marketplaceRef(provider: provider))
            ?? AgentPluginMarketplaceRef(marketplaceName: provider.fallbackMarketplaceName, pluginName: provider.fallbackPluginName)

        switch provider {
        case .claudeCode:
            let settingsHome = claudeConfigHome(setup: setup).path
            return AgentPluginConfirmation(
                action: action,
                title: claudeConfirmationTitle(action),
                executablePath: executable,
                configTargets: [settingsHome.appending("/settings.json")],
                commandLines: claudeCommandLines(action, ref: ref)
            )
        case .codex:
            let codexHome = codexHome(setup: setup).path
            let recordedRecord = installRecord(provider: .codex, setup: setup)
            let staleRecord: AgentPluginInstallRecord?
            switch action {
            case .enableOrInstall, .repair, .update:
                staleRecord = helperPathResolver().flatMap {
                    staleCachedInstallRecord(provider: .codex, record: recordedRecord, helperPath: $0.path)
                }
            case .disable, .uninstall:
                staleRecord = nil
            }
            let recordedSetup =
                recordedRecord.map {
                    AgentIntegrationSetup(
                        enabled: setup.enabled,
                        binaryPath: $0.binaryPath,
                        configHome: $0.configHome
                    )
                } ?? setup
            let recordedExecutable = resolvedExecutable(provider: .codex, setup: recordedSetup)
            var configTargets = [codexHome.appending("/config.toml")]
            if let staleRecord, staleRecord.configHome != codexHome {
                configTargets.insert(staleRecord.configHome.appending("/config.toml"), at: 0)
            }
            return AgentPluginConfirmation(
                action: action,
                title: codexConfirmationTitle(action),
                executablePath: executable,
                configTargets: configTargets,
                commandLines: codexCommandLines(
                    action,
                    ref: ref,
                    codexHome: codexHome,
                    staleRecord: staleRecord,
                    staleExecutable: recordedExecutable,
                    fallbackExecutable: executable
                )
            )
        case .grok:
            return AgentPluginConfirmation(
                action: action,
                title: grokConfirmationTitle(action),
                executablePath: executable,
                configTargets: [],
                commandLines: grokCommandLines(action, ref: ref)
            )
        case .antigravity:
            let home = antigravityHome(setup: setup).path
            return AgentPluginConfirmation(
                action: action,
                title: antigravityConfirmationTitle(action),
                executablePath: executable,
                configTargets: [home.appending("/config/config.json")],
                commandLines: antigravityCommandLines(action, ref: ref)
            )
        }
    }

    // MARK: - Shared helpers

    func resolvedExecutable(provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> String {
        let trimmed = setup.binaryPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return trimmed
        }
        return provider.defaultBinaryPath
    }

    /// Missing or stale digests need an update. An absent record alone
    /// gives no evidence of an installation.
    func outdatedSourceContentGuidance(provider: AgentPluginProvider, configHome: String) -> String? {
        guard let record = loadInstallManifestReadOnly().record(for: provider, configHome: configHome) else {
            return nil
        }
        guard
            let current = AgentPluginSourceFingerprint.digest(
                provider: provider,
                resourcesDirectoryURL: renderer.resourcesDirectoryURL,
                fileManager: renderer.fileManager
            )
        else {
            return nil
        }
        guard let recorded = record.sourceContentDigest else {
            return AgentPluginSourceFingerprint.legacyInstallMissingDigestGuidance
        }
        guard recorded != current else {
            return nil
        }
        return AgentPluginSourceFingerprint.outdatedInstallGuidance
    }

    /// The prior install record when the provider CLI's installed copy of the
    /// plugin is known-stale relative to a freshly rendered tree: the baked
    /// helper path moved (dev `dist/` → release app, or the app was relocated),
    /// or the bundled hook source changed since that install (a recorded digest
    /// that is `nil` or differs from the current bundled digest). The provider
    /// CLIs key their plugin caches on the manifest version, which awesoMux
    /// never changes, so a plain re-install "succeeds" without re-pulling the
    /// rendered content (INT-651) — the caller must uninstall the recorded
    /// plugin first to force a fresh copy. A current digest that cannot be
    /// computed never counts as drift: a fingerprint failure must not trigger a
    /// destructive uninstall.
    func staleCachedInstallRecord(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup,
        tree: AgentPluginRenderedTree
    ) -> AgentPluginInstallRecord? {
        staleCachedInstallRecord(
            provider: provider,
            record: installRecord(provider: provider, setup: setup),
            helperPath: tree.helperPath
        )
    }

    func staleCachedInstallRecord(
        provider: AgentPluginProvider,
        record: AgentPluginInstallRecord?,
        helperPath: String
    ) -> AgentPluginInstallRecord? {
        guard let record else {
            return nil
        }
        if record.helperPath != helperPath {
            return record
        }
        if let current = AgentPluginSourceFingerprint.digest(
            provider: provider,
            resourcesDirectoryURL: renderer.resourcesDirectoryURL,
            fileManager: renderer.fileManager
        ), record.sourceContentDigest != current {
            return record
        }
        return nil
    }

    /// Renders the tree (read-only into awesoMux's own support dir — not a
    /// provider mutation) and reads the marketplace ref out of it. Used by both
    /// status and the action ops.
    func renderedTree(
        provider: AgentPluginProvider,
        setup: AgentIntegrationSetup
    ) throws -> AgentPluginRenderedTree {
        guard let helper = helperPathResolver() else {
            throw AgentPluginRunnerError.helperPathUnavailable
        }
        return try renderer.render(provider: provider, setup: setup, helperPath: helper)
    }

    /// The marketplace ref from the bundled tree, with the rendered tree as a
    /// fallback when bundled resources are unavailable. The bundle is the source
    /// of truth across app upgrades: a rendered cache can still carry a retired
    /// plugin identity until the next install action replaces it.
    func marketplaceRef(provider: AgentPluginProvider) throws -> AgentPluginMarketplaceRef {
        let bundled = renderer.bundledTreeURL(provider: provider)
        if renderer.fileManager.fileExists(atPath: bundled.path) {
            do {
                return try AgentPluginMarketplaceRef.read(
                    fromRenderedTreeAt: bundled,
                    fileManager: renderer.fileManager
                )
            } catch {
                // Treat unreadable bundled resources like a miss and fall back
                // to the last rendered cache so existing installs remain manageable.
            }
        }
        let rendered = renderer.renderedTreeURL(provider: provider)
        return try AgentPluginMarketplaceRef.read(
            fromRenderedTreeAt: rendered,
            fileManager: renderer.fileManager
        )
    }

    func diagnostics(
        executable: String,
        args: [String],
        result: CommandResult,
        summary: String
    ) -> AgentPluginDiagnostics {
        AgentPluginDiagnostics(
            executablePath: executable,
            args: args,
            exitCode: result.exitCode,
            rawStdout: result.stdout,
            rawStderr: result.stderr,
            summary: summary,
            homeDirectory: homeDirectoryURL
        )
    }

    // MARK: - Shared CLI mutation runner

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
