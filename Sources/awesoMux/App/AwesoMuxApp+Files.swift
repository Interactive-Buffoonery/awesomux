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
            showEmptyLayoutAlert()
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
                }, message: layoutPresetFailureMessage,
                finish: { url in
                    saved = url
                    finish(url == nil ? .cancel : .OK)
                }
            ).dialogAppearance()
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

    private func showEmptyLayoutAlert() {
        showLayoutPresetAlert(
            title: String(
                localized: "No Layout to Save",
                comment: "Alert title when the workspace has no preset-eligible panes."),
            message: String(
                localized:
                    "This workspace has no local terminal panes, so there is no layout to save as a preset.",
                comment: "Alert text when the workspace has no preset-eligible panes."))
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
        default:
            return layoutDecodingFailureMessage(for: error)
        }
    }

    private func layoutDecodingFailureMessage(for error: Error) -> String {
        switch error {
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
}
