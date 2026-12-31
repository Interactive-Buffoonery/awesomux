import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import DesignSystem
import Foundation
import ImageIO
import UnicodeHygiene

// MARK: - UI Orchestration

@MainActor
extension GhosttySurfaceNSView {
    func beginRemoteHandoff(_ candidate: RemoteHandoff.Candidate) {
        guard lifecycleState.remoteHandoffTask == nil else {
            RemoteHandoff.presentBusy(window: window)
            return
        }
        guard let remote = RemoteHandoff.target(for: pane.executionPlan) else { return }

        let authority = RemoteHandoff.Authority(
            appSessionID: sessionID,
            paneID: paneID,
            terminalSessionID: pane.terminalSessionID,
            executionPlan: pane.executionPlan,
            remote: remote
        )
        let progressIndicator = showHandoffProgress()

        lifecycleState.remoteHandoffTask = Task { @MainActor [weak self, weak originatingWindow = window] in
            var cleanupSource: RemoteHandoff.PreparedSource?
            defer {
                cleanupSource?.cleanup()
                progressIndicator.removeFromSuperview()
                self?.lifecycleState.remoteHandoffTask = nil
            }
            let authorityIsCurrent: @MainActor () -> Bool = { [weak self] in
                self?.isHandoffCurrent(authority) == true
            }
            do {
                try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
                let source = try await RemoteHandoff.prepare(candidate)
                cleanupSource = source
                try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
                guard
                    let remotePath = try await Self.transferHandoff(
                        source, authority: authority, window: { [weak originatingWindow] in originatingWindow },
                        authorityIsCurrent: authorityIsCurrent)
                else { return }
                guard let self,
                    self.runtime.cachedSurfaceView(for: authority.paneID) === self,
                    self.surface != nil,
                    let currentPane = self.sessionStore
                        .session(id: authority.appSessionID)?
                        .layout.pane(id: authority.paneID),
                    RemoteHandoff.authorityMatches(authority, pane: currentPane),
                    self.runtime.sendText(
                        TerminalInsertionEscaping.escape(remotePath),
                        toPane: authority.paneID,
                        focusingSurface: false
                    )
                else {
                    throw RemoteHandoff.Failure.destinationChanged
                }
                TerminalAccessibilityAnnouncer.announce(
                    String(localized: "Remote file transfer complete", comment: "Remote handoff completion accessibility status")
                )
            } catch is CancellationError {
                return
            } catch let failure as RemoteHandoff.Failure {
                guard !Task.isCancelled, authorityIsCurrent() else { return }
                RemoteHandoff.failurePresenter(failure, originatingWindow)
            } catch let failure as RemoteHelperInstaller.Failure {
                guard !Task.isCancelled, authorityIsCurrent() else { return }
                RemoteHelperInstaller.presentFailure(failure, window: originatingWindow)
            } catch {
                guard !Task.isCancelled, authorityIsCurrent() else { return }
                RemoteHandoff.failurePresenter(.transferFailed, originatingWindow)
            }
        }
    }

    private func showHandoffProgress() -> NSProgressIndicator {
        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.setAccessibilityLabel(
            String(
                localized: "Preparing remote file transfer",
                comment: "Remote handoff initial progress status"
            ))
        addSubview(progressIndicator)
        NSLayoutConstraint.activate([
            progressIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            progressIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        progressIndicator.startAnimation(nil)
        return progressIndicator
    }

    private func isHandoffCurrent(_ authority: RemoteHandoff.Authority) -> Bool {
        guard
            self.runtime.cachedSurfaceView(for: authority.paneID) === self,
            self.surface != nil,
            let currentPane = self.sessionStore
                .session(id: authority.appSessionID)?
                .layout.pane(id: authority.paneID)
        else { return false }
        return RemoteHandoff.authorityMatches(authority, pane: currentPane)
    }

    private static func transferHandoff(
        _ source: RemoteHandoff.PreparedSource, authority: RemoteHandoff.Authority, window: @MainActor () -> NSWindow?,
        authorityIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> String? {
        let controlPath = AmxBackend.sshControlPath()
        let remoteHome = await GhosttySurfaceNSView.cachedRemoteHome(
            controlPath: controlPath,
            remote: authority.remote
        )
        try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
        guard let remoteHome,
            !UnicodeHygiene.containsUnsafePathScalars(remoteHome)
        else {
            throw RemoteHandoff.Failure.unsupportedHelper
        }
        let helperPath = BridgeAttachDecision.helperPath(remoteHome: remoteHome)
        guard
            try await prepareHandoff(
                authority, controlPath: controlPath, remoteHome: remoteHome, helperPath: helperPath, window: window(),
                authorityIsCurrent: authorityIsCurrent)
        else { return nil }
        let proposedDirectory = "~/.awesomux/handoffs/\(authority.terminalSessionID.rawValue)/"
        let approved = await RemoteHandoff.confirmationProvider(
            authority.remote,
            source.displayName,
            proposedDirectory,
            window()
        )
        try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
        guard approved else {
            TerminalAccessibilityAnnouncer.announce(
                String(localized: "Remote file transfer cancelled", comment: "Remote handoff cancellation accessibility status")
            )
            return nil
        }

        let receipt = try await RemoteHandoff.transfer(
            source: source,
            remote: authority.remote,
            controlPath: controlPath,
            helperPath: helperPath,
            sessionID: authority.terminalSessionID
        )
        try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
        guard
            let remotePath = RemoteHandoff.validatedReceiptPath(
                receipt,
                remoteHome: remoteHome,
                sessionID: authority.terminalSessionID,
                expectedBytes: source.byteCount
            )
        else {
            throw RemoteHandoff.Failure.unsafeResponse
        }

        return remotePath
    }

    private static func prepareHandoff(
        _ authority: RemoteHandoff.Authority, controlPath: String, remoteHome: String, helperPath: String,
        window originatingWindow: NSWindow?, authorityIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        let helperOutcome = try await RemoteHelperInstaller.prepareHandoffHelper(
            remote: authority.remote,
            controlPath: controlPath,
            remoteHome: remoteHome,
            helperPath: helperPath,
            window: originatingWindow,
            authorityIsCurrent: authorityIsCurrent
        )
        try RemoteHelperInstaller.checkAuthority(authorityIsCurrent)
        switch helperOutcome {
        case .readyToTransfer:
            return true
        case .retryPaste:
            return false
        case .cancelled:
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Remote helper installation cancelled",
                    comment: "Remote helper installation cancellation accessibility status")
            )
            return false
        }
    }
}
