import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {

    var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let pane = session.activePane,
                pane.remotePresentationHost != nil,
                pane.remoteConnectionHealth == .possiblyStale
            {
                Label {
                    Text(
                        String(
                            localized:
                                "SSH connection may be interrupted. Input and output may pause until SSH recovers or reports failure.",
                            comment: "Visible warning after a network change or wake; SSH has not confirmed a disconnect"
                        )
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.awesoMux.text)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color.awesoMux.yellow)
                        .accessibilityHidden(true)
                }
                .awFont(AwFont.Interface.body)
            }
            if let context = session.activePane?.remoteFileContext, let pane = session.activePane, let sessionStore {
                HStack {
                    Text(
                        String(
                            localized: "Remote files: \(context.target.sshDestination) · \(context.baseDirectory)",
                            comment: "Active pane remote file context: SSH destination followed by remote base directory")
                    )
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(String(localized: "Edit", comment: "Edit the active pane remote file context")) {
                        RemoteFileContextEditor.shared.present(sessionID: session.id, paneID: pane.id, store: sessionStore)
                    }.accessibilityLabel(
                        String(localized: "Edit Remote File Context", comment: "Accessibility label for editing remote file context"))
                    Button(String(localized: "Clear", comment: "Clear the active pane remote file context")) {
                        sessionStore.setRemoteFileContext(
                            nil, sessionID: session.id, paneID: pane.id, expectedTerminalSessionID: pane.terminalSessionID)
                    }.accessibilityLabel(
                        String(localized: "Clear Remote File Context", comment: "Accessibility label for clearing remote file context"))
                }.awFont(AwFont.Interface.body)
            }
            HStack(spacing: 8) {
                if let remoteHost = model.remoteHost {
                    // Remote (SSH) session: the local cwd/git affordances would point
                    // at the wrong machine, so show the remote host and reported path.
                    remoteIndicator(host: remoteHost)
                    Spacer(minLength: 8)
                } else {
                    localContent
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // minHeight (not a fixed height) so the row grows with Dynamic Type
        // instead of clipping the scaling path/branch text at large sizes; it
        // still reads as the shared bottom-chrome height at default sizes.
        .frame(minHeight: AwSpacing.footerChrome)
        .background {
            Color.awesoMux.surface.chrome
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color.awesoMux.border2)
                        .frame(height: 0.5)
                }
        }
        .onChange(of: menuDismissKey) {
            presentedMenu = nil
            // A pane switch, workspace switch, or same-pane `cd` (all folded
            // into `menuDismissKey`, per its own doc comment) invalidates any
            // branch-menu lookup in flight against the OLD pane/repo.
            branchMenuLoad.invalidate()
        }
        .onChange(of: presentedMenu) { _, newValue in
            // Covers the menu-ABA case `toggleBranchMenu()`'s own guard can't
            // see: nil → open → nil (or a re-open) during the await. Any
            // path-bar menu change means the world the pending lookup was
            // snapshotted against no longer holds, so invalidate
            // unconditionally.
            branchMenuLoad.invalidate()

            // A local event monitor handles Escape whether keyboard focus is
            // in the terminal or on a path-bar button. It runs only while a
            // menu is open, so other Escape presses still reach the terminal.
            if newValue != nil {
                escapeMonitor.start { presentedMenu = nil }
            } else {
                escapeMonitor.stop()
            }
        }
        .onDisappear {
            // Prompt teardown when the path bar unmounts with a menu open;
            // the monitor's `isolated deinit` is the backstop for teardowns
            // where SwiftUI skips this callback.
            branchMenuLoad.invalidate()
            escapeMonitor.stop()
        }
    }

    private func remoteIndicator(host: String) -> some View {
        let copy = Self.remoteIndicatorCopy(
            host: host,
            health: model.remoteConnectionHealth,
            isExpanded: presentedMenu == .remoteStatus
        )
        return Button {
            toggleRemoteStatusMenu()
        } label: {
            remoteIndicatorLabel(host: host, copy: copy)
        }
        .buttonStyle(.plain)
        .help(remotePathHelp(connectionHelp: copy.help))
        .contextMenu {
            Button(String(localized: "Copy Path")) {
                copyRemotePath()
            }
            .disabled(model.copyPath.isEmpty)
        }
        .accessibilityActions {
            if !model.copyPath.isEmpty {
                Button(String(localized: "Copy Path")) {
                    copyRemotePath()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(copy.accessibilityLabel)
        .accessibilityValue(
            model.copyPath.isEmpty
                ? copy.accessibilityValue
                : "\(copy.accessibilityValue), \(TerminalAccessibilityPathFormatter.sanitizedForSpeech(model.copyPath))"
        )
        .accessibilityHint(copy.accessibilityHint)
        .overlay(alignment: .bottomLeading) {
            if presentedMenu == .remoteStatus {
                VStack(alignment: .leading, spacing: 0) {
                    RemoteStatusMenu(
                        message: remotePathHelp(connectionHelp: copy.help),
                        accent: Color.awesoMux.accent(accent)
                    )

                    Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                }
                .zIndex(1)
            }
        }
        .zIndex(presentedMenu == .remoteStatus ? 1 : 0)
    }

    private func remoteIndicatorLabel(host: String, copy: RemoteIndicatorCopy) -> some View {
        HStack(spacing: 6) {
            Image(systemName: copy.icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(copy.health == .possiblyStale ? Color.awesoMux.yellow : Color.awesoMux.text3)
                .accessibilityHidden(true)

            Text(host)
                .awFont(AwFont.Mono.meta).fontWeight(.semibold)
                .foregroundStyle(Color.awesoMux.text2)
                .lineLimit(1)
                .truncationMode(.middle)

            if !model.copyPath.isEmpty {
                Text(model.path)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.titlebarText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(minHeight: 24)
        .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
    }

    private func copyRemotePath() {
        guard model.remoteHost != nil, !model.copyPath.isEmpty else { return }
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(model.copyPath, forType: .string) {
            TerminalAccessibilityAnnouncer.announce(
                String(localized: "Could not copy the remote path.")
            )
        }
    }

    private func remotePathHelp(connectionHelp: String) -> String {
        guard !model.copyPath.isEmpty else {
            return "\(connectionHelp)\n\(String(localized: "Remote working directory unavailable."))"
        }
        let pathHelp = String(
            localized: "Last reported remote directory: \(model.copyPath). The report may be from an earlier SSH connection.",
            comment: "Help for the cached remote working directory shown in the path bar"
        )
        return "\(connectionHelp)\n\(pathHelp)"
    }

    private func toggleRemoteStatusMenu() {
        presentedMenu = presentedMenu == .remoteStatus ? nil : .remoteStatus
    }

    private nonisolated static func remoteAccessibility(isExpanded: Bool) -> (String, String) {
        let accessibilityValue =
            isExpanded
            ? String(
                localized: "Expanded",
                comment: "VoiceOver state for visible remote connection details"
            )
            : String(
                localized: "Collapsed",
                comment: "VoiceOver state for hidden remote connection details"
            )
        let accessibilityHint =
            isExpanded
            ? String(
                localized: "Hides remote connection details",
                comment: "VoiceOver hint for an expanded remote connection details button"
            )
            : String(
                localized: "Shows remote connection details",
                comment: "VoiceOver hint for a collapsed remote connection details button"
            )

        return (accessibilityValue, accessibilityHint)
    }

    private nonisolated static func remoteIndicatorCopy(
        host: String,
        health: RemoteConnectionHealth,
        isExpanded: Bool
    ) -> RemoteIndicatorCopy {
        let (accessibilityValue, accessibilityHint) = remoteAccessibility(isExpanded: isExpanded)
        return switch health {
        case .active:
            RemoteIndicatorCopy(
                health: health,
                icon: "network",
                help: String(
                    localized: "Remote session on \(host). Local Path Bar features (git and reveal) are unavailable over SSH.",
                    comment: "Help for a remote path-bar button; the argument is the SSH host"
                ),
                accessibilityLabel: String(
                    localized: "Remote session on \(host)",
                    comment: "VoiceOver label for a remote path-bar button; the argument is the SSH host"
                ),
                accessibilityValue: accessibilityValue,
                accessibilityHint: accessibilityHint
            )
        case .possiblyStale:
            RemoteIndicatorCopy(
                health: health,
                icon: "exclamationmark.triangle",
                help: String(
                    localized: "Network changed; the SSH session on \(host) may be disconnected until SSH recovers or reports failure.",
                    comment: "Warning for a possibly stale remote path-bar button; the argument is the SSH host"
                ),
                accessibilityLabel: String(
                    localized: "Possibly stale remote session on \(host)",
                    comment: "VoiceOver label for a possibly stale remote path-bar button; the argument is the SSH host"
                ),
                accessibilityValue: accessibilityValue,
                accessibilityHint: accessibilityHint
            )
        }
    }
}
