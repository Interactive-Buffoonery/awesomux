import AwesoMuxConfig
import AppKit
import DesignSystem
import SwiftUI

// MARK: - AgentPluginFolderSection

/// Status, actions, guidance, and diagnostics for one provider config folder.
/// Each folder keeps its own confirmation sheet.
struct AgentPluginFolderSection: View {
    let state: AgentPluginCardState
    let isEnabled: Bool
    let showsFolderHeader: Bool
    var confirmation: (AgentPluginAction) -> AgentPluginConfirmation
    var onConfirmedAction: (AgentPluginAction) -> Void
    var onCheckStatus: () -> Void
    var onCancel: () -> Void
    var onForget: () -> Void

    @State private var pendingConfirmation: AgentPluginConfirmation?
    @State private var diagnosticsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsFolderHeader {
                folderHeader
            }
            actionRow
            guidanceRow
            if state.diagnostics != nil {
                diagnosticsDisclosure
            }
        }
        .accessibilityElement(children: .contain)
        .onChange(of: state.diagnostics) { _, _ in
            // A fresh (or cleared) diagnostic starts collapsed so a later failure
            // can't auto-reveal a different error's expanded contents.
            diagnosticsExpanded = false
        }
        .sheet(isPresented: confirmationBinding) {
            if let payload = pendingConfirmation {
                DecisionSheet(
                    title: payload.title, detail: payload.message,
                    action: confirmActionLabel(payload.action),
                    destructive: confirmRole(payload.action) == .destructive,
                    cancel: { pendingConfirmation = nil },
                    accept: {
                        pendingConfirmation = nil
                        onConfirmedAction(payload.action)
                    }
                )
            }
        }
    }

    private var folderHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(Color.awesoMux.text3)
                .accessibilityHidden(true)
            Text(verbatim: (state.folderPath as NSString).abbreviatingWithTildeInPath)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .accessibilityLabel(
                    String(
                        localized: "Folder \(state.folderPath)",
                        comment: "Accessibility label for an agent config folder; argument is its path."))
            Spacer(minLength: 8)
            if state.canForget {
                Button(action: onForget) {
                    Label(
                        String(localized: "Stop managing", comment: "Button to forget an additional agent config folder."),
                        systemImage: "minus.circle")
                }
                .buttonStyle(.borderless)
                .disabled(state.isBusy)
                .help(
                    String(
                        localized: "Remove this folder from the list. Remove the plugin first to uninstall it.",
                        comment: "Help for forgetting an agent config folder without uninstalling its plugin.")
                )
                .accessibilityLabel(
                    String(
                        localized: "Stop managing folder", comment: "Accessibility label for forgetting an additional agent config folder.")
                )
                .accessibilityHint(
                    String(
                        localized: "Removes this folder from the list without changing it",
                        comment: "Accessibility hint for forgetting an additional agent config folder."))
            }
            AgentPluginStatusBadge(state: state)
        }
    }

    // MARK: Actions

    private var actionRow: some View {
        AgentActionFlowLayout(spacing: 10) {
            actionButton("Enable", systemImage: "square.and.arrow.down", action: .enableOrInstall, enabled: state.allowsEnable)
            if state.status.hasUpdate {
                actionButton(
                    state.canUpdateDirectly
                        ? String(localized: "Update", comment: "Update the verified status plugin")
                        : String(localized: "Update…", comment: "Review a status plugin update"),
                    systemImage: "arrow.down.circle", action: .update(verifiedOnly: state.canUpdateDirectly), enabled: state.allowsUpdate
                )
            } else {
                actionButton("Repair", systemImage: "arrow.clockwise", action: .repair, enabled: state.allowsRepair)
            }
            actionButton("Disable", systemImage: "pause.circle", action: .disable, enabled: state.allowsDisable)
            actionButton("Remove", systemImage: "trash", action: .uninstall, enabled: state.allowsUninstall)
            checkStatusButton
            if state.canCancel {
                cancelButton
            }
            if state.isCheckingInitialStatus {
                HStack(spacing: 6) {
                    // Only spin while a probe is actually running. A queued or
                    // cancelled folder keeps the neutral "Checking" *text* (the status
                    // is genuinely unresolved until the next probe) but must not show
                    // an animated spinner with nothing behind it.
                    if state.inflightOp != nil {
                        ProgressView().controlSize(.small)
                    }
                    Text("Checking")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text3)
                }
                .accessibilityElement(children: .combine)
            } else if state.inflightOp != nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Working")
            }
        }
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        action: AgentPluginAction,
        enabled: Bool
    ) -> some View {
        Button {
            if action == .update(verifiedOnly: true) {
                onConfirmedAction(action)
            } else {
                pendingConfirmation = confirmation(action)
            }
        } label: {
            Label(title, systemImage: systemImage)
        }
        .disabled(!enabled)
        .buttonStyle(.bordered)
        .help(buttonHelp(title: title, enabled: enabled))
        // Pin the name explicitly: if the `Label` ever collapses to icon-only
        // (width-constrained row, larger text), the SF Symbol carries no
        // guaranteed accessible name and the button would go unnamed.
        .accessibilityLabel(title)
        .accessibilityHint(buttonHelp(title: title, enabled: enabled))
    }

    private var checkStatusButton: some View {
        // Enabled whenever the provider is on and nothing is in flight. Unlike the
        // mutating buttons it is not gated on status: a re-probe is always valid,
        // and it is the manual escape for a stale "Needs review" after an
        // out-of-band approval.
        let enabled = isEnabled && !state.isBusy
        return Button(action: onCheckStatus) {
            Label("Check status", systemImage: "arrow.clockwise.circle")
        }
        .disabled(!enabled)
        .buttonStyle(.bordered)
        .help(enabled ? "Re-check \(state.title) status" : "Unavailable while \(state.title) is disabled or working")
        .accessibilityLabel("Check status")
        .accessibilityHint(enabled ? "Re-check \(state.title) status" : "Unavailable while \(state.title) is disabled or working")
    }

    private var cancelButton: some View {
        // Only shown while a probe is in flight (state.canCancel). A probe closes
        // its transport cleanly on cancel; mutations expose no Cancel because the
        // CLI op is not cancellation-aware.
        Button(action: onCancel) {
            Label("Cancel check", systemImage: "xmark.circle")
        }
        .buttonStyle(.bordered)
        .help("Stop checking \(state.title) status")
        .accessibilityLabel("Cancel check")
        .accessibilityHint("Stop checking \(state.title) status")
    }

    private var guidanceRow: some View {
        Group {
            if let summary = state.failureSummary {
                Text(errorText(summary))
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let guidance = state.guidance {
                Text(guidance)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // A status whose detail is empty (e.g. an opaque underlying error)
                // would otherwise render a blank row under the badge; fall back to
                // the status label so there is always a visible explanation.
                let detail = state.statusDetail
                Text(detail.isEmpty ? state.statusLabel : detail)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension AgentPluginFolderSection {

    // MARK: Diagnostics

    @ViewBuilder
    private var diagnosticsDisclosure: some View {
        if let diagnostics = state.diagnostics {
            DisclosureGroup(isExpanded: $diagnosticsExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if !diagnostics.summary.isEmpty {
                        Text(verbatim: diagnostics.summary)
                            .awFont(AwFont.Interface.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Diagnostics summary: \(diagnostics.summary)")
                    }
                    Text(verbatim: "\(diagnostics.executablePath) \(diagnostics.args.joined(separator: " "))")
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.text3)
                        .textSelection(.enabled)
                        .accessibilityLabel("Command run: \(diagnostics.executablePath) \(diagnostics.args.joined(separator: " "))")
                    if let exitCode = diagnostics.exitCode {
                        Text(verbatim: "Command exited with status \(exitCode)")
                            .awFont(AwFont.Mono.meta)
                            .foregroundStyle(Color.awesoMux.text3)
                            .accessibilityLabel("Exit status: \(exitCode)")
                    }
                    if !diagnostics.stderr.isEmpty {
                        Text(verbatim: diagnostics.stderr)
                            .awFont(AwFont.Mono.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Standard error output: \(diagnostics.stderr)")
                    }
                    if !diagnostics.stdout.isEmpty {
                        Text(verbatim: diagnostics.stdout)
                            .awFont(AwFont.Mono.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Standard output: \(diagnostics.stdout)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Text("Diagnostics")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text2)
            }
        }
    }

    // MARK: Confirmation plumbing

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        )
    }

    private func confirmActionLabel(_ action: AgentPluginAction) -> String {
        switch action {
        case .enableOrInstall: "Install"
        case .repair: "Repair"
        case .update: String(localized: "Update", comment: "Confirm updating this status plugin")
        case .disable: "Disable"
        case .uninstall: "Remove"
        }
    }

    private func confirmRole(_ action: AgentPluginAction) -> ButtonRole? {
        action == .uninstall ? .destructive : nil
    }

    private func buttonHelp(title: String, enabled: Bool) -> String {
        enabled ? "\(title) \(state.title) status plugin" : "\(title) is unavailable for the current status"
    }

    private func errorText(_ summary: String) -> String {
        summary.hasPrefix("Error:") ? summary : "Error: \(summary)"
    }
}

// MARK: - Shared pieces
