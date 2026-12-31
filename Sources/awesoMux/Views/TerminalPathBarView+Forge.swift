import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {

    func requestForgeRefresh() {
        requestedForgeKey = forgeBadgeKey
        forgeRefreshRevision &+= 1
    }

    var forgeBadgeTaskKey: PathBarForgeBadgeTaskKey {
        PathBarForgeBadgeTaskKey(
            source: isWindowActive && isForgeAppActive ? forgeBadgeKey : nil,
            refreshRevision: forgeRefreshRevision
        )
    }

    var hasCurrentForgeBadges: Bool {
        displayedForgeBadgeKey != nil && displayedForgeBadgeKey == forgeBadgeKey
    }

    @MainActor
    func refreshForgeBadges(key: PathBarForgeBadgeKey, intent: ForgeIntent) async {
        guard isWindowActive, NSApp.isActive else { return }
        if intent == .automatic {
            guard await shouldRefreshAutomatically(key) else { return }
        }

        do {
            let source = try await ForgeDiscovery.source(repoRoot: key.root, branch: key.branch)
            guard !Task.isCancelled, forgeBadgeKey == key, NSApp.isActive else { return }
            if displayedForgeBadgeKey != key || forgeTargets != source.targets {
                displayedForgeBadgeKey = nil
                displayedPullRequestMatch = nil
                model.pullRequest = nil
                model.ciStatus = nil
            }
            forgeTargets = source.targets
            guard intent != .automatic || source.head.profile.automatic else { return }

            await refreshDiscoveredSource(source, key: key, intent: intent)
        } catch {
            guard !Task.isCancelled, forgeBadgeKey == key else { return }
            displayedPullRequestMatch = nil
            model.pullRequest = nil
            model.ciStatus = nil
            if intent == .explicit { forgeRefreshProblem = refreshMessage(error) }
        }
    }

    private func shouldRefreshAutomatically(_ key: PathBarForgeBadgeKey) async -> Bool {
        let profiles = SourceControlProfiles.shared

        guard profiles.profiles.contains(where: \.automatic) else { return false }
        let clock = ContinuousClock()
        if let last = lastAutomaticForgeAttempt, last.key == key,
            last.time.duration(to: clock.now) < .seconds(10)
        {
            try? await clock.sleep(until: last.time.advanced(by: .seconds(10)))
            guard !Task.isCancelled, forgeBadgeKey == key, NSApp.isActive else { return false }
        }
        lastAutomaticForgeAttempt = (key, clock.now)
        return true
    }

    private func refreshDiscoveredSource(_ source: ForgeDiscovery.Source, key: PathBarForgeBadgeKey, intent: ForgeIntent) async {
        let profiles = SourceControlProfiles.shared
        @MainActor func isCurrent() -> Bool {
            !Task.isCancelled && forgeBadgeKey == key && forgeTargets == source.targets
                && profiles.isCurrent(source.head.profile)
        }
        @MainActor func canPublish(_ generation: UUID) async -> Bool {
            // Rotation can revoke the old token during this very lookup.
            let revision = forgeIdentityRevision
            let current = await ForgeClient.shared.currentCredentialGeneration(for: source.head.profile)
            return generation == current && revision == forgeIdentityRevision && isCurrent()
        }
        @MainActor func refreshWorkflow() async -> Error? {
            do {
                let result = try await ForgeDiscovery.latestWorkflow(source: source, intent: intent)
                guard await canPublish(result.credentialGeneration) else { return nil }
                model.ciStatus = result.status
                displayedForgeBadgeKey = key
                return nil
            } catch {
                guard await validateFailedSource(source, key: key, intent: intent, isCurrent: isCurrent) else { return nil }
                if !canKeepBadges(after: error) { model.ciStatus = nil }
                return error
            }
        }
        @MainActor func refreshPullRequest() async -> Error? {
            do {
                let match = try await ForgeDiscovery.pullRequest(source: source, intent: intent)
                if let match {
                    guard await canPublish(match.credentialGeneration) else { return nil }
                }
                guard isCurrent() else { return nil }
                displayedPullRequestMatch = match
                model.pullRequest = match?.info
                displayedForgeBadgeKey = key
                return nil
            } catch {
                guard await validateFailedSource(source, key: key, intent: intent, isCurrent: isCurrent) else { return nil }
                if !canKeepBadges(after: error) {
                    displayedPullRequestMatch = nil
                    model.pullRequest = nil
                }
                return error
            }
        }
        async let workflowFailure = refreshWorkflow()
        let failure = await refreshPullRequest()
        let workflowError = await workflowFailure
        if isCurrent(), intent == .explicit, let problem = failure ?? workflowError {
            forgeRefreshProblem = refreshMessage(problem)
        }
    }

    private func validateFailedSource(
        _ source: ForgeDiscovery.Source, key: PathBarForgeBadgeKey, intent: ForgeIntent, isCurrent: @MainActor () -> Bool
    ) async -> Bool {
        guard isCurrent() else { return false }
        // A failed request can bypass discovery's final remote check after its sibling published.
        let current = try? await ForgeDiscovery.source(repoRoot: key.root, branch: key.branch)
        guard isCurrent() else { return false }
        guard current?.targets == source.targets else {
            forgeTargets = []
            displayedForgeBadgeKey = nil
            displayedPullRequestMatch = nil
            model.pullRequest = nil
            model.ciStatus = nil
            if intent == .explicit { forgeRefreshProblem = refreshMessage(ForgeDiscoveryError.sourceChanged) }
            return false
        }
        return true
    }

    private func canKeepBadges(after error: Error) -> Bool {
        if error is CancellationError { return true }
        return switch error as? ForgeError {
        case .paused, .offline, .transportFailure, .providerStatus(500...599), .providerStatus(429): true
        default: false
        }
    }

    private func refreshMessage(_ error: Error) -> String {
        switch error as? ForgeError {
        case .paused(_, let until):
            if let until { return String(localized: "The connection is paused until \(until.formatted()).") }
            return String(localized: "The connection is temporarily paused.")
        case .offline, .transportFailure:
            return String(localized: "Check your network and GitHub CLI connection, then try again.")
        case .authenticationRequired, .accountMismatch, .profileChanged:
            return String(localized: "Use Test Connection in Settings → Source Control to verify this account.")
        default:
            return String(localized: "Check the remote and account in Settings → Source Control.")
        }
    }

}
