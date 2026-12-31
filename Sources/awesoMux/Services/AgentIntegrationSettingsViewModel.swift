import AwesoMuxConfig
import Foundation

struct AgentIntegrationSettingsViewModel {
    var installer: AgentIntegrationInstaller
    var homeDirectoryURL: URL

    init(
        installer: AgentIntegrationInstaller = AgentIntegrationInstaller(),
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.installer = installer
        self.homeDirectoryURL = homeDirectoryURL
    }

    // MARK: - Card state derivation (pure)

    /// Derives a card state purely from an observed probe snapshot. All disk
    /// access happened earlier, inside `AgentIntegrationProbeService`; this
    /// function never touches the filesystem so SwiftUI can call it freely
    /// during body evaluation.
    func cardState(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup,
        probe: AgentIntegrationProviderProbe
    ) -> AgentIntegrationSettingsCardState {
        let manifestStatus = Self.manifestStatus(for: probe.manifest)

        if !setup.enabled {
            var installedPath: String?
            if case .loaded(let recordedPath) = probe.manifest, probe.installedExists, let recordedPath {
                installedPath = recordedPath
            }
            return AgentIntegrationSettingsCardState(
                provider: .init(provider),
                title: provider.displayName,
                subtitle: provider.subtitle,
                binaryPlaceholder: provider.defaultBinaryPath,
                configHomePlaceholder: provider.globalConfigHome(homeDirectory: homeDirectoryURL).path,
                templatePath: probe.templatePath,
                renderedPath: probe.renderedPath,
                globalInstallPath: probe.globalInstallPath,
                binaryValidation: probe.binaryValidation,
                configHomeValidation: probe.configHomeValidation,
                status: manifestStatus ?? .disabled,
                installedPath: installedPath,
                isInstalledGlobally: probe.installedExists,
                isProviderEnabled: false,
                canUninstall: probe.installedExists
            )
        }

        let status = Self.enabledStatus(probe, manifestStatus: manifestStatus)
        return AgentIntegrationSettingsCardState(
            provider: .init(provider),
            title: provider.displayName,
            subtitle: provider.subtitle,
            binaryPlaceholder: provider.defaultBinaryPath,
            configHomePlaceholder: provider.globalConfigHome(homeDirectory: homeDirectoryURL).path,
            templatePath: probe.templatePath,
            renderedPath: probe.renderedPath,
            globalInstallPath: probe.globalInstallPath,
            binaryValidation: probe.binaryValidation,
            configHomeValidation: probe.configHomeValidation,
            status: status,
            installedPath: installedPathIfPresent(probe),
            isInstalledGlobally: probe.installedExists,
            isProviderEnabled: true,
            canUninstall: probe.installedExists
        )
    }

    private static func enabledStatus(_ probe: AgentIntegrationProviderProbe, manifestStatus: AgentIntegrationSettingsStatus?)
        -> AgentIntegrationSettingsStatus
    {
        // Status, both path validations, and every derived affordance are
        // decided together here so a published card is always internally
        // coherent — no field of a published card is ever patched alone.
        let status: AgentIntegrationSettingsStatus
        if !probe.templateExists {
            status = .blocked("Bundled template is missing")
        } else if let error = probe.binaryValidation.blockingMessage ?? probe.configHomeValidation.blockingMessage {
            status = .blocked(error)
        } else {
            switch (probe.updateState, manifestStatus) {
            // First, because "not installed" and "repair the install record"
            // both allow an install that would leave the card blocked.
            case (.unsupportedFolders, _):
                status = .blocked(
                    String(localized: "OpenCode and Pi support one config folder each. Remove additional_config_homes from this setup."))
            case (_, let manifestStatus?):
                status = manifestStatus
            case _ where !probe.installedExists:
                status = probe.renderedExists ? .staged : .notInstalled
            case (.current, _): status = .installed
            case (.available, _): status = .updateAvailable
            case (.repair, _): status = .needsRepair
            case (.modified, _):
                status = .blocked(String(localized: "Can’t verify the plugin files. Back them up and move them aside before reinstalling."))
            }
        }
        return status
    }

    private func installedPathIfPresent(_ probe: AgentIntegrationProviderProbe) -> String? {
        guard case .loaded(let installedPath) = probe.manifest, probe.installedExists, let installedPath else {
            return nil
        }
        return installedPath
    }

    /// The card shown before the first authoritative probe lands. Layout-stable
    /// and actionless (`isAuthoritative` false disables install), so cards never
    /// vanish from the pane while probing is in flight. Performs no filesystem
    /// access whatsoever: it is reachable from view body evaluation, so every
    /// path here is pure string composition.
    func placeholderCardState(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup
    ) -> AgentIntegrationSettingsCardState {
        AgentIntegrationSettingsCardState(
            provider: .init(provider),
            title: provider.displayName,
            subtitle: provider.subtitle,
            binaryPlaceholder: provider.defaultBinaryPath,
            configHomePlaceholder: provider.globalConfigHome(homeDirectory: homeDirectoryURL).path,
            templatePath: installer.templateURL(provider: provider).path,
            renderedPath: installer.renderedFileURL(provider: provider, setup: setup).path,
            globalInstallPath: provider.globalInstallPathPlaceholder(homeDirectory: homeDirectoryURL),
            binaryValidation: .unset(provider.defaultBinaryPath),
            configHomeValidation: .unset(provider.globalConfigHome(homeDirectory: homeDirectoryURL).path),
            status: .checking,
            installedPath: nil,
            isInstalledGlobally: false,
            isProviderEnabled: setup.enabled,
            canUninstall: false,
            isAuthoritative: false
        )
    }

    private static func manifestStatus(
        for observation: AgentIntegrationManifestObservation
    ) -> AgentIntegrationSettingsStatus? {
        switch observation {
        case .missing, .loaded:
            nil
        case .recoverableUnsupportedVersion(let version):
            .installStateRepairRequired(
                String(
                    localized: "Install record format \(version) is newer than this app, but it is empty and can be safely rebuilt",
                    comment: "Recoverable empty agent integration install manifest status"
                )
            )
        case .unsupportedVersion(let version):
            .blocked(
                String(
                    localized: "Install record format \(version) is not supported by this version of awesoMux",
                    comment: "Unsupported agent integration install manifest status"
                )
            )
        case .corrupt:
            .blocked(String(localized: "Install record is corrupt", comment: "Corrupt agent integration install manifest status"))
        case .unreadable:
            .blocked(String(localized: "Install record could not be read", comment: "Unreadable agent integration install manifest status"))
        case .busy:
            .blocked(
                String(
                    localized: "Another awesoMux instance is changing agent integrations; try again",
                    comment: "Agent integration install state lock contention status"
                )
            )
        case .unavailable:
            // Not transient: this catch-all covers permission-denied, disk-full,
            // and read-only-volume, none of which resolve on their own. Say so
            // instead of parking on "temporarily unavailable".
            .blocked(
                String(
                    localized: "Can't read install state. Check permissions and available disk space.",
                    comment: "Unavailable agent integration install state status"
                )
            )
        }
    }

    // MARK: - Mutations (synchronous by design; see issue #415 scope note)

    func install(
        provider: AgentIntegrationInstallProvider,
        setup: AgentIntegrationSetup,
        updateOnly: Bool = false
    ) throws -> AgentIntegrationSettingsActionResult {
        let installed = try installer.install(
            provider: provider,
            setup: setup,
            homeDirectory: homeDirectoryURL, updateOnly: updateOnly
        )
        return AgentIntegrationSettingsActionResult(
            provider: provider,
            renderedPath: installed.renderedInstall.renderedURL.path,
            installedPath: installed.installedURL.path
        )
    }

    func uninstall(provider: AgentIntegrationInstallProvider) throws -> URL? {
        try installer.uninstall(provider: provider)
    }

    func errorMessage(for error: Error) -> String {
        error.agentIntegrationSettingsMessage
    }

    func normalizedSetup(_ setup: AgentIntegrationSetup) -> AgentIntegrationSetup {
        AgentIntegrationSetup(
            enabled: setup.enabled,
            binaryPath: installer.normalizedOptional(setup.binaryPath),
            configHome: installer.normalizedOptional(setup.configHome),
            additionalConfigHomes: setup.additionalConfigHomes.flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}
