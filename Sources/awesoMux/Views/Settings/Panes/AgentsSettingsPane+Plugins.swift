import AwesoMuxConfig
import DesignSystem
import SwiftUI

extension AgentsSettingsPane {

    // MARK: - CLI-driven (Claude Code / Codex / Grok) plumbing

    func pluginSetup(for provider: AgentPluginProvider) -> AgentIntegrationSetup {
        appSettingsStore.agentIntegrations.value.pluginSetup(for: provider)
    }

    func pluginDraftSetup(for provider: AgentPluginProvider) -> AgentIntegrationSetup {
        pluginDraftSetups[provider] ?? pluginSetup(for: provider)
    }

    func syncPluginDraftSetups(from integrations: AgentIntegrationsConfig) {
        pluginDraftSetups = [
            .claudeCode: integrations.claudeCode,
            .codex: integrations.codex,
            .grok: integrations.grok,
            .antigravity: integrations.antigravity,
        ]
    }

    /// Reconcile plugin card state when agent integrations change outside this pane
    /// (e.g. another settings surface or a config file edit). Clears stale status
    /// for disabled providers and re-probes enabled providers whose setup changed.
    func reconcilePluginStatus(
        from oldIntegrations: AgentIntegrationsConfig,
        to newIntegrations: AgentIntegrationsConfig
    ) {
        for provider in AgentPluginProvider.allCases {
            let oldSetup = oldIntegrations.pluginSetup(for: provider)
            let newSetup = newIntegrations.pluginSetup(for: provider)
            guard oldSetup != newSetup else { continue }

            if !newSetup.enabled {
                pluginViewModel.clearCachedState(for: provider)
                continue
            }

            guard pluginViewModel.settingsTasks[provider] == nil else { continue }
            pluginViewModel.clearCachedState(for: provider)
            probePluginFolders(provider)
        }
    }

    /// Probes a provider's folders two at a time, publishing each folder as it
    /// lands. Probes are read-only; mutations still wait for the whole sweep.
    private func probePluginFolders(_ provider: AgentPluginProvider) {
        let model = pluginViewModel
        startPluginTask(provider: provider) { setup in
            var pending = model.targets(provider: provider, setup: setup)[...]
            await withTaskGroup(of: Void.self) { group in
                func startNext() {
                    guard !Task.isCancelled, let target = pending.popFirst() else { return }
                    group.addTask { await model.refreshStatus(target: target, setup: setup) }
                }
                startNext()
                startNext()
                while await group.next() != nil {
                    startNext()
                }
            }
        }
    }

    func pluginDraftBinding(
        provider: AgentPluginProvider,
        keyPath: WritableKeyPath<AgentIntegrationSetup, String?>
    ) -> Binding<String> {
        Binding(
            get: { pluginDraftSetup(for: provider)[keyPath: keyPath] ?? "" },
            set: { value in
                // Path edits never persist before the opt-in toggle is on; the
                // field is disabled while off, and this guard is the backstop.
                guard pluginDraftSetup(for: provider).enabled else { return }
                var draft = pluginDraftSetup(for: provider)
                draft[keyPath: keyPath] = value
                pluginDraftSetups[provider] = draft
            }
        )
    }

    func pluginEnabledBinding(provider: AgentPluginProvider) -> Binding<Bool> {
        Binding(
            get: { pluginDraftSetup(for: provider).enabled },
            set: { enabled in
                guard pluginViewModel.settingsTasks[provider] == nil else { return }
                var draft = pluginDraftSetup(for: provider)
                draft.enabled = enabled
                pluginDraftSetups[provider] = draft
                commitPluginSetup(provider)
                // Enabling is consent for read-only probes (decision 1); disabling
                // stops them. Refresh status accordingly.
                probePluginFolders(provider)
            }
        )
    }

    func commitPluginSetup(_ provider: AgentPluginProvider) {
        let draft = pluginDraftSetup(for: provider)
        let normalized = AgentIntegrationSetup(
            enabled: draft.enabled,
            binaryPath: normalizedOptional(draft.binaryPath),
            configHome: normalizedOptional(draft.configHome),
            additionalConfigHomes: draft.additionalConfigHomes.flatMap { $0.isEmpty ? nil : $0 }
        )
        pluginDraftSetups[provider] = normalized

        guard normalized != pluginSetup(for: provider) else { return }

        appSettingsStore.agentIntegrations.update { integrations in
            switch provider {
            case .claudeCode:
                integrations.claudeCode = normalized
            case .codex:
                integrations.codex = normalized
            case .grok:
                integrations.grok = normalized
            case .antigravity:
                integrations.antigravity = normalized
            }
        }
    }

    /// Skip busy providers on appear and focus. `startPluginTask` cancels the
    /// provider's previous task, which could orphan a running mutation.
    func probeEnabledPluginProviders() {
        for provider in AgentPluginProvider.allCases where pluginViewModel.settingsTasks[provider] == nil {
            if pluginDraftSetup(for: provider).enabled {
                probePluginFolders(provider)
            }
        }
    }

    /// Manual "Check status" from the card. Same busy-skip as the auto-probe: a
    /// mutation in flight is never interrupted by a status refresh.
    func refreshPluginStatus(_ target: AgentPluginTarget) {
        guard pluginViewModel.settingsTasks[target.provider] == nil else { return }
        guard pluginDraftSetup(for: target.provider).enabled else { return }
        startPluginTask(provider: target.provider) { setup in
            await pluginViewModel.refreshStatus(target: target, setup: setup)
        }
    }

    func addPluginFolder(_ path: String, provider: AgentPluginProvider) {
        guard pluginViewModel.settingsTasks[provider] == nil else { return }
        var draft = pluginDraftSetup(for: provider)
        let target = AgentPluginTarget(provider: provider, configHome: path)
        let resolved = pluginViewModel.resolvedFolderPath(target, setup: draft)
        let alreadyListed = (draft.additionalConfigHomes ?? []).contains { home in
            pluginViewModel.resolvedFolderPath(
                AgentPluginTarget(provider: provider, configHome: home), setup: draft
            ) == resolved
        }
        if !alreadyListed {
            draft.additionalConfigHomes = (draft.additionalConfigHomes ?? []) + [path]
        }
        pluginDraftSetups[provider] = draft
        probePluginFolders(provider)
    }

    /// Drops a folder from the list only; an install there stays visible
    /// through its install record until it is removed.
    func forgetPluginFolder(_ target: AgentPluginTarget) {
        guard pluginViewModel.settingsTasks[target.provider] == nil else { return }
        var draft = pluginDraftSetup(for: target.provider)
        let resolved = pluginViewModel.resolvedFolderPath(target, setup: draft)
        draft.additionalConfigHomes = draft.additionalConfigHomes?.filter { home in
            pluginViewModel.resolvedFolderPath(
                AgentPluginTarget(provider: target.provider, configHome: home), setup: draft
            ) != resolved
        }
        pluginDraftSetups[target.provider] = draft
        commitPluginSetup(target.provider)
    }

    /// Cancel the in-flight task for a single provider. The card only exposes this
    /// while a probe is running (probes close their transport cleanly on cancel);
    /// a mutation offers no Cancel, so this never orphans a CLI write.
    func cancelPluginTask(_ provider: AgentPluginProvider) {
        pluginViewModel.settingsTasks.removeValue(forKey: provider)?.task.cancel()
    }

    func performPluginAction(_ action: AgentPluginAction, target: AgentPluginTarget) {
        let provider = target.provider
        // A mutation must run to completion: the CLI op is not cancellation-aware,
        // so cancel-and-restart would discard a finished install's result while it
        // keeps running. The view model already refuses overlapping work and the
        // action controls disable while busy; this guard makes that invariant local
        // to the trigger rather than relying on every control to gate on isBusy.
        guard pluginViewModel.settingsTasks[provider] == nil else { return }
        commitPluginSetup(provider)
        startPluginTask(provider: provider) { setup in
            await pluginViewModel.perform(action: action, target: target, setup: setup) { [appSettingsStore] in
                !appSettingsStore.isDiskConfigInvalid && appSettingsStore.agentIntegrations.value.pluginSetup(for: provider) == setup
            }
        }
    }

    private func startPluginTask(
        provider: AgentPluginProvider,
        operation: @escaping (AgentIntegrationSetup) async -> Void
    ) {
        commitPluginSetup(provider)
        let model = pluginViewModel
        model.settingsTasks[provider]?.task.cancel()
        let setup = pluginDraftSetup(for: provider)
        let taskID = UUID()
        let task = Task { @MainActor in
            await operation(setup)
            if model.settingsTasks[provider]?.id == taskID {
                model.settingsTasks[provider] = nil
            }
        }
        model.settingsTasks[provider] = .init(id: taskID, setup: setup, task: task)
    }

    func cancelPluginTasks() {
        for (provider, request) in pluginViewModel.settingsTasks where !pluginViewModel.mutating.contains(provider) {
            request.task.cancel()
        }
        pluginViewModel.settingsTasks = [:]
    }
}
