import AwesoMuxConfig
import Foundation
import SwiftUI

// MARK: - AgentPluginSettingsViewModel

@Observable
@MainActor
final class AgentPluginSettingsViewModel {
    let runner: AgentPluginRunner
    let helperPathResolver: () -> AgentHookHelperPath?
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
        var debugSampleProviders: Set<AgentPluginProvider> = []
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
        let setup = provider == .piAgent ? integrations.piAgent : integrations.openCode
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

    func isBusy(_ provider: AgentPluginProvider) -> Bool {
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

        guard let outcome = await run(action, target: target, setup: setup, stillCurrent: stillCurrent) else { return nil }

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
        record(outcome, for: target)
        // A reviewed install can replace files that another Claude home
        // also loads. Recheck its offer while we still own the mutation.
        if provider == .claudeCode, action == .update(verifiedOnly: false), outcome.status == .enabled {
            await refreshSiblings(of: target, setup: providerSetup, revision: revision, stillCurrent: stillCurrent)
        }
        return outcome
    }

    private func refreshSiblings(
        of target: AgentPluginTarget, setup providerSetup: AgentIntegrationSetup, revision: UInt?,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async {
        let provider = target.provider
        for sibling in targets(provider: provider, setup: providerSetup)
        where sibling != target && reports[sibling]?.status.hasUpdate == true {
            guard !Task.isCancelled, revision == revisions[provider], stillCurrent() else { break }
            await readStatus(target: sibling, setup: self.setup(for: sibling, from: providerSetup), background: true)
        }
    }

    private func run(
        _ action: AgentPluginAction, target: AgentPluginTarget, setup: AgentIntegrationSetup, stillCurrent: @MainActor @Sendable () -> Bool
    ) async -> AgentPluginActionOutcome? {
        let provider = target.provider
        switch action {
        case .enableOrInstall:
            return await runner.enableOrInstall(provider: provider, setup: setup)
        case .repair:
            return await runner.repair(provider: provider, setup: setup)
        case .update(let verifiedOnly):
            guard reports[target]?.status.hasUpdate == true else { return nil }
            return await runner.update(provider: provider, setup: setup, verifiedOnly: verifiedOnly, stillCurrent: stillCurrent)
        case .disable:
            return await runner.disable(provider: provider, setup: setup)
        case .uninstall:
            return await runner.uninstall(provider: provider, setup: setup)
        }
    }

    private func record(_ outcome: AgentPluginActionOutcome, for target: AgentPluginTarget) {
        reports[target] = AgentPluginStatusReport(status: outcome.status, diagnostics: outcome.diagnostics)
        if outcome.diagnostics != nil {
            actionFailures[target] = outcome
        } else if let guidance = outcome.guidance {
            actionGuidance[target] = guidance
        }
    }

    // MARK: Helpers

    static func failureSummary(_ outcome: AgentPluginActionOutcome) -> String? {
        guard outcome.diagnostics != nil else { return nil }
        return outcome.status.detail
    }
}
