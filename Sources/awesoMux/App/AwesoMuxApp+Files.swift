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
    // MARK: - Layout presets

    /// Resolve save/apply/list from the active pane's live-validated cwd, as
    /// shown in the path bar, falling back to the session's declared cwd.
    /// A default-cwd session must not anchor presets somewhere the user cannot see.
    ///
    /// Exclude remote execution plans: a remote workingDirectory may coincidentally
    /// exist locally and anchor presets in an unrelated local repository.
    func layoutPresetAnchorDirectory(for session: TerminalSession) -> String {
        let activeLocalDirectory: String? = session.activePane.flatMap { pane in
            guard pane.executionPlan.remoteTarget == nil else { return nil }
            return pane.workingDirectory
        }
        return WorkingDirectoryValidator.firstValidatedReportedDirectory(from: [
            activeLocalDirectory,
            session.workingDirectory,
        ]) ?? session.workingDirectory
    }

    func saveLayoutPresetForSelectedWorkspace() {
        guard !isAnySheetPresented, let selected = sessionStore.selectedSession else { return }

        appDelegate.surfacePrimaryWindowIfNotVisible()
        saveLayoutPreset(for: selected, anchorDirectory: layoutPresetAnchorDirectory(for: selected))
    }

    func saveLayoutPreset(for selected: TerminalSession, anchorDirectory: String) {
        guard let parent = AppDialog.primary, sessionStore.session(id: selected.id) != nil else { return }
        guard let intent = selected.layout.layoutIntent else {
            showLayoutPresetAlert(
                title: String(
                    localized: "No Layout to Save",
                    comment: "Alert title when the workspace has no preset-eligible panes."),
                message: String(
                    localized:
                        "This workspace has no local terminal panes, so there is no layout to save as a preset.",
                    comment: "Alert text when the workspace has no preset-eligible panes."))
            return
        }

        // Resolve the destination BEFORE asking for a name, so the dialog can
        // say exactly where the file will land — the root can differ from
        // where the user assumes (default-cwd sessions, worktrees).
        guard let projectRoot = LayoutPresetStore.projectRoot(forWorkingDirectory: anchorDirectory)
        else {
            showLayoutPresetAlert(
                title: String(
                    localized: "Could Not Save Preset",
                    comment: "Alert title when saving a layout preset fails."),
                message: String(
                    localized: "The workspace's project folder could not be found.",
                    comment: "Failure reason when the layout preset project root cannot be resolved."))
            return
        }
        let destinationDirectory =
            projectRoot
            .appendingPathComponent(".awesomux/layouts", isDirectory: true)

        let title = String(localized: "Save Layout as Preset")
        var saved: URL?
        let panel = AwModal(title: title) { finish in
            LayoutPresetSheet(
                destination: destinationDirectory,
                save: { name, replace in
                    guard sessionStore.session(id: selected.id) != nil else { throw LayoutPresetStore.PresetError.rootUnavailable }
                    return try LayoutPresetStore.save(
                        intent, named: name, forWorkingDirectory: anchorDirectory,
                        replaceExisting: replace, expectedRoot: projectRoot)
                }, message: layoutPresetFailureMessage
            ) { url in
                saved = url
                finish(url == nil ? .cancel : .OK)
            }.dialogAppearance()
        }
        panel.attach(to: parent) { response in
            guard response == .OK, let saved else { return }
            AppDialog.notice(
                String(localized: "Preset Saved"), saved.path, in: parent,
                actionTitle: String(localized: "Reveal in Finder")
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            }
        }
    }

    func applyLayoutPresetViaPicker() {
        guard !isAnySheetPresented, let selected = sessionStore.selectedSession else { return }
        appDelegate.surfacePrimaryWindowIfNotVisible()
        let anchor = layoutPresetAnchorDirectory(for: selected)
        let sessionID = selected.id
        let names = LayoutPresetStore.listPresetNames(forWorkingDirectory: anchor)
        Task { @MainActor in
            guard
                let index = await AppDialog.choose(
                    title: String(localized: "Apply Layout Preset"),
                    detail: names.isEmpty
                        ? String(localized: "No presets were found under .awesomux/layouts for this project.")
                        : String(localized: "The preset opens as a new workspace in this project."),
                    rows: names.map { DialogChoice(name: $0) },
                    action: names.isEmpty ? String(localized: "Save Layout as Preset…") : String(localized: "Apply")
                )
            else { return }
            if names.isEmpty {
                saveLayoutPreset(for: selected, anchorDirectory: anchor)
            } else if names.indices.contains(index) {
                applyLayoutPreset(named: names[index], sessionID: sessionID, anchorDirectory: anchor)
            }
        }
    }

    /// `sessionID` and `anchorDirectory` are a snapshot taken by the caller at
    /// listing time (palette row build, or picker presentation) — never
    /// recomputed from `sessionStore.selectedSession` here. Recomputing would
    /// reintroduce the staleness this is guarding against: the session the
    /// user picked from could differ from whatever is selected by the time
    /// this runs, silently loading a same-named preset from another project.
    func applyLayoutPreset(named name: String, sessionID: TerminalSession.ID, anchorDirectory: String) {
        guard let selected = sessionStore.session(id: sessionID) else { return }
        let workingDirectory = anchorDirectory

        do {
            let intent = try LayoutPresetStore.load(
                named: name,
                forWorkingDirectory: workingDirectory
            )
            let layout = intent.materialize(workingDirectory: workingDirectory)
            let session = TerminalSession(
                title: name,
                workingDirectory: workingDirectory,
                isTitleUserEdited: true,
                layout: layout
            )
            // New workspace lands next to the one it was applied from; the
            // default group is only a fallback for a groupless edge state.
            let groupName =
                sessionStore.groups.first { group in
                    group.sessions.contains { $0.id == selected.id }
                }?.name ?? appSettingsStore.workspaces.value.defaultGroup
            sessionStore.insertSession(session, groupName: groupName)
            appDelegate.surfacePrimaryWindow()
            postAccessibilityAnnouncement(
                String(
                    localized: "Applied layout preset \(name)",
                    comment: "VoiceOver announcement after applying a layout preset."))
        } catch {
            showLayoutPresetAlert(
                title: String(
                    localized: "Could Not Apply Preset",
                    comment: "Alert title when applying a layout preset fails."),
                message: layoutPresetFailureMessage(for: error))
        }
    }

    private func showLayoutPresetAlert(title: String, message: String) {
        AppDialog.notice(title, message)
    }

    private func layoutPresetFailureMessage(for error: Error) -> String {
        switch error {
        case LayoutPresetStore.PresetError.invalidName:
            return String(
                localized: "The preset name is not valid.",
                comment: "Failure reason for an invalid layout preset name.")
        case LayoutPresetStore.PresetError.rootUnavailable:
            return String(
                localized: "The workspace's project folder could not be found.",
                comment: "Failure reason when the layout preset project root cannot be resolved.")
        case LayoutPresetStore.PresetError.directoryUnavailable:
            return String(
                localized:
                    "The .awesomux/layouts folder is missing or is not a plain folder. Symbolic links are not followed.",
                comment: "Failure reason when the layout preset folder is unusable.")
        case LayoutPresetStore.PresetError.notARegularFile:
            return String(
                localized: "The preset is not a plain file. Symbolic links are not followed.",
                comment: "Failure reason when a layout preset is not a regular file.")
        case LayoutPresetStore.PresetError.fileTooLarge:
            return String(
                localized: "The preset file is too large to be a layout preset.",
                comment: "Failure reason when a layout preset file exceeds the size cap.")
        case LayoutPresetStore.PresetError.nestingTooDeep:
            return String(
                localized: "The preset file is nested too deeply to be a valid layout.",
                comment: "Failure reason when a layout preset file fails the nesting scan.")
        case let WorkspaceLayoutPresetError.unsupportedVersion(version):
            return String(
                localized:
                    "The preset uses format version \(version), which this version of awesoMux does not support.",
                comment: "Failure reason for an unsupported layout preset format version.")
        case WorkspaceLayoutPresetError.layoutTooDeep:
            return String(
                localized: "The preset's layout has more nested splits than awesoMux supports.",
                comment: "Failure reason when a layout preset exceeds the split depth cap.")
        case WorkspaceLayoutPresetError.tooManyTerminals:
            return String(
                localized: "The preset's layout has more terminals than awesoMux supports.",
                comment: "Failure reason when a layout preset exceeds the terminal count cap.")
        case is DecodingError:
            return String(
                localized: "The preset file could not be read as a layout preset.",
                comment: "Failure reason for a malformed layout preset file.")
        default:
            return error.localizedDescription
        }
    }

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
