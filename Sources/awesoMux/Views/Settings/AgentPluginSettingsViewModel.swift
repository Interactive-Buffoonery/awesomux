import AwesoMuxConfig
import Foundation
import SwiftUI

extension AgentIntegrationsConfig {
    func pluginSetup(for provider: AgentPluginProvider) -> AgentIntegrationSetup {
        switch provider {
        case .claudeCode: claudeCode
        case .codex: codex
        case .grok: grok
        case .antigravity: antigravity
        }
    }
}

struct AgentPluginUpdateChecks: ViewModifier {
    @Environment(AppSettingsStore.self) private var settings
    @Environment(AgentPluginSettingsViewModel.self) private var model

    private struct FileCheck: Equatable {
        var integrations: AgentIntegrationsConfig?
        var revision: Int
    }

    func body(content: Content) -> some View {
        let integrations = settings.isDiskConfigInvalid ? nil : settings.agentIntegrations.value
        let fileCheck = FileCheck(integrations: integrations, revision: model.manualFileUpdateRevision)
        content
            .onChange(of: integrations) { old, new in
                for provider in AgentPluginProvider.allCases where old?.pluginSetup(for: provider) != new?.pluginSetup(for: provider) {
                    // A Settings action may already be probing the setup it just saved.
                    if let setup = new?.pluginSetup(for: provider), setup.enabled, model.settingsTasks[provider]?.setup == setup {
                        model.clearCachedState(for: provider, keeping: Set(model.targets(provider: provider, setup: setup)))
                        continue
                    }
                    model.clearCachedState(for: provider)
                }
            }
            .task(id: fileCheck) { await checkFileUpdate(.openCode, integrations: integrations) }
            .task(id: fileCheck) { await checkFileUpdate(.pi, integrations: integrations) }
            .task(id: integrations) {
                guard let integrations else { return }
                await model.checkForUpdates(integrations: integrations) {
                    [settings] in
                    !settings.isDiskConfigInvalid && settings.agentIntegrations.value == integrations
                }
            }
    }

    private func checkFileUpdate(_ provider: AgentIntegrationInstallProvider, integrations: AgentIntegrationsConfig?) async {
        guard let integrations else {
            model.fileUpdates.remove(provider)
            return
        }
        await model.checkFileUpdate(provider: provider, integrations: integrations) {
            !settings.isDiskConfigInvalid && settings.agentIntegrations.value == integrations
        }
    }
}

// MARK: - AgentPluginOpKind

/// Which kind of async op is in flight for a provider. A probe is read-only and
/// cancellation-safe; a mutation is not (the CLI op runs to completion regardless,
/// so cancelling only discards its result). The card uses this to gate Cancel.
enum AgentPluginOpKind: Sendable {
    case probe
    case backgroundProbe
    case mutation
}

// MARK: - AgentPluginTarget

/// One provider config folder. `configHome` is the value passed to the runner
/// as the setup's config home; `nil` means the provider default.
struct AgentPluginTarget: Hashable, Sendable {
    var provider: AgentPluginProvider
    var configHome: String?
}

// MARK: - AgentPluginCardState

/// View-facing snapshot of a CLI-driven provider card. Pure `Sendable` data so it
/// can be derived off the `@MainActor` and published back. The runner and its
/// `CommandRunner`/app-server types never leak into the view.
struct AgentPluginCardState: Equatable, Sendable {
    var target: AgentPluginTarget
    var provider: AgentPluginProvider { target.provider }
    /// The resolved folder this state describes.
    var folderPath: String
    /// True for a folder added from the card, which the card can drop again.
    var canForget: Bool
    var title: String
    var subtitle: String
    var binaryPlaceholder: String
    var configHomePlaceholder: String
    var configHomeLabel: String
    var status: AgentPluginStatus
    /// The rendered plugin marketplace source on disk, when one exists.
    var renderedSourcePath: String?
    /// The resolved `awesoMuxAgentHook` path baked into the hook config.
    var helperPath: String?
    /// Set when the helper lives under a `dist/` dev build; the card warns that a
    /// release build is needed for a durable install (ADR-0012 decision 3).
    var distWarning: String?
    /// Non-blocking advisory from the latest probe (e.g. an unreadable install
    /// record), rendered as a caution banner like `distWarning`.
    var note: String?
    /// Transient post-mutation guidance (reload/review), shown once after an action.
    var guidance: String?
    /// Concise failure summary, with `diagnostics` carrying the expandable detail.
    var failureSummary: String?
    var diagnostics: AgentPluginDiagnostics?
    /// True while any op for this provider is in flight; the card disables its
    /// actions. Mutations share one install lock, so none starts while a probe
    /// or another mutation of the same provider runs.
    var isBusy: Bool
    /// The kind of op currently in flight, if any. Drives the Cancel affordance:
    /// only a probe is safe to cancel (its transport closes cleanly), so Cancel is
    /// offered for `.probe` and never for `.mutation` (the CLI mutation is not
    /// cancellation-aware — killing it orphans the process, §performPluginAction).
    var inflightOp: AgentPluginOpKind?
    /// True while the card should read as neutral "Checking" rather than a real
    /// status: the provider is enabled and no report has landed for this folder.
    /// Keyed off the report, not the scheduler, so a folder still queued behind the
    /// two-wide sweep, or skipped when the sweep was cancelled, reads as Checking
    /// with its actions withheld instead of a guessed `.notInstalled`.
    var isCheckingInitialStatus: Bool
    /// True when a probe is in flight and can be cancelled from the card.
    var canCancel: Bool { inflightOp == .probe }
    /// View-ready status label, which may differ from the underlying status
    /// label while the first status check is running.
    var statusLabel: String

    /// The status detail, empty while unresolved so no surface speaks the
    /// `.notInstalled` fallback's install guidance under a Checking label.
    var statusDetail: String { isCheckingInitialStatus ? "" : status.detail }

    var needsAttention: Bool {
        if distWarning != nil || note != nil || guidance != nil || failureSummary != nil || diagnostics != nil {
            return true
        }
        switch status {
        case .needsReview, .updateAvailable, .needsRepair, .unsupported: return true
        default: return false
        }
    }

    private var canMutate: Bool { !isBusy && !isCheckingInitialStatus }
    var allowsEnable: Bool { status.allowsEnable && canMutate }
    var canUpdateDirectly: Bool
    var allowsUpdate: Bool { status.hasUpdate && canMutate }
    var allowsRepair: Bool { status.allowsRepair && canMutate }
    var allowsDisable: Bool { status.allowsDisable && canMutate }
    var allowsUninstall: Bool { status.allowsUninstall && canMutate }
}

// MARK: - AgentPluginSettingsViewModel

@Observable
@MainActor
final class AgentPluginSettingsViewModel {
    private let runner: AgentPluginRunner
    private let helperPathResolver: () -> AgentHookHelperPath?
    private let renderedSourcePathProvider: (AgentPluginProvider) -> String?

    /// Latest status per folder. `nil` until the first probe completes.
    private(set) var reports: [AgentPluginTarget: AgentPluginStatusReport] = [:]
    /// Folders with a read-only probe in flight. Probes of different folders may
    /// overlap; a second probe of the same folder is refused.
    private(set) var probing: Set<AgentPluginTarget> = []
    /// Providers with a mutation in flight. Mutations share one install lock, so
    /// one runs at a time per provider and never alongside that provider's probes.
    private(set) var mutating: Set<AgentPluginProvider> = []
    struct SettingsTask {
        let id: UUID
        let setup: AgentIntegrationSetup
        let task: Task<Void, Never>
    }
    @ObservationIgnored var settingsTasks: [AgentPluginProvider: SettingsTask] = [:]
    @ObservationIgnored private var revisions: [AgentPluginProvider: UInt] = [:]
    @ObservationIgnored private var waitingForIdle: [AgentPluginProvider: [CheckedContinuation<Void, Never>]] = [:]
    /// The op kind in flight per folder, set on entry and cleared alongside
    /// `probing`/`mutating`. Absent ⇒ idle. Gates the card's Cancel affordance.
    private(set) var inflightOp: [AgentPluginTarget: AgentPluginOpKind] = [:]
    /// Transient guidance/failure surfaced by the last action, cleared on the next.
    private(set) var actionGuidance: [AgentPluginTarget: String] = [:]
    private(set) var actionFailures: [AgentPluginTarget: AgentPluginActionOutcome] = [:]
    // Key absent ⇒ no rendered source path for that provider. Storing `String`
    // (not `String?`) avoids a double-optional every reader would have to flatten;
    // assigning the provider's `String?` to the subscript sets-or-removes the key.
    private(set) var renderedSourcePaths: [AgentPluginProvider: String] = [:]

    #if DEBUG
        /// Providers with an injected sample diagnostics payload (see the DEBUG-only
        /// extension). Compiled out of release builds.
        private var debugSampleProviders: Set<AgentPluginProvider> = []
    #endif

    init(
        runner: AgentPluginRunner = ProcessAgentPluginRunner(),
        helperPathResolver: @escaping () -> AgentHookHelperPath? = { AgentHookHelperPath.resolve() },
        renderedSourcePathProvider: @escaping (AgentPluginProvider) -> String? = { provider in
            let renderer = AgentPluginTemplateRenderer()
            let url = renderer.renderedTreeURL(provider: provider)
            return renderer.fileManager.fileExists(atPath: url.path) ? url.path : nil
        }
    ) {
        self.runner = runner
        self.helperPathResolver = helperPathResolver
        self.renderedSourcePathProvider = renderedSourcePathProvider
        for provider in AgentPluginProvider.allCases {
            renderedSourcePaths[provider] = renderedSourcePathProvider(provider)
        }
    }

    /// Clears cached probe/action state so the card does not show a stale status
    /// after an external config change.
    func clearCachedState(for provider: AgentPluginProvider, keeping active: Set<AgentPluginTarget> = []) {
        if active.isEmpty {
            revisions[provider, default: 0] &+= 1
            // Queued folders haven't captured a revision yet. Stop the
            // whole sweep, but let an active install finish.
            if !mutating.contains(provider) { settingsTasks[provider]?.task.cancel() }
        }
        func keep(_ target: AgentPluginTarget) -> Bool {
            target.provider != provider || active.contains(target)
        }
        reports = reports.filter { keep($0.key) }
        actionFailures = actionFailures.filter { keep($0.key) }
        actionGuidance = actionGuidance.filter { keep($0.key) }
        renderedSourcePaths[provider] = renderedSourcePathProvider(provider)
    }

    // MARK: Folders

    /// The config field's folder first, then added folders, then the provider
    /// default, then folders that only an install record knows about,
    /// deduplicated by resolved path. The default stays listed when the config
    /// field points elsewhere so an install made there remains manageable.
    func targets(provider: AgentPluginProvider, setup: AgentIntegrationSetup, configuredOnly: Bool = false) -> [AgentPluginTarget] {
        var homes = [setup.configHome] + (setup.additionalConfigHomes ?? []).map(Optional.some)
        if !configuredOnly {
            homes.append(nil)
            homes += runner.recordedConfigHomes(provider: provider).map(Optional.some)
        }
        var seen: Set<String> = []
        return homes.compactMap { home in
            let target = AgentPluginTarget(provider: provider, configHome: home)
            let resolved = resolvedFolderPath(target, setup: setup)
            return seen.insert(resolved).inserted ? target : nil
        }
    }

    func setup(for target: AgentPluginTarget, from setup: AgentIntegrationSetup) -> AgentIntegrationSetup {
        var folderSetup = setup
        folderSetup.configHome = target.configHome
        return folderSetup
    }

    func resolvedFolderPath(_ target: AgentPluginTarget, setup: AgentIntegrationSetup) -> String {
        URL(fileURLWithPath: folderPath(target, setup: setup)).resolvingSymlinksInPath().path
    }

    private func folderPath(_ target: AgentPluginTarget, setup: AgentIntegrationSetup) -> String {
        URL(fileURLWithPath: runner.pluginConfigHome(provider: target.provider, setup: self.setup(for: target, from: setup)))
            .standardizedFileURL.path
    }

    /// "Installed in N of M folders", or `nil` with a single folder, where the
    /// folder's own status already says it. The count is only given once every
    /// folder has reported whether the plugin is there.
    func installSummary(provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> String? {
        let targets = targets(provider: provider, setup: setup)
        guard setup.enabled, targets.count > 1 else { return nil }
        let presences = targets.map { reports[$0]?.presence }
        let isChecking = mutating.contains(provider) || targets.contains { probing.contains($0) }
        if isChecking || presences.contains(where: { $0 == nil }) {
            return String(localized: "Checking folders", comment: "Agent plugin card summary while folder status checks run")
        }
        if presences.contains(.unknown) {
            return String(
                localized: "Some folders could not be checked",
                comment: "Agent plugin card summary when a folder status check failed"
            )
        }
        let installed = presences.filter { $0 == .present }.count
        return LocalizedPluralStrings.agentPluginInstalledFolders(installed: installed, total: targets.count)
    }

    // MARK: Card state

    func cardState(target: AgentPluginTarget, setup: AgentIntegrationSetup) -> AgentPluginCardState {
        let provider = target.provider
        let helper = helperPathResolver()
        let report = reports[target]
        let status =
            setup.enabled
            ? (report?.status ?? .notInstalled)
            : .notConfigured
        // Neutral "Checking" until this folder's first report lands, whether its
        // probe is running, queued, cancelled, or skipped; the next probe resolves it.
        let isCheckingInitialStatus = setup.enabled && report == nil

        return AgentPluginCardState(
            target: target,
            folderPath: folderPath(target, setup: setup),
            canForget: target.configHome.map { setup.additionalConfigHomes?.contains($0) == true } ?? false,
            title: provider.displayName,
            subtitle: provider.subtitle,
            binaryPlaceholder: provider.defaultBinaryPath,
            configHomePlaceholder: provider.defaultConfigHomePlaceholder,
            configHomeLabel: provider.configHomeLabel,
            status: status,
            renderedSourcePath: renderedSourcePaths[provider],
            helperPath: helper?.path,
            distWarning: setup.enabled && (helper?.isDevelopmentBundle ?? false)
                ? "This is a dist/ development build. The status hook breaks if that build folder is removed; use a release build for a durable install."
                : nil,
            note: setup.enabled ? report?.note : nil,
            guidance: actionGuidance[target],
            failureSummary: failureSummary(target: target, status: status),
            diagnostics: diagnostics(target: target),
            isBusy: isBusy(provider),
            inflightOp: inflightOp[target],
            isCheckingInitialStatus: isCheckingInitialStatus,
            statusLabel: isCheckingInitialStatus ? "Checking" : status.label,
            canUpdateDirectly: report?.canUpdateDirectly == true && target.configHome == setup.configHome
        )
    }

    /// Diagnostics come from a failed action first, then a failed probe — a
    /// non-zero `claude plugin list` attaches diagnostics to the status report,
    /// and the card must surface that stderr just as it does for a failed action.
    private func diagnostics(target: AgentPluginTarget) -> AgentPluginDiagnostics? {
        actionFailure(target)?.diagnostics ?? reports[target]?.diagnostics
    }

    private func actionFailure(_ target: AgentPluginTarget) -> AgentPluginActionOutcome? {
        #if DEBUG
            if debugSampleProviders.contains(target.provider) {
                return Self.sampleOutcome
            }
        #endif
        return actionFailures[target]
    }

    /// A failure summary is shown when either an action or a probe carried
    /// diagnostics. For a probe, the failing status' detail is the summary.
    private func failureSummary(target: AgentPluginTarget, status: AgentPluginStatus) -> String? {
        if let actionSummary = actionFailure(target).flatMap(Self.failureSummary) {
            return actionSummary
        }
        if reports[target]?.diagnostics != nil {
            return status.detail
        }
        return nil
    }

    var fileUpdates: Set<AgentIntegrationInstallProvider> = []
    var manualFileUpdateRevision = 0
    private(set) var automaticFileUpdateRevisions: [AgentIntegrationInstallProvider: Int] = [:]
}

extension AgentPluginSettingsViewModel {

    // MARK: Confirmation

    func confirmation(
        for action: AgentPluginAction,
        target: AgentPluginTarget,
        setup: AgentIntegrationSetup
    ) -> AgentPluginConfirmation {
        runner.confirmation(for: action, provider: target.provider, setup: self.setup(for: target, from: setup))
    }

    func checkFileUpdate(
        provider: AgentIntegrationInstallProvider, integrations: AgentIntegrationsConfig, stillCurrent: @MainActor @Sendable () -> Bool
    ) async {
        let setup = provider == .pi ? integrations.pi : integrations.openCode
        guard setup.enabled else {
            fileUpdates.remove(provider)
            return
        }
        let service = AgentIntegrationProbeService()
        let probe = await service.probe(provider: provider, setup: setup)
        guard !Task.isCancelled, stillCurrent() else { return }
        guard probe.updateState == .available, probe.binaryValidation.blockingMessage == nil,
            probe.configHomeValidation.blockingMessage == nil
        else {
            fileUpdates.remove(provider)
            return
        }
        if integrations.automaticallyUpdatePlugins, await service.updateIfAvailable(provider: provider, setup: setup) {
            fileUpdates.remove(provider)
            automaticFileUpdateRevisions[provider, default: 0] += 1
            return
        }
        guard !Task.isCancelled, stillCurrent() else { return }
        fileUpdates.insert(provider)
    }

    var hasAvailableUpdate: Bool {
        !fileUpdates.isEmpty || reports.values.contains { $0.status.hasUpdate }
    }

    /// Limit background work to enabled providers with an install record.
    /// Settings also probes new and unrecorded folders on explicit visits.
    func checkForUpdates(
        integrations: AgentIntegrationsConfig,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async {
        for provider in AgentPluginProvider.allCases {
            let setup = integrations.pluginSetup(for: provider)
            guard setup.enabled else { continue }
            for target in targets(provider: provider, setup: setup, configuredOnly: true) {
                await waitForIdle(provider)
                guard !Task.isCancelled, stillCurrent() else { return }
                guard runner.canCheckForUpdates(provider: provider, setup: self.setup(for: target, from: setup)) else { continue }
                await refreshStatus(target: target, setup: setup, background: true)
                guard integrations.automaticallyUpdatePlugins, !Task.isCancelled, stillCurrent(),
                    target.configHome == setup.configHome,
                    reports[target]?.canUpdateDirectly == true
                else { continue }
                await waitForIdle(provider)
                guard !Task.isCancelled, stillCurrent() else { return }
                await perform(action: .update(verifiedOnly: true), target: target, setup: setup, stillCurrent: stillCurrent)
            }
        }
    }

    private func isBusy(_ provider: AgentPluginProvider) -> Bool {
        mutating.contains(provider) || probing.contains { $0.provider == provider }
    }

    // A launch check and a visit to Settings can overlap. Let the check
    // finish after the active operation, especially when opting in mid-probe.
    private func waitForIdle(_ provider: AgentPluginProvider) async {
        while !Task.isCancelled {
            if let request = settingsTasks[provider] {
                await request.task.value
            } else if isBusy(provider) {
                await withCheckedContinuation { waitingForIdle[provider, default: []].append($0) }
            } else {
                return
            }
        }
    }

    private func resumeChecksIfIdle(_ provider: AgentPluginProvider) {
        guard !isBusy(provider) else { return }
        waitingForIdle.removeValue(forKey: provider)?.forEach { $0.resume() }
    }

    // MARK: Async ops

    /// Read-only probe; safe to run automatically on enable (consent boundary).
    func refreshStatus(target: AgentPluginTarget, setup: AgentIntegrationSetup, background: Bool = false) async {
        guard !Task.isCancelled else { return }
        let provider = target.provider
        let setup = self.setup(for: target, from: setup)
        guard setup.enabled else {
            reports[target] = nil
            actionFailures[target] = nil
            actionGuidance[target] = nil
            renderedSourcePaths[provider] = renderedSourcePathProvider(provider)
            probing.remove(target)
            inflightOp[target] = nil
            return
        }
        guard !mutating.contains(provider), !probing.contains(target) else { return }
        probing.insert(target)
        inflightOp[target] = background ? .backgroundProbe : .probe
        defer {
            probing.remove(target)
            inflightOp[target] = nil
            resumeChecksIfIdle(provider)
        }

        renderedSourcePaths[provider] = renderedSourcePathProvider(provider)
        await readStatus(target: target, setup: setup, background: background)
    }

    private func readStatus(target: AgentPluginTarget, setup: AgentIntegrationSetup, background: Bool) async {
        let provider = target.provider
        let revision = revisions[provider]
        let report = await runner.status(provider: provider, setup: setup)
        // A cancelled probe leaves no report, so the card keeps showing Checking
        // (not a wrong terminal state) until a later probe resolves it.
        guard !Task.isCancelled, revision == revisions[provider] else { return }
        // Keep reload instructions after a successful action. A previous
        // update offer can only have transient retry guidance.
        if !background || report.status != .enabled || reports[target]?.status != .enabled {
            actionGuidance[target] = nil
        }
        reports[target] = report
        actionFailures[target] = nil
    }

    /// Returns the outcome, or nil when the action did not run or was cancelled.
    @discardableResult
    func perform(
        action: AgentPluginAction,
        target: AgentPluginTarget,
        setup providerSetup: AgentIntegrationSetup,
        stillCurrent: @MainActor @Sendable () -> Bool = { true }
    ) async -> AgentPluginActionOutcome? {
        let provider = target.provider
        let setup = self.setup(for: target, from: providerSetup)
        // Every action is chosen from an observed status; an unresolved folder
        // (queued, cancelled, or reset) must be checked first.
        guard setup.enabled, reports[target] != nil else { return nil }
        guard !isBusy(provider) else { return nil }
        let revision = revisions[provider]
        mutating.insert(provider)
        inflightOp[target] = .mutation
        actionFailures[target] = nil
        actionGuidance[target] = nil
        defer {
            mutating.remove(provider)
            inflightOp[target] = nil
            resumeChecksIfIdle(provider)
        }
        renderedSourcePaths[provider] = renderedSourcePathProvider(provider)

        let outcome: AgentPluginActionOutcome
        switch action {
        case .enableOrInstall:
            outcome = await runner.enableOrInstall(provider: provider, setup: setup)
        case .repair:
            outcome = await runner.repair(provider: provider, setup: setup)
        case .update(let verifiedOnly):
            guard reports[target]?.status.hasUpdate == true else { return nil }
            outcome = await runner.update(provider: provider, setup: setup, verifiedOnly: verifiedOnly, stillCurrent: stillCurrent)
        case .disable:
            outcome = await runner.disable(provider: provider, setup: setup)
        case .uninstall:
            outcome = await runner.uninstall(provider: provider, setup: setup)
        }

        guard !Task.isCancelled, revision == revisions[provider] else { return nil }
        renderedSourcePaths[provider] = renderedSourcePathProvider(provider)
        // Lock contention can leave the same update available for retry.
        if outcome.status.hasUpdate, let guidance = outcome.guidance {
            actionGuidance[target] = guidance
            return outcome
        }
        // A failed replacement may leave the original plugin intact. Check
        // again before deciding whether a retry needs provider approval.
        if action == .update(verifiedOnly: true), outcome.status.hasUpdate {
            await readStatus(target: target, setup: setup, background: false)
            guard !Task.isCancelled, revision == revisions[provider] else { return nil }
            if reports[target]?.status.hasUpdate == true {
                actionGuidance[target] = outcome.status.detail
            }
            return outcome
        }
        reports[target] = AgentPluginStatusReport(status: outcome.status, diagnostics: outcome.diagnostics)
        if outcome.diagnostics != nil {
            actionFailures[target] = outcome
        } else if let guidance = outcome.guidance {
            actionGuidance[target] = guidance
        }
        // A reviewed install can replace files that another Claude home
        // also loads. Recheck its offer while we still own the mutation.
        if provider == .claudeCode, action == .update(verifiedOnly: false), outcome.status == .enabled {
            for sibling in targets(provider: provider, setup: providerSetup)
            where sibling != target && reports[sibling]?.status.hasUpdate == true {
                guard !Task.isCancelled, revision == revisions[provider], stillCurrent() else { break }
                await readStatus(target: sibling, setup: self.setup(for: sibling, from: providerSetup), background: true)
            }
        }
        return outcome
    }

    // MARK: Helpers

    static func failureSummary(_ outcome: AgentPluginActionOutcome) -> String? {
        guard outcome.diagnostics != nil else { return nil }
        return outcome.status.detail
    }
}

#if DEBUG
    extension AgentPluginSettingsViewModel {
        /// DEBUG-only affordance to render the real diagnostics disclosure with a
        /// representative payload during development. Injects at the
        /// action-failure level `diagnostics(target:)` already reads, so
        /// the production `diagnosticsDisclosure` render path is exercised unchanged.
        /// Compiled out of release builds — regular users never see it (ADR-0012).
        func isSampleDiagnosticsInjected(for provider: AgentPluginProvider) -> Bool {
            debugSampleProviders.contains(provider)
        }

        func toggleSampleDiagnostics(for provider: AgentPluginProvider) {
            if debugSampleProviders.remove(provider) == nil {
                debugSampleProviders.insert(provider)
            }
        }

        fileprivate static var sampleOutcome: AgentPluginActionOutcome {
            AgentPluginActionOutcome(
                status: .needsRepair("Sample diagnostics (debug injection)"),
                guidance: nil,
                diagnostics: sampleDiagnostics
            )
        }

        /// A `$HOME`-prefixed path and 60-line stderr so the rendered disclosure shows
        /// the `~` redaction and the `[truncated]` marker (stderr cap is 40 lines).
        private static var sampleDiagnostics: AgentPluginDiagnostics {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return AgentPluginDiagnostics(
                executablePath: "\(home)/.local/bin/claude",
                args: ["plugin", "list", "--json"],
                exitCode: 3,
                rawStdout: "[]",
                rawStderr: (1...60)
                    .map { "line \($0): could not read plugin manifest at \(home)/.claude" }
                    .joined(separator: "\n"),
                summary: "claude plugin list --json exited 3"
            )
        }
    }
#endif
