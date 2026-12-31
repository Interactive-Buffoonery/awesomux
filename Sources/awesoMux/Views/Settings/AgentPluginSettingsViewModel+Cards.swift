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
            .task(id: fileCheck) { await checkFileUpdate(.piAgent, integrations: integrations) }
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

extension AgentPluginSettingsViewModel {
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
