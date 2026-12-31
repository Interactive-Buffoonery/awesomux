import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

@MainActor
@Observable
final class SetupWizardAgentsModel {
    private struct InstallError {
        let setup: AgentIntegrationSetup
        let message: String
    }

    @ObservationIgnored private let store: AppSettingsStore
    @ObservationIgnored private let integrationViewModel = AgentIntegrationSettingsViewModel()
    private let pluginViewModel = AgentPluginSettingsViewModel()
    private let cardModel = AgentIntegrationSettingsCardModel(
        viewModel: AgentIntegrationSettingsViewModel(),
        probeServices: { _ in AgentIntegrationProbeService() })
    private struct PluginTask {
        let id: UUID
        let task: Task<Void, Never>
        let isProbe: Bool
    }

    private var pluginTasks: [AgentPluginProvider: PluginTask] = [:]
    /// Kept apart from the probe status: the entry probe clears the view
    /// model's failure, which would hide an install that failed after dismiss.
    private var installErrors: [AgentIntegrationDisplayProvider: InstallError] = [:]
    @ObservationIgnored private var isShowingAgents = false

    init(store: AppSettingsStore) {
        self.store = store
    }

    private static func keyPath(
        _ display: AgentIntegrationDisplayProvider
    ) -> WritableKeyPath<AgentIntegrationsConfig, AgentIntegrationSetup> {
        switch display {
        case .claudeCode: \.claudeCode
        case .codex: \.codex
        case .openCode: \.openCode
        case .piAgent: \.piAgent
        case .grok: \.grok
        case .antigravity: \.antigravity
        }
    }

    func setup(for display: AgentIntegrationDisplayProvider) -> AgentIntegrationSetup {
        store.agentIntegrations.value[keyPath: Self.keyPath(display)]
    }

    func installError(for display: AgentIntegrationDisplayProvider, setup: AgentIntegrationSetup) -> String? {
        guard let error = installErrors[display], error.setup == setup else { return nil }
        return error.message
    }

    func setEnabled(_ enabled: Bool, for display: AgentIntegrationDisplayProvider) {
        if let provider = display.pluginProvider, isPluginTaskRunning(provider) { return }
        var setup = setup(for: display)
        setup.enabled = enabled
        let committed = integrationViewModel.normalizedSetup(setup)
        store.agentIntegrations.update { $0[keyPath: Self.keyPath(display)] = committed }
        if let provider = display.pluginProvider {
            reconcilePluginSetup(provider)
        } else if let provider = display.installable {
            installErrors[display] = nil
            cardModel.refresh(provider: provider, setup: committed)
        }
    }

    // MARK: CLI plugins

    func isPluginTaskRunning(_ provider: AgentPluginProvider) -> Bool {
        pluginTasks[provider] != nil
    }

    private func target(_ provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> AgentPluginTarget {
        // Primary config folder only; extra folders stay in Agents settings.
        pluginViewModel.targets(provider: provider, setup: setup)[0]
    }

    func pluginState(_ provider: AgentPluginProvider) -> AgentPluginCardState {
        let setup = setup(for: AgentIntegrationDisplayProvider(provider))
        return pluginViewModel.cardState(target: target(provider, setup: setup), setup: setup)
    }

    func confirmation(_ provider: AgentPluginProvider, setup: AgentIntegrationSetup) -> AgentPluginConfirmation {
        pluginViewModel.confirmation(
            for: .enableOrInstall, target: target(provider, setup: setup), setup: setup)
    }

    func installPlugin(_ provider: AgentPluginProvider, confirmedSetup: AgentIntegrationSetup) {
        let display = AgentIntegrationDisplayProvider(provider)
        guard !isPluginTaskRunning(provider), confirmedSetup == setup(for: display) else { return }
        installErrors[display] = nil
        runPluginTask(provider, isProbe: false) { [weak self] model, target, setup in
            let outcome = await model.perform(action: .enableOrInstall, target: target, setup: setup)
            if let message = outcome.flatMap(Self.installFailure) {
                self?.installErrors[display] = InstallError(setup: setup, message: message)
            }
        }
    }

    /// Taken from the outcome, not the card: a failure without diagnostics
    /// (install-state lock contention) has no failure summary, and the next
    /// probe replaces its status.
    private static func installFailure(_ outcome: AgentPluginActionOutcome) -> String? {
        switch outcome.status {
        case .needsRepair, .unsupported: outcome.status.detail
        default: AgentPluginSettingsViewModel.failureSummary(outcome)
        }
    }

    private func probe(_ provider: AgentPluginProvider) {
        let display = AgentIntegrationDisplayProvider(provider)
        runPluginTask(provider, isProbe: true) { [weak self] model, target, setup in
            await model.refreshStatus(target: target, setup: setup)
            // Only a healthy plugin makes an older failure stale; present but
            // disabled or needing repair still needs the retry.
            if model.reports[target]?.status == .enabled, self?.installErrors[display]?.setup == setup {
                self?.installErrors[display] = nil
            }
        }
    }

    private func reconcilePluginSetup(_ provider: AgentPluginProvider) {
        guard !isPluginTaskRunning(provider) else { return }
        let display = AgentIntegrationDisplayProvider(provider)
        pluginViewModel.clearCachedState(for: provider)
        installErrors[display] = nil
        // Enabling is consent for read-only probes.
        if isShowingAgents, setup(for: display).enabled {
            probe(provider)
        }
    }

    private func runPluginTask(
        _ provider: AgentPluginProvider,
        isProbe: Bool,
        operation:
            @escaping @MainActor (AgentPluginSettingsViewModel, AgentPluginTarget, AgentIntegrationSetup) async
            -> Void
    ) {
        guard pluginTasks[provider] == nil else { return }
        let display = AgentIntegrationDisplayProvider(provider)
        let setup = setup(for: display)
        let target = target(provider, setup: setup)
        let model = pluginViewModel
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await operation(model, target, setup)
            guard let self else { return }
            if pluginTasks[provider]?.id == id {
                pluginTasks[provider] = nil
            }
            if setup != self.setup(for: display) {
                // A settings edit during this task deferred its refresh until now.
                reconcilePluginSetup(provider)
            } else if isProbe, Task.isCancelled, isShowingAgents {
                // A probe started while this one was draining may have skipped a busy target.
                probe(provider)
            }
        }
        pluginTasks[provider] = PluginTask(id: id, task: task, isProbe: isProbe)
    }

    // MARK: File-drop integrations

    func installableState(_ provider: AgentIntegrationInstallProvider) -> AgentIntegrationSettingsCardState {
        cardModel.state(for: provider, setup: setup(for: AgentIntegrationDisplayProvider(provider)))
    }

    func install(_ provider: AgentIntegrationInstallProvider) {
        let display = AgentIntegrationDisplayProvider(provider)
        let setup = setup(for: display)
        do {
            _ = try integrationViewModel.install(provider: provider, setup: setup)
            installErrors[display] = nil
        } catch {
            installErrors[display] = InstallError(setup: setup, message: integrationViewModel.errorMessage(for: error))
        }
        cardModel.refreshAfterMutation(provider: provider, setup: setup)
    }

    // MARK: Lifecycle

    func reconcileSetups(from previous: AgentIntegrationsConfig, to current: AgentIntegrationsConfig) {
        guard isShowingAgents else { return }
        for display in AgentIntegrationDisplayProvider.allCases {
            let keyPath = Self.keyPath(display)
            let setup = current[keyPath: keyPath]
            guard setup != previous[keyPath: keyPath] else { continue }
            if let provider = display.pluginProvider {
                reconcilePluginSetup(provider)
            } else if let provider = display.installable {
                installErrors[display] = nil
                cardModel.refresh(provider: provider, setup: setup)
            }
        }
    }

    /// Forced: an unchanged setup says nothing about unchanged files.
    func refreshAll() {
        isShowingAgents = true
        for provider in AgentPluginProvider.allCases where setup(for: AgentIntegrationDisplayProvider(provider)).enabled {
            probe(provider)
        }
        let setups = AgentIntegrationInstallProvider.allCases.reduce(into: [:]) { result, provider in
            result[provider] = setup(for: AgentIntegrationDisplayProvider(provider))
        }
        cardModel.refreshAll(setupsByProvider: setups, forcing: true)
    }

    /// Probes only. An install's CLI runs to completion anyway, so it keeps
    /// running and publishes its result for the next time Agents is shown.
    func cancelPendingWork() {
        isShowingAgents = false
        for (provider, entry) in pluginTasks where entry.isProbe {
            entry.task.cancel()
            pluginTasks[provider] = nil
        }
        cardModel.cancelPendingWork()
    }
}
