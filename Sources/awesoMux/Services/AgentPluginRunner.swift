import AwesoMuxConfig
import Foundation
import os

// MARK: - AgentPluginRunner

/// Status probes may read provider state and compare bundled hooks in
/// memory. Only explicit user actions may change provider state (ADR-0012).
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
}
