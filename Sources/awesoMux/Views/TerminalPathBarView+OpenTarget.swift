import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {

    var pathButton: some View {
        Button {
            handleOpenTargetClick()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.aw.text3)
                    .accessibilityHidden(true)

                Text(model.project)
                    .awFont(AwFont.Mono.meta).fontWeight(.semibold)
                    .foregroundStyle(Color.aw.text2)
                    .lineLimit(1)
                    .layoutPriority(1)

                if !model.path.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color.aw.textFaint)
                        .accessibilityHidden(true)

                    Text(model.path)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.aw.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(0)
                }

                Rectangle()
                    .fill(Color.aw.textFaint.opacity(0.65))
                    .frame(width: 0.5, height: 12)
                    .accessibilityHidden(true)

                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.aw.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(minHeight: 24)
            .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
        }
        .buttonStyle(TerminalPathButtonStyle())
        .help(
            model.revealURL == nil
                ? "Working directory unavailable"
                : "Open workspace options. Command-click to reveal in Finder."
        )
        .accessibilityLabel(model.accessibilityLabel)
        .accessibilityHint(
            model.revealURL == nil
                ? "Working directory is unavailable."
                : "Opens workspace options. Command-click to reveal in Finder."
        )
        .disabled(model.revealURL == nil)
        // Copy lives in the context menu visually, but VoiceOver / keyboard
        // users can't reliably summon that — expose it as a first-class
        // accessibility action too.
        .accessibilityAction(named: "Copy Path") {
            copyPath()
        }
        .accessibilityAction(named: "Reveal in Finder") {
            revealInFinder()
        }
        .accessibilityActions {
            if let openInIDE, canOpenInIDE {
                Button("Open in IDE") {
                    openInIDE()
                }
            }
        }
        .contextMenu {
            Button {
                revealInFinder()
            } label: {
                Label("Reveal in Finder", systemImage: "finder")
            }
            .disabled(model.revealURL == nil)

            Button {
                copyPath()
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }

            if let openInIDE, canOpenInIDE {
                Button {
                    openInIDE()
                } label: {
                    Label("Open in IDE…", systemImage: "curlybraces.square")
                }
            }
        }
    }

    var orderedInstalledIDEs: [InstalledIDE] {
        IDEChoice.ordered(installed: installedIDEs, priority: idePriority)
    }

    private func handleOpenTargetClick() {
        switch PathBarOpenTargetAction.forClick(modifierFlags: NSEvent.modifierFlags) {
        case .showMenu:
            Task { await toggleOpenTargetMenu() }
        case .revealInFinder:
            revealInFinder()
        }
    }

    @MainActor
    private func toggleOpenTargetMenu() async {
        if presentedMenu == .openTarget {
            presentedMenu = nil
            return
        }
        await presentOpenTargetMenu()
    }

    @MainActor
    private func presentOpenTargetMenu() async {
        revealURLForOpenMenu = model.revealURL
        copyPathForOpenMenu = model.copyPath
        ideTargetURLForOpenMenu = nil
        guard canOpenInIDE else {
            installedIDEs = []
            presentedMenu = .openTarget
            return
        }

        let model = model
        let activeWorkingDirectory = session.activePane?.workingDirectory ?? session.workingDirectory
        let priority = idePriority
        let openTargets = await Task.detached(priority: .utility) {
            let targetURL = IDEOpenTarget.targetURL(
                from: model,
                activeWorkingDirectory: activeWorkingDirectory
            )
            let installedIDEs =
                targetURL.map { _ in
                    InstalledIDEDiscovery.installed(extraBundleIdentifiers: priority)
                } ?? []
            return (targetURL, installedIDEs)
        }.value

        guard let targetURL = openTargets.0 else {
            installedIDEs = []
            presentedMenu = .openTarget
            return
        }

        ideTargetURLForOpenMenu = targetURL
        installedIDEs = openTargets.1
        presentedMenu = .openTarget
    }

}
extension TerminalPathBarView: Equatable {
    /// Compare every external input that changes the bar, its actions, or a
    /// task ID. SwiftUI checks equality before `body` computes the resolve,
    /// menu, HEAD-watch and bridge-poll keys. A missing input can silently
    /// freeze the bar or leave a task running for the wrong pane.
    ///
    /// In particular, `bridgePollKey` must see the transition from empty
    /// to established metadata after first render, and a replacement AMX
    /// session on the same pane. Include the displayed cwd here even though
    /// `bridgePollKey` omits it to avoid restarting on its own write-back.
    ///
    /// Keep the active pane's title for title-driven resolution. Reading every
    /// pane's title would refresh the bar on background spinner updates.
    /// Compare the active pane ID for closures that capture it. Local
    /// `@State` changes already invalidate the view.
    nonisolated private var renderKey: RenderKey {
        let pane = session.activePane
        return RenderKey(
            sessionID: session.id,
            activePaneID: pane?.id,
            activePaneTerminalSessionID: pane?.terminalSessionID,
            isActivePaneBridgeEstablished: pane?.terminalBackendMetadata
                == AmxBackend.establishedSessionMetadata,
            sessionWorkingDirectory: session.workingDirectory,
            activePaneWorkingDirectory: pane?.workingDirectory,
            executionPlan: pane?.executionPlan ?? .local,
            remoteHost: pane?.remotePresentationHost,
            observedRemoteHost: pane?.remoteHost,
            remoteFileContext: pane?.remoteFileContext,
            remoteWorkingDirectory: pane?.remoteWorkingDirectory,
            remoteConnectionHealth: pane?.remoteConnectionHealth ?? .active,
            activeAgentKind: session.activeAgentKind,
            workspaceTitle: displayedWorkspaceTitle,
            activePaneTitle: displayedActivePaneTitle,
            isCommandBridgeEnabled: isCommandBridgeEnabled,
            isOpenInIDEEnabled: isOpenInIDEEnabled,
            idePriority: idePriority,
            // Read through the wrapper storage: the `presentedMenu` accessor is
            // main-actor isolated, and this key feeds a nonisolated `==`.
            presentedMenu: _presentedMenu.wrappedValue,
            isWindowActive: isWindowActive,
            accent: accent
        )
    }

    fileprivate struct RenderKey: Equatable {
        let sessionID: TerminalSession.ID
        let activePaneID: TerminalPane.ID?
        /// `bridgePollKey` field. The AMX session the cwd poll queries; a
        /// same-pane replacement swaps it without moving `activePaneID`.
        let activePaneTerminalSessionID: TerminalSessionID?
        /// `bridgePollKey` field. The poll's start guard, and the one that
        /// flips AFTER first render — see `renderKey`'s doc comment.
        let isActivePaneBridgeEstablished: Bool
        /// The fallback `resolveKey`, `menuDismissKey`, and the IDE target all
        /// use when the active pane has no cwd of its own.
        let sessionWorkingDirectory: String
        let activePaneWorkingDirectory: String?
        let executionPlan: PaneExecutionPlan
        let remoteHost: String?
        let observedRemoteHost: String?
        let remoteFileContext: RemoteFileContext?
        /// Runtime-observed remote cwd drives the displayed and copied path even
        /// when the remote host remains unchanged.
        let remoteWorkingDirectory: String?
        /// Drives the remote indicator's icon/copy AND the spoken
        /// `PathBarExecutionAnnouncement` transition.
        let remoteConnectionHealth: RemoteConnectionHealth
        /// Gates whether the PR / CI / branch foldouts may TYPE a command into
        /// the pane. A shell→agent transition that skipped the gate would keep
        /// offering to inject into an agent's stdin.
        let activeAgentKind: AgentKind
        let workspaceTitle: String
        let activePaneTitle: String
        let isCommandBridgeEnabled: Bool
        let isOpenInIDEEnabled: Bool
        let idePriority: [String]
        /// The `@Binding`'s VALUE: the parent owns the presented-menu state, so
        /// without this the foldouts would never open (the parent re-creates this
        /// view, the gate compares equal, and `body` never re-runs).
        let presentedMenu: PathBarMenu?
        let isWindowActive: Bool
        let accent: AwAccent
    }

    nonisolated static func == (lhs: TerminalPathBarView, rhs: TerminalPathBarView) -> Bool {
        lhs.renderKey == rhs.renderKey
    }
}
