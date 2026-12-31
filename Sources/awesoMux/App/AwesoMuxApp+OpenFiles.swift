import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    func setRemoteFileContext() {
        guard !isAnySheetPresented, let session = sessionStore.selectedSession,
            let pane = session.activePane
        else { return }
        RemoteFileContextEditor.shared.present(sessionID: session.id, paneID: pane.id, store: sessionStore)
    }

    /// File → Open Markdown, ⌘O and the palette share this routing.
    /// Remote paths belong to the SSH host. Use the remote prompt or
    /// authorization flow so the local file picker never interprets them.
    func openMarkdownFile() {
        healSheetWedgeBeforeGatedCommand()
        guard let session = sessionStore.selectedSession else {
            return
        }
        let context = RemoteMarkdownTypedPathOpen.context(for: session)
        if let tab = session.layout.firstDocumentGroup?.selectedTab,
            tab.remoteReadPolicy == .confirmationRequired,
            let tabTarget = tab.remoteResourceIdentity?.remoteTarget,
            case .remote(let target, _) = context, target == tabTarget
        {
            openConfirmedRemoteMarkdown(in: session, document: tab)
            return
        }
        if let pane = session.activePane, pane.executionPlan == .local,
            RemoteMarkdownReadRouting.isRemoteFileContext(pane),
            session.layout.firstDocumentGroup?.selectedTab == nil
        {
            openConfirmedRemoteMarkdown(in: session, document: nil)
            return
        }
        switch context {
        case .remote(let target, let associatedPaneID):
            guard !isAnySheetPresented else { return }
            remoteMarkdownPathOpenRequest = RemoteMarkdownPathOpenRequest(
                sessionID: session.id,
                target: target,
                associatedPaneID: associatedPaneID,
                origin: RemoteMarkdownTypedPathOpen.submissionOrigin(
                    sessionID: session.id, paneID: associatedPaneID, store: sessionStore, target: target)
            )
        case .local:
            openLocalMarkdownFilePanel()
        }
    }

    private func openConfirmedRemoteMarkdown(in session: TerminalSession, document: DocumentPane?) {
        guard !isAnySheetPresented,
            let captured = RemoteMarkdownTypedPathOpen.submissionOrigin(
                sessionID: session.id, paneID: document?.associatedTerminalPaneID ?? session.activePaneID, store: sessionStore
            )
        else { return }
        let progressOrigin: RemoteMarkdownFetchProgressCoordinator.Origin
        if document != nil {
            progressOrigin = .document
        } else {
            guard let paneID = captured.paneID else { return }
            progressOrigin = .surface(paneID: paneID)
        }
        Task { @MainActor in
            guard let read = await RemoteMarkdownReadRouting.authorize(path: "", origin: captured, store: sessionStore),
                let prepared = RemoteMarkdownTypedPathOpen.prepareLoadingIfValid(
                    typedPath: read.reference.remotePath, target: read.attempt.target, sessionID: session.id,
                    sessionStore: sessionStore, capturedOrigin: captured, authorizedRead: read,
                    origin: progressOrigin,
                    overlayIdentity: document?.remoteResourceIdentity
                ),
                let tabID = await RemoteMarkdownTypedPathOpen.open(
                    typedPath: read.reference.remotePath, target: read.attempt.target, in: session.id,
                    associatedWith: captured.paneID, sessionStore: sessionStore, preparedOpen: prepared
                )
            else { return }
            documentTabActions.requestFocus(for: tabID, in: session.id)
        }
    }

    private func openLocalMarkdownFilePanel() {
        guard sessionStore.selectedSession != nil else {
            return
        }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            UTType(filenameExtension: "md"),
            UTType(filenameExtension: "markdown"),
        ].compactMap { $0 }
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = selectedMarkdownOpenDirectoryURL()

        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let tabID = sessionStore.openDocumentPane(fileURL: url),
            let sessionID = sessionStore.selectedSessionID
        else { return }
        documentTabActions.requestFocus(for: tabID, in: sessionID)
    }

    func requestViewFiles() {
        guard !isAnySheetPresented, let session = sessionStore.selectedSession else { return }
        if let group = session.layout.firstDocumentGroup {
            if group.isBrowserOnly {
                documentTabActions.requestFileBrowser(
                    in: session.id,
                    groupID: group.id,
                    documentID: nil
                )
                return
            }
            guard let document = group.selectedTab, document.isEditable else { return }
            documentTabActions.requestFileBrowser(
                in: session.id,
                groupID: group.id,
                documentID: document.id
            )
            return
        }
        guard
            sessionStore.openFileBrowser(in: session.id),
            let group = sessionStore.session(id: session.id)?.layout.firstDocumentGroup,
            group.isBrowserOnly
        else {
            return
        }
        documentTabActions.requestFileBrowser(
            in: session.id,
            groupID: group.id,
            documentID: nil
        )
    }

    private func selectedMarkdownOpenDirectoryURL() -> URL? {
        guard let selectedSession = sessionStore.selectedSession else {
            return nil
        }

        let validated = WorkingDirectoryValidator.firstValidatedReportedDirectory(from: [
            selectedSession.activePane?.workingDirectory,
            selectedSession.workingDirectory,
        ])
        return validated.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Reloads terminal settings once at a time and reports sanitized diagnostics.
    func reloadGhosttyConfiguration() {
        guard !isConfigurationReloadInProgress else { return }
        isConfigurationReloadInProgress = true
        defer { isConfigurationReloadInProgress = false }
        let title = String(localized: "Reload Ghostty Configuration")
        let message: String
        let details: String
        switch ghosttyRuntime.reloadGhosttyConfiguration() {
        case .applied(let diagnostics) where diagnostics.isEmpty:
            message = String(localized: "Ghostty configuration reloaded.")
            let toastID = UUID()
            quickRunToast = QuickRunToast(
                id: toastID, command: title, output: message,
                state: .notice(kicker: String(localized: "Done"))
            )
            scheduleQuickRunToastDismissal(id: toastID)
            appDelegate.surfacePrimaryWindow()
            TerminalAccessibilityAnnouncer.announce(message)
            return
        case .applied(let diagnostics):
            message = String(localized: "Ghostty configuration reloaded with warnings. Valid settings were applied.")
            details = diagnostics.map { diagnostic in
                String(diagnostic.unicodeScalars.filter { !UnicodeHygiene.isUnsafeAlertBodyScalar($0) })
            }.joined(separator: "\n")
        case .unavailable:
            message = String(localized: "Could not reload Ghostty configuration.")
            details = String(localized: "The terminal runtime is not available.")
        case .unableToBuild:
            message = String(localized: "Could not reload Ghostty configuration.")
            details = String(localized: "The required awesoMux configuration could not be rebuilt. Your running configuration was kept.")
        }
        AppDialog.notice(message, details)
    }

    func openSettingsWindow(section: SettingsSectionID? = nil, host: String? = nil) {
        guard let openWindowAction else {
            assertionFailure("Open Settings requested before openWindow action was captured.")
            NSSound.beep()
            return
        }

        if let section { settingsSectionRequest.request(section, host: host) }
        openWindowAction(id: AwesoMuxSceneID.settings)
    }

    func openPrimaryWindow() {
        guard let openWindowAction else {
            assertionFailure("Open primary window requested before openWindow action was captured.")
            NSSound.beep()
            return
        }

        // `Window(id:)` is singleton by id, so rapid Dock actions may safely ask
        // SwiftUI to open the same primary scene while the first request mounts.
        openWindowAction(id: AwesoMuxSceneID.primary)
    }
}
