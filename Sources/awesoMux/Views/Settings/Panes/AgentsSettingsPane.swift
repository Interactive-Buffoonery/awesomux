import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct AgentsSettingsPane: View {
    @Environment(AgentSetupStore.self) private var agentSetupStore
    @Environment(AppSettingsStore.self) var appSettingsStore
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var actionResults: [AgentIntegrationInstallProvider: AgentIntegrationSettingsActionResult] = [:]
    @State private var actionErrors: [AgentIntegrationInstallProvider: String] = [:]
    @State private var draftSetups: [AgentIntegrationInstallProvider: AgentIntegrationSetup] = [:]
    @FocusState var focusedField: AgentIntegrationSettingsFocusedField?

    // The CLI-driven providers (Claude Code, Codex) use a separate, stateful view
    // model and their own draft keyspace, distinct from the file-drop providers
    // above; they never share the install machinery (the guard test pins that).
    @Environment(AgentPluginSettingsViewModel.self) var pluginViewModel
    @State var pluginDraftSetups: [AgentPluginProvider: AgentIntegrationSetup] = [:]

    @State private var cardModel = AgentIntegrationSettingsCardModel(
        viewModel: AgentIntegrationSettingsViewModel(),
        // One probe-service actor per provider: a stuck path on one provider
        // must not queue every other provider's probe behind it.
        probeServices: { _ in AgentIntegrationProbeService() }
    )

    private let integrationViewModel = AgentIntegrationSettingsViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                index: 1,
                title: String(localized: "Agent integrations", comment: "Agents settings title."),
                subtitle: String(
                    localized:
                        "Turn a provider on for status checks and updates. Set up its integration separately for each config folder where shown. This does not install the agent itself.",
                    comment: "Agents settings subtitle.")
            ) {
                SettingsField(
                    label: String(localized: "Automatically update status plugins", comment: "Agents settings label"),
                    hint: String(
                        localized:
                            "Updates verified Claude Code, OpenCode and Pi plugins with one config folder. Review other updates in the sidebar.",
                        comment: "Automatic status plugin updates are optional and never bypass provider approval"),
                    isFirst: true,
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle(
                        "Automatically update status plugins",
                        isOn: appSettingsStore.agentIntegrations.binding(\.automaticallyUpdatePlugins)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                // Card states come from the cached model; body evaluation never
                // reads the manifest or byte-compares templates. Before the
                // first probe lands this returns layout-stable placeholder
                // cards with actions disabled.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(AgentIntegrationDisplayProvider.allCases, id: \.self) { display in
                        if display != AgentIntegrationDisplayProvider.allCases.first {
                            Divider().overlay(Color.awesoMux.border)
                        }
                        let enabledSetupCount = agentSetupStore.setups.filter { $0.enabled && $0.provider == display.agentKind }.count
                        if let provider = display.installable {
                            let state = cardModel.state(for: provider, setup: draftSetup(for: provider))
                            AgentIntegrationSettingsCard(
                                state: state,
                                enabledSetupCount: enabledSetupCount,
                                isEnabled: enabledBinding(provider: provider),
                                binaryPath: draftBinding(provider: provider, keyPath: \.binaryPath),
                                configHome: draftBinding(provider: provider, keyPath: \.configHome),
                                focusedField: $focusedField,
                                actionResult: actionResults[provider],
                                actionError: actionErrors[provider],
                                onCommit: { commitSetup(provider) },
                                onInstall: { install(provider) },
                                onUninstall: { uninstall(provider) }
                            )
                        } else if let pluginProvider = display.pluginProvider {
                            let pluginSetup = pluginDraftSetup(for: pluginProvider)
                            let folders = pluginViewModel.targets(provider: pluginProvider, setup: pluginSetup)
                                .map { pluginViewModel.cardState(target: $0, setup: pluginSetup) }
                            AgentPluginCard(
                                state: folders[0],
                                folders: folders,
                                installSummary: pluginViewModel.installSummary(provider: pluginProvider, setup: pluginSetup),
                                enabledSetupCount: enabledSetupCount,
                                isEnabled: pluginEnabledBinding(provider: pluginProvider),
                                binaryPath: pluginDraftBinding(provider: pluginProvider, keyPath: \.binaryPath),
                                configHome: pluginDraftBinding(provider: pluginProvider, keyPath: \.configHome),
                                focusedField: $focusedField,
                                onCommit: { commitPluginSetup(pluginProvider) },
                                confirmation: { target, action in
                                    pluginViewModel.confirmation(
                                        for: action,
                                        target: target,
                                        setup: pluginDraftSetup(for: pluginProvider)
                                    )
                                },
                                onConfirmedAction: { target, action in
                                    performPluginAction(action, target: target)
                                },
                                onCheckStatus: { refreshPluginStatus($0) },
                                onCancel: { cancelPluginTask(pluginProvider) },
                                onAddFolder: { addPluginFolder($0, provider: pluginProvider) },
                                onForgetFolder: { forgetPluginFolder($0) }
                            )
                        }
                    }

                }
                .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
                .overlay {
                    RoundedRectangle(cornerRadius: AwRadius.button).stroke(Color.awesoMux.border, lineWidth: 0.5)
                }
            }

            AgentSetupsSettingsSection()

            AssistantAccessSettingsSection()

            #if DEBUG
                SettingsSection(
                    index: 4,
                    title: String(localized: "Debug", comment: "Agents settings title."),
                    subtitle: String(
                        localized: "Debug builds only. Forces the diagnostics disclosure with a sample payload.",
                        comment: "Agents settings subtitle.")
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(AgentPluginProvider.allCases, id: \.self) { provider in
                            Toggle(
                                "Force sample diagnostics: \(provider.displayName)",
                                isOn: Binding(
                                    get: { pluginViewModel.isSampleDiagnosticsInjected(for: provider) },
                                    set: { _ in pluginViewModel.toggleSampleDiagnostics(for: provider) }
                                )
                            )
                            .toggleStyle(.switch)
                        }
                    }
                }
            #endif
        }
        .onAppear {
            syncDraftSetups(from: appSettingsStore.agentIntegrations.value)
            syncPluginDraftSetups(from: appSettingsStore.agentIntegrations.value)
        }
        .task {
            // Probe enabled CLI providers on appear (read-only; consent boundary).
            probeEnabledPluginProviders()
            // Forced: an unchanged setup says nothing about unchanged files, so
            // the appear probe must re-stat (also the recovery trigger for a
            // previously timed-out check).
            cardModel.refreshAll(setupsByProvider: draftSetupsByProvider, forcing: true)
        }
        .onChange(of: pluginViewModel.automaticFileUpdateRevisions) { previous, current in
            for provider in AgentIntegrationInstallProvider.allCases where previous[provider] != current[provider] {
                cardModel.refreshAfterMutation(provider: provider, setup: draftSetup(for: provider))
            }
        }
        .onChange(of: controlActiveState) { _, newState in
            // Re-probe when the settings window regains key/active focus: after a
            // Codex install the card sits at needsReview; the user approves the hook
            // out-of-band, returns to this still-open pane, and nothing would refresh
            // the stale status without this. A probe already in flight is left
            // alone by the busy-skip in the helper.
            if newState == .key {
                probeEnabledPluginProviders()
                // Covers template drift after an app update: the updateAvailable
                // badge compares installed bytes against the new bundle. Forced
                // for the same reason as the appear probe.
                cardModel.refreshAll(setupsByProvider: draftSetupsByProvider, forcing: true)
            }
        }
        .onChange(of: appSettingsStore.agentIntegrations.value) { oldIntegrations, integrations in
            if focusedField == nil {
                syncDraftSetups(from: integrations)
                syncPluginDraftSetups(from: integrations)
                reconcilePluginStatus(from: oldIntegrations, to: integrations)
                // External config edit (another surface or a config file change):
                // drafts resynced above, so re-observe with them.
                cardModel.refreshAll(setupsByProvider: draftSetupsByProvider)
            }
        }
        .onChange(of: focusedField) { oldField, newField in
            if let provider = oldField?.installable, oldField != newField {
                commitSetup(provider)
            } else if let provider = oldField?.pluginProvider, oldField != newField {
                commitPluginSetup(provider)
            }
        }
        .onDisappear {
            if let provider = focusedField?.installable {
                commitSetup(provider)
            } else if let provider = focusedField?.pluginProvider {
                commitPluginSetup(provider)
            }
            cancelPluginTasks()
            cardModel.cancelPendingWork()
        }
    }
}

extension AgentsSettingsPane {

    func normalizedOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func setup(for provider: AgentIntegrationInstallProvider) -> AgentIntegrationSetup {
        switch provider {
        case .openCode:
            appSettingsStore.agentIntegrations.value.openCode
        case .piAgent:
            appSettingsStore.agentIntegrations.value.piAgent
        }
    }

    private func draftSetup(for provider: AgentIntegrationInstallProvider) -> AgentIntegrationSetup {
        draftSetups[provider] ?? setup(for: provider)
    }

    private var draftSetupsByProvider: [AgentIntegrationInstallProvider: AgentIntegrationSetup] {
        AgentIntegrationInstallProvider.allCases.reduce(into: [:]) { result, provider in
            result[provider] = draftSetup(for: provider)
        }
    }

    private func draftBinding(
        provider: AgentIntegrationInstallProvider,
        keyPath: WritableKeyPath<AgentIntegrationSetup, String?>
    ) -> Binding<String> {
        Binding(
            get: { draftSetup(for: provider)[keyPath: keyPath] ?? "" },
            set: { value in
                // The toggle is the opt-in gate: path edits never persist before
                // it is on. The greyed field is `.disabled` so this normally
                // can't fire while off; rejecting the write here is the backstop
                // so the gate doesn't depend on the view alone.
                guard draftSetup(for: provider).enabled else {
                    return
                }
                var draft = draftSetup(for: provider)
                draft[keyPath: keyPath] = value
                draftSetups[provider] = draft
                // Live validation feedback survives, but debounced and off-main:
                // one settled probe per typing pause instead of stats per keystroke.
                cardModel.scheduleDraftValidation(provider: provider, setup: draft)
            }
        )
    }

    private func enabledBinding(provider: AgentIntegrationInstallProvider) -> Binding<Bool> {
        Binding(
            get: { draftSetup(for: provider).enabled },
            set: { enabled in
                var draft = draftSetup(for: provider)
                draft.enabled = enabled
                draftSetups[provider] = integrationViewModel.normalizedSetup(draft)
                commitSetup(provider)
            }
        )
    }

    private func syncDraftSetups(from integrations: AgentIntegrationsConfig) {
        draftSetups = [
            .openCode: integrations.openCode,
            .piAgent: integrations.piAgent,
        ]
    }

    private func commitSetup(_ provider: AgentIntegrationInstallProvider) {
        let committedSetup = integrationViewModel.normalizedSetup(draftSetup(for: provider))
        draftSetups[provider] = committedSetup

        guard committedSetup != setup(for: provider) else {
            return
        }

        appSettingsStore.agentIntegrations.update { integrations in
            switch provider {
            case .openCode:
                integrations.openCode = committedSetup
            case .piAgent:
                integrations.piAgent = committedSetup
            }
        }
        actionResults[provider] = nil
        actionErrors[provider] = nil
        cardModel.refresh(provider: provider, setup: committedSetup)
    }

    private func install(_ provider: AgentIntegrationInstallProvider) {
        let updateOnly = cardModel.state(for: provider, setup: draftSetup(for: provider)).status == .updateAvailable
        commitSetup(provider)
        do {
            let result = try integrationViewModel.install(
                provider: provider,
                setup: draftSetup(for: provider),
                updateOnly: updateOnly
            )
            actionResults[provider] = result
            actionErrors[provider] = nil
        } catch {
            actionResults[provider] = nil
            actionErrors[provider] = integrationViewModel.errorMessage(for: error)
        }
        pluginViewModel.manualFileUpdateRevision += 1
        cardModel.refreshAfterMutation(provider: provider, setup: draftSetup(for: provider))
    }

    private func uninstall(_ provider: AgentIntegrationInstallProvider) {
        commitSetup(provider)
        do {
            _ = try integrationViewModel.uninstall(provider: provider)
            actionResults[provider] = nil
            actionErrors[provider] = nil
        } catch {
            actionResults[provider] = nil
            actionErrors[provider] = integrationViewModel.errorMessage(for: error)
        }
        pluginViewModel.manualFileUpdateRevision += 1
        cardModel.refreshAfterMutation(provider: provider, setup: draftSetup(for: provider))
    }
}
