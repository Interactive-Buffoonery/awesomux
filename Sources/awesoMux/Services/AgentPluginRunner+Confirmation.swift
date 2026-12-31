import AwesoMuxConfig
import Foundation
import os

extension ProcessAgentPluginRunner {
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
            return codexConfirmation(action, setup: setup, ref: ref, executable: executable)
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

    private func codexConfirmation(
        _ action: AgentPluginAction, setup: AgentIntegrationSetup, ref: AgentPluginMarketplaceRef, executable: String
    ) -> AgentPluginConfirmation {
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
}
