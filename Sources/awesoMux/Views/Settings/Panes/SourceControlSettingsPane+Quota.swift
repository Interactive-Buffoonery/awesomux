import AppKit
import DesignSystem
import SwiftUI

extension SourceControlSettingsPane {

    func updateQuota() async {
        guard let profile = selected, let account = profile.expectedAccount else {
            quota = nil
            return
        }
        let status = await ForgeBudget.shared.quotaStatus(host: profile.host, account: String(account.id))
        guard !Task.isCancelled, selected == profile else { return }
        quota = (profile, status)
    }

    func quotaGateDescription(_ gate: ForgeBudget.QuotaStatus.Gate) -> String {
        let when = gate.until?.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        switch gate.reason {
        case .providerThrottle:
            if let when { return String(localized: "Provider paused requests until \(when)") }
            return String(localized: "Provider paused requests")
        case .automaticCeiling, .quotaReserve:
            if let when { return String(localized: "Automatic refresh paused until \(when)") }
            return String(localized: "Automatic refresh paused")
        case .lowQuota:
            return String(localized: "Automatic refresh is slowed")
        case .offline:
            return String(localized: "Offline")
        case .transientFailure:
            if let when { return String(localized: "Retry available \(when)") }
            return String(localized: "Automatic refresh paused after connection failures")
        case .minimumInterval:
            return String(localized: "Waiting to refresh")
        }
    }

    func detail(_ label: String, _ value: String) -> some View {
        SettingsField(label: label) {
            Text(value)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
                .textSelection(.enabled)
        }
    }

    func status(_ message: String, symbol: String) -> some View {
        Label(message, systemImage: symbol)
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    func clearTest() {
        pendingTest = nil
        testedProfile = nil
        testedAccount = nil
        error = nil
    }

    func test(_ profile: SourceControlProfile) async {
        do {
            guard profile.approvedExecutable != nil else {
                throw SourceControlProfileError.invalidExecutable
            }
            let account = try await ForgeClient.shared.test(profile)
            guard !Task.isCancelled, catalog.isCurrent(profile), pendingTest == profile else { return }
            testedProfile = profile
            testedAccount = account
        } catch {
            guard !Task.isCancelled, pendingTest == profile else { return }
            self.error = connectionError(error)
        }
        pendingTest = nil
    }

    private func connectionError(_ error: Error) -> String {
        guard let forgeError = error as? ForgeError else { return error.localizedDescription }
        switch forgeError {
        case .authenticationRequired:
            return String(localized: "Sign in with the GitHub CLI for this connection, then test again.")
        case .accountMismatch:
            return String(localized: "The GitHub CLI account changed. Test the connection again to review the active login.")
        case .profileChanged:
            return SourceControlProfileError.changed.localizedDescription
        case .offline:
            return String(localized: "The provider is unreachable. Check the network and proxy, then test again.")
        case .forbidden:
            return String(localized: "The provider denied access. Check this connection’s GitHub CLI account.")
        case .paused(_, let until):
            if let until {
                return String(localized: "The connection is paused until \(until.formatted()).")
            }
            return String(localized: "The connection is temporarily paused.")
        default:
            return String(localized: "The connection test failed. Check the host and advanced settings.")
        }
    }

    func previewRoute() {
        let message: String
        do {
            let match = try catalog.resolve(remote: remote)
            message = "\(match.profile.name) · \(match.profile.host) · \(match.slug)"
        } catch {
            message = error.localizedDescription
        }
        route = RoutePreview(generation: catalog.generation, remote: remote, message: message)
    }
}
