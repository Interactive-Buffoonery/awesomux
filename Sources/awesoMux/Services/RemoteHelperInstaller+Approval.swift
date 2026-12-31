import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Darwin
import DesignSystem
import Foundation
import SwiftUI
import UnicodeHygiene

extension RemoteHelperInstaller {
    struct Destination {
        let remote: RemoteTarget
        let controlPath: String
        let remoteHome: String
        let helperPath: String
    }

    @MainActor
    static func performApprovedInstallation(
        acquisition: @escaping @MainActor () async throws -> AcquiredHelper,
        action: ApprovalAction,
        destination: Destination,
        window: NSWindow?,
        authorityIsCurrent: @escaping @MainActor () -> Bool,
        policy: (@MainActor () -> WorkspaceConfig.RemoteHelperInstallPolicy)? = nil,
        confirmation: @escaping @MainActor (ApprovalAction, RemoteTarget, NSWindow?) async -> Bool = {
            action, remote, window in
            await presentConfirmation(action: action, remote: remote, window: window)
        },
        installOperation: @escaping @MainActor (PreparedHelper, RemoteTarget, String, String) async throws -> Void = {
            helper, remote, controlPath, remoteHome in
            try await install(
                helper: helper,
                remote: remote,
                controlPath: controlPath,
                remoteHome: remoteHome
            )
        },
        capabilityProbe: @escaping @MainActor (RemoteTarget, String, String) async throws -> Capability = {
            remote, controlPath, helperPath in
            try await capability(
                remote: remote,
                controlPath: controlPath,
                helperPath: helperPath
            )
        },
        successPresentation: @escaping @MainActor (NSWindow?) -> Void = { window in
            presentSuccess(window: window)
        }
    ) async throws -> WorkflowOutcome {
        let remote = destination.remote
        let controlPath = destination.controlPath
        let remoteHome = destination.remoteHome
        let helperPath = destination.helperPath
        let policy = policy ?? { installPolicy(remote) }
        try checkAuthority(authorityIsCurrent)
        let approved = await approveInstallation(policy: policy) {
            await confirmation(action, remote, window)
        }
        try checkAuthority(authorityIsCurrent)
        guard approved else { return .cancelled }

        let acquired = try await acquisition()
        defer { acquired.cleanup() }
        try checkAuthority(authorityIsCurrent)
        guard policy() != .neverAsk else { return .cancelled }
        try await installOperation(acquired.prepared, remote, controlPath, remoteHome)
        try checkAuthority(authorityIsCurrent)
        let capability = try await capabilityProbe(remote, controlPath, helperPath)
        try checkAuthority(authorityIsCurrent)
        switch capability {
        case .supported:
            break
        case .probeFailed:
            throw Failure.verificationFailed
        case .missing, .incompatible:
            throw Failure.installedHelperIncompatible
        }
        successPresentation(window)
        return .installed
    }

    @MainActor
    static func offerAdditionalSSHFeatures(
        destination: Destination,
        window: NSWindow?,
        authorityIsCurrent: @escaping @MainActor () -> Bool,
        includeBrowser: Bool = false
    ) async -> Bool {
        let remote = destination.remote
        guard installPolicy(remote) != .neverAsk else { return false }
        guard let window,
            await waitForSheetAvailability(
                authorityIsCurrent: authorityIsCurrent,
                hasAttachedSheet: { window.attachedSheet != nil },
                waitForSheetDismissal: {
                    await waitForAttachedSheetDismissal(from: window)
                }
            )
        else {
            return false
        }
        do {
            return try await installAdditionalFeatures(
                destination: destination, window: window, authorityIsCurrent: authorityIsCurrent, includeBrowser: includeBrowser)
        } catch is CancellationError {
            return false
        } catch RemoteHandoff.Failure.destinationChanged {
            return false
        } catch let failure as Failure {
            presentFailure(failure, window: window)
            return false
        } catch {
            presentFailure(.installationFailed, window: window)
            return false
        }
    }

    @MainActor
    private static func installAdditionalFeatures(
        destination: Destination, window: NSWindow, authorityIsCurrent: @escaping @MainActor () -> Bool, includeBrowser: Bool
    ) async throws -> Bool {
        let remote = destination.remote
        let controlPath = destination.controlPath
        let helperPath = destination.helperPath
        let capability = try await additionalSSHCapability(
            remote: remote,
            controlPath: controlPath,
            helperPath: helperPath,
            includeBrowser: includeBrowser
        )
        guard let action = capability.approvalAction else {
            return capability == .supported
        }
        let platform = try await probePlatform(remote: remote, controlPath: controlPath)
        var progress: AwModal?
        defer { progress?.finish(.stop) }
        let outcome = try await performApprovedInstallation(
            acquisition: {
                progress = presentInstallProgress(remote: remote, window: window)
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                return try await acquireHelper(for: platform, version: version)
            },
            action: action,
            destination: destination,
            window: window,
            authorityIsCurrent: authorityIsCurrent,
            confirmation: { action, remote, _ in
                await presentAdditionalSSHConfirmation(action: action, remote: remote, platform: platform)
            },
            installOperation: { helper, remote, controlPath, remoteHome in
                try await install(
                    helper: helper, remote: remote, controlPath: controlPath, remoteHome: remoteHome,
                    requiredProtocols: requiredProtocols + livenessRequiredProtocols
                        + (includeBrowser ? browserRequiredProtocols : [])
                )
            },
            capabilityProbe: { remote, controlPath, helperPath in
                try await additionalSSHCapability(
                    remote: remote,
                    controlPath: controlPath,
                    helperPath: helperPath,
                    includeBrowser: includeBrowser
                )
            },
            successPresentation: { _ in }
        )
        return outcome == .installed
    }

    @MainActor
    static func waitForSheetAvailability(
        authorityIsCurrent: @escaping @MainActor () -> Bool,
        hasAttachedSheet: @escaping @MainActor () -> Bool,
        waitForSheetDismissal: @escaping @MainActor () async -> Void
    ) async -> Bool {
        while hasAttachedSheet() {
            guard authorityIsCurrent(), !Task.isCancelled else { return false }
            await waitForSheetDismissal()
        }
        return authorityIsCurrent() && !Task.isCancelled
    }

    @MainActor
    private static func waitForAttachedSheetDismissal(from window: NSWindow) async {
        let notifications = NotificationCenter.default.notifications(
            named: NSWindow.didEndSheetNotification,
            object: window
        )
        guard window.attachedSheet != nil else { return }
        for await _ in notifications {
            return
        }
    }
}

extension RemoteHelperInstaller {
    @MainActor
    private static func presentAdditionalSSHConfirmation(
        action: ApprovalAction,
        remote: RemoteTarget,
        platform: Platform
    ) async -> Bool {
        return await RemoteAdditionalSSHFeaturesSheetPresenter.shared.present(
            action: action == .install ? .install : .update,
            destination: remote.sshDestination,
            platform: platformName(platform),
            installPath: remoteRelativePath
        )
    }

    private static func platformName(_ platform: Platform) -> String {
        switch platform {
        case .macOSArm64:
            "macOS · arm64"
        case .linux(let architecture):
            "Linux · \(architecture.rawValue)"
        }
    }

    @MainActor
    static func presentInstallProgress(
        remote: RemoteTarget,
        window: NSWindow
    ) -> AwModal {
        let title = String(localized: "Installing helper on \(remote.sshDestination)…")
        let panel = AwModal(title: title, cancellable: false) { _ in
            VStack(alignment: .leading, spacing: 14) {
                Text(title).dialogTitle()
                ProgressView().controlSize(.small)
                Text("Downloading, verifying, and installing the version matched to this copy of awesoMux.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .dialogCard().dialogAppearance()
        }
        panel.attach(to: window) { _ in }
        return panel
    }

    @MainActor
    static func presentConfirmation(
        action: ApprovalAction,
        remote: RemoteTarget,
        window: NSWindow?,
        platform: Platform? = nil
    ) async -> Bool {
        guard let window else { return false }
        let title: String
        let body: String
        let button: String
        switch action {
        case .install:
            title = String(localized: "Install awesoMux Remote Helper?", comment: "Remote helper installation title")
            body = String(
                localized:
                    "File transfer to \(remote.sshDestination) requires a small helper. awesoMux will install it for your account at \(remoteRelativePath). It receives only files you explicitly approve and does not require administrator access.",
                comment: "Remote helper installation explanation. Arguments are the declared SSH destination and fixed remote path."
            )
            button = String(localized: "Install Helper", comment: "Approve remote helper installation button")
        case .update:
            title = String(localized: "Update awesoMux Remote Helper?", comment: "Remote helper update title")
            body = String(
                localized:
                    "The helper at \(remoteRelativePath) on \(remote.sshDestination) is incompatible. awesoMux will replace it for your account. It receives only files you explicitly approve and does not require administrator access.",
                comment: "Remote helper update explanation. Arguments are the fixed remote path and declared SSH destination."
            )
            button = String(localized: "Update Helper", comment: "Approve remote helper update button")
        }
        let configuration = AwModalConfiguration(
            title: title, body: body + (platform.map { "\n\n" + platformName($0) } ?? ""), confirmTitle: button,
            cancelTitle: String(localized: "Not Now"),
            keyboardHint: String(localized: "Press ⌘Return to confirm. Return or Esc cancels."), isConfirmDestructive: false)
        return await AppDialog.confirm(configuration, on: window) == .OK
    }

    @MainActor
    static func presentFailure(_ failure: Failure, window: NSWindow?) {
        let title: String
        switch failure {
        case .helperProbeFailed:
            title = String(localized: "Could not check the remote helper", comment: "Remote helper probe failure title")
        case .unsupportedPlatform:
            title = String(
                localized: "Remote helper installation is unavailable", comment: "Unsupported remote helper platform title")
        case .platformProbeFailed:
            title = String(localized: "Could not check the remote platform", comment: "Remote platform probe failure title")
        case .bundledHelperUnavailable:
            title = String(localized: "The bundled remote helper is unavailable", comment: "Bundled helper unavailable title")
        case .unsafeRemoteLayout:
            title = String(localized: "The remote helper folder is not private", comment: "Unsafe remote helper layout title")
        case .installationFailed:
            title = String(localized: "Remote helper installation failed", comment: "Remote helper installation failure title")
        case .verificationFailed:
            title = String(
                localized: "Could not verify the installed remote helper", comment: "Installed helper verification transport failure title")
        case .installedHelperIncompatible:
            title = String(
                localized: "The installed remote helper is incompatible", comment: "Installed helper verification failure title")
        case .releaseArtifactUnavailable:
            title = String(
                localized: "Could not download the remote helper", comment: "Remote helper release download failure title")
        case .releaseArtifactChecksumMismatch:
            title = String(
                localized: "The remote helper download could not be verified",
                comment: "Remote helper release checksum failure title")
        }
        AppDialog.notice(title, failureDetail(failure), in: window)
    }

    private static func failureDetail(_ failure: Failure) -> String {
        switch failure {
        case .helperProbeFailed:
            String(
                localized: "Check the SSH connection and try the file transfer again.",
                comment: "Remote helper probe failure recovery")
        case .unsupportedPlatform:
            String(
                localized: "The remote helper supports Apple Silicon Macs running macOS 15 or later, and Linux on aarch64 or x86_64.",
                comment: "Unsupported remote helper platform explanation")
        case .platformProbeFailed:
            String(
                localized: "Check the SSH connection and try the installation again.",
                comment: "Remote platform probe failure recovery")
        case .unsafeRemoteLayout:
            String(
                localized:
                    "The existing ~/.awesomux and ~/.awesomux/bin paths must be regular folders owned by your remote account with permissions 700.",
                comment: "Unsafe remote helper layout recovery instructions")
        case .verificationFailed:
            String(
                localized: "Check the SSH connection and try the file transfer again.",
                comment: "Installed helper verification transport failure recovery")
        case .releaseArtifactUnavailable:
            String(
                localized: "Check your internet connection and try again.",
                comment: "Remote helper release download failure recovery")
        case .releaseArtifactChecksumMismatch:
            String(
                localized: "The downloaded file was not installed.",
                comment: "Remote helper release checksum failure recovery")
        case .bundledHelperUnavailable, .installationFailed, .installedHelperIncompatible:
            ""
        }
    }

    @MainActor
    static func presentSuccess(window: NSWindow?) {
        AppDialog.notice(
            String(localized: "Remote helper installed"),
            String(localized: "Paste the file again to continue the transfer."), in: window)
    }

    static func shellQuote(_ value: String) -> String {
        value.isEmpty ? "''" : "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
