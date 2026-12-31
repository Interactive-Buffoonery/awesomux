import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceSettingsPane: View {
    @Environment(AppSettingsStore.self) var appSettingsStore

    @State private var draftDefaultGroup = ""
    @FocusState private var defaultGroupFocused: Bool
    @State var installedIDEs: [InstalledIDE] = []
    @State var ideReorder = IDEReorderSession()
    @State private var sshDestinationListKind: ManagedSSHOfferDestinationSheet.DestinationListKind?

    private var defaultGroup: String {
        appSettingsStore.workspaces.value.defaultGroup
    }

    private var openInIDEEnabled: Bool {
        appSettingsStore.workspaces.value.openInIDEEnabled
    }

    var idePriority: [String] {
        appSettingsStore.workspaces.value.defaultIDEPriority
    }

    var orderedInstalledIDEs: [InstalledIDE] {
        IDEChoice.ordered(installed: installedIDEs, priority: ideReorder.order ?? idePriority)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                index: 1,
                title: String(localized: "Defaults", comment: "Workspace settings title."),
                subtitle: String(
                    localized: "What awesoMux uses when you create a workspace without picking a group.",
                    comment: "Workspace settings subtitle.")
            ) {
                SettingsField(
                    label: String(localized: "Default group", comment: "Workspace settings label."),
                    hint: String(
                        localized: "Whitespace, control characters, and bidi overrides are normalized on commit.",
                        comment: "Workspace settings hint."),
                    isFirst: true,
                    // Without forwarding, VoiceOver names this field by its
                    // placeholder ("awesoMux"), not "Default group".
                    forwardsAccessibilityToControl: true
                ) {
                    TextField("awesoMux", text: $draftDefaultGroup)
                        .textFieldStyle(.roundedBorder)
                        .focused($defaultGroupFocused)
                        .onSubmit { commitDefaultGroup() }
                        .onChange(of: defaultGroupFocused) { _, focused in
                            if !focused { commitDefaultGroup() }
                        }
                        .frame(maxWidth: 280)
                }

                SettingsField(
                    label: String(localized: "Output marks needs attention", comment: "Workspace settings label."),
                    hint: String(
                        localized: "Inactive sessions that emit output get a needs-attention indicator in the sidebar.",
                        comment: "Workspace settings hint."),
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("Output marks needs attention", isOn: appSettingsStore.workspaces.binding(\.outputMarksNeedsAttention))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                SettingsField(
                    label: String(localized: "Confirm before closing workspaces with activity", comment: "Workspace settings label."),
                    hint: String(
                        localized:
                            "Ask before ⌘⇧W, the sidebar close button, or ⌘W on a workspace's last pane closes a workspace with active agent or terminal activity. Skipped when nothing's at risk. App quit (⌘Q) has its own prompt; ⌘W on any other pane uses the toggle below.",
                        comment: "Workspace settings hint."),
                    forwardsAccessibilityToControl: true,
                    // Deliberate: the toggle's own hint below spells the
                    // shortcuts out for speech ("Command-Shift-W", not "⌘⇧W").
                    // Forwarding the field's glyph-heavy hint would replace it.
                    forwardsHintToControl: false
                ) {
                    Toggle(
                        "Confirm before closing workspaces with activity",
                        isOn: appSettingsStore.workspaces.binding(\.confirmCloseWithRunningAgent)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityHint(
                        "Asks before Command-Shift-W, the sidebar close button, or Command-W on a workspace's last pane closes a workspace whose agent or shell is active. Skipped when nothing is at risk. Command-Q (app quit) has its own prompt. Command-W on any other pane uses the pane-confirmation toggle below."
                    )
                }

                SettingsField(
                    label: String(localized: "Confirm before closing panes with activity", comment: "Workspace settings label."),
                    hint: String(
                        localized:
                            "Ask before ⌘W closes a pane with running activity. On a workspace's last pane, this also gates the workspace-close prompt above.",
                        comment: "Workspace settings hint."),
                    forwardsAccessibilityToControl: true,
                    forwardsHintToControl: false
                ) {
                    Toggle(
                        "Confirm before closing panes with activity",
                        isOn: appSettingsStore.workspaces.binding(\.confirmPaneActionWithRunningAgent)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityHint(
                        "Asks before Command-W closes a pane whose agent or shell is active. Skipped when nothing is at risk. Command-W on a workspace's last pane closes the workspace; this toggle also gates that workspace-close prompt, in addition to the toggle above."
                    )
                }
            }

            openInIDESection
            managedSSHSection
        }
        .onDisappear { ideReorder.cancel() }
        .onChange(of: idePriority) { _, _ in ideReorder.cancel() }
        .task { await refreshInstalledIDEs() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            Task { await refreshInstalledIDEs() }
        }
        .onAppear {
            let normalized = WorkspaceConfig.normalizedDefaultGroup(defaultGroup)
            if normalized != defaultGroup {
                appSettingsStore.workspaces.update { workspaces in
                    workspaces.defaultGroup = normalized
                }
            }
            draftDefaultGroup = normalized
        }
        .onChange(of: defaultGroup) { _, newValue in
            if !defaultGroupFocused {
                draftDefaultGroup = newValue
            }
        }
        .sheet(item: $sshDestinationListKind) { listKind in
            ManagedSSHOfferDestinationSheet(listKind: listKind)
        }
    }

    private func commitDefaultGroup() {
        let committedGroup = WorkspaceConfig.normalizedDefaultGroup(draftDefaultGroup)
        appSettingsStore.workspaces.update { workspaces in
            workspaces.defaultGroup = committedGroup
        }
        draftDefaultGroup = committedGroup
    }

    @ViewBuilder
    private var openInIDESection: some View {
        SettingsSection(
            index: 2,
            title: String(localized: "Open in IDE", comment: "Workspace settings title."),
            subtitle: String(
                localized:
                    "Show editor choices in the path bar and set which editor opens by default. The top installed editor is used automatically.",
                comment: "Workspace settings subtitle.")
        ) {
            SettingsField(
                label: String(localized: "Show Open in IDE", comment: "Workspace settings label."),
                hint: String(
                    localized: "Adds editor choices in the path bar and the Open in IDE command.", comment: "Workspace settings hint."),
                isFirst: true,
                forwardsAccessibilityToControl: true
            ) {
                Toggle(
                    "Show Open in IDE",
                    isOn: appSettingsStore.workspaces.binding(\.openInIDEEnabled)
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }

            if openInIDEEnabled {
                if orderedInstalledIDEs.isEmpty {
                    noEditorsInstalledWarning
                }

                SettingsField(
                    label: String(localized: "Editor priority", comment: "Workspace settings label."),
                    hint: String(
                        localized: "Drag to reorder. The top installed editor opens by default.", comment: "Workspace settings hint.")
                ) {
                    idePriorityControl
                }
            }
        }
    }
}

extension WorkspaceSettingsPane {

    var managedSSHHelperNotice: some View {
        Label(
            "The helper won’t work for ordinary SSH connections. Remote agent status and file or Markdown handoff need a managed SSH workspace. The helper stays installed and still works when you use Connect via SSH or Make This Workspace Managed.",
            systemImage: "info.circle"
        )
        .font(.caption)
        .foregroundStyle(Color.awesoMux.text2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: Self.listMaxWidth, alignment: .leading)
        .padding(.vertical, 8)
    }

    var managedSSHIgnoredDestinationsControl: some View {
        sshDestinationsControl(
            rows: appSettingsStore.workspaces.value.managedSSHOfferIgnoredDestinations
                .map { (destination: $0, sessionName: nil) },
            emptyMessage: "No ignored destinations",
            listKind: .neverAsk
        )
    }

    var alwaysManagedDestinationsControl: some View {
        sshDestinationsControl(
            rows: ManagedSSHOfferPolicy.sortedAlwaysManagedEntries(
                in: appSettingsStore.workspaces.value
            ),
            emptyMessage: "No automatic destinations yet",
            listKind: .alwaysManage
        )
    }

    private func sshDestinationsControl(
        rows: [(destination: String, sessionName: String?)],
        emptyMessage: LocalizedStringKey,
        listKind: ManagedSSHOfferDestinationSheet.DestinationListKind
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if rows.isEmpty {
                Text(emptyMessage)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text3)
            } else {
                // Bounded, because an unbounded list pushed the two blanket
                // toggles out of one viewport — and they clear each other, so
                // flipping the lower one silently turned the upper one off
                // where the user could not see it happen.
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        // Keyed by destination, not by index: both lists hold
                        // unique destinations, and index identity made a
                        // removal animate as the last row vanishing while the
                        // rows above swapped text — on a destructive control
                        // with no undo.
                        ForEach(rows, id: \.destination) { row in
                            VStack(spacing: 0) {
                                if row.destination != rows.first?.destination {
                                    Rectangle()
                                        .fill(Color.awesoMux.border)
                                        .frame(height: 0.5)
                                }
                                sshDestinationRow(
                                    row.destination,
                                    sessionName: row.sessionName,
                                    listKind: listKind
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: Self.listMaxWidth, alignment: .leading)
                .frame(maxHeight: Self.listMaxHeight)
                .background(
                    RoundedRectangle(cornerRadius: AwRadius.button)
                        .fill(Color.awesoMux.surface.elevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: AwRadius.button)
                                .stroke(Color.awesoMux.border, lineWidth: 0.5)
                        )
                )
            }

            Button {
                // Presenting with `.sheet(item:)` — not a Bool flag plus a
                // separate list-kind `@State` — because setting both in one
                // action let the sheet content read the kind's stale default
                // and every add landed on the don't-ask list.
                sshDestinationListKind = listKind
            } label: {
                Label(listKind.addButtonTitle, systemImage: "plus")
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sshDestinationRow(
        _ destination: String,
        sessionName: String?,
        listKind: ManagedSSHOfferDestinationSheet.DestinationListKind
    ) -> some View {
        HStack(spacing: 8) {
            // Not `.accessibilityElement(children: .combine)` on the row: that
            // folds the remove button into the label and costs it its own
            // focus. Naming the list on the text is what linear traversal
            // needed — two lists of identical destinations that mean opposite
            // things.
            Text(destination)
                .awFont(AwFont.Mono.body)
                .foregroundStyle(Color.awesoMux.text)
                .lineLimit(1)
                // Middle truncation keeps the host visible, which is the half
                // that identifies what was granted.
                .truncationMode(.middle)
                .help(destination)
                .accessibilityLabel(listKind.rowAccessibilityLabel(destination: destination))

            if let sessionName {
                Text(sessionName)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel(
                        String(
                            localized: "Remote session \(sessionName)",
                            comment: "Accessibility label for the remote session name on an always-managed SSH row"
                        )
                    )
            }

            Spacer(minLength: 8)

            Button {
                appSettingsStore.workspaces.update {
                    switch listKind {
                    case .neverAsk:
                        ManagedSSHOfferPolicy.removeIgnoredDestination(destination, from: &$0)
                    case .alwaysManage:
                        ManagedSSHOfferPolicy.removeAlwaysManagedDestination(destination, from: &$0)
                    }
                }
                // The row and its focused button both vanish; without this
                // nothing tells a screen-reader user which list they just
                // edited, on a control with no undo.
                TerminalAccessibilityAnnouncer.announce(
                    listKind.removedAnnouncement(destination: destination)
                )
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.awesoMux.text3)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(listKind.removeAccessibilityLabel(destination: destination))
            .accessibilityLabel(listKind.removeAccessibilityLabel(destination: destination))
        }
        .padding(.horizontal, 10)
        // `minHeight`, not `height`: the destination text scales with Dynamic
        // Type and the app's own text-scale factor, and a hard 34pt clipped it.
        .frame(minHeight: Self.rowHeight)
    }
}
