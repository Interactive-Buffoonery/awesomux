import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - Panel

/// The Session Manager overlay: persistent `amx` daemons grouped by lifecycle,
/// with pin (exempt from auto-reap) and reap (deliberate kill) actions. Bound to
/// a `SessionManagerModel` whose polling is scoped to panel-open by the
/// presenter. Orphan reaps use a cheap inline confirm; live/restorable reaps use
/// the full `SessionManagerReapSheet`.
@MainActor
struct SessionManagerPanel: View {
    @State var model: SessionManagerModel
    let focusState: SessionManagerFocusState
    /// Selects the workspace/pane that owns a daemon, then dismisses. Wired by
    /// the app to the same selection path the command palette uses.
    let onActivate: (DaemonRow) -> Void
    let onConfigureAutoCleanup: () -> Void

    @State var inlineRow: DaemonRow?
    @State var sheetRow: DaemonRow?
    @State var query = ""
    @State var searchAnnouncementWorkItem: DispatchWorkItem?
    @FocusState var focusedRowID: TerminalSessionID?

    static func shortIDSuffix(_ id: TerminalSessionID) -> String {
        String(id.rawValue.prefix(8))
    }

    var groups: [(lifecycle: DaemonLifecycle, rows: [DaemonRow])] {
        let byLifecycle = Dictionary(grouping: model.rows.filter { $0.matches(query: query) }, by: \.lifecycle)
        return DaemonLifecyclePresentation.groupOrder.compactMap { lifecycle in
            guard let rows = byLifecycle[lifecycle], !rows.isEmpty else { return nil }
            return (lifecycle, rows)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            FloatingPanelTitlebar(
                title: String(
                    localized: "Session Manager",
                    comment: "Session Manager panel title bar."
                ),
                hint: String(
                    localized:
                        "Background sessions. Pin a session to exempt it from auto-cleanup, or end it when you no longer need it.",
                    comment: "Session Manager panel accessibility hint."
                )
            )
            header
            if model.rows.isEmpty {
                if let message = model.refreshFailureMessage {
                    unavailableState(message)
                } else {
                    emptyState
                }
            } else {
                TextField("Search sessions", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, AwSpacing.panelPadding)
                    .padding(.vertical, 8)
                if groups.isEmpty {
                    Text("No matching sessions")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityAddTraits(.isStaticText)
                } else {
                    list
                }
                if let message = model.refreshFailureMessage { statusLine(message) }
            }
            if let message = model.pinStatus { statusLine(message) }
            if let message = model.endStatus { statusLine(message) }
            if let message = model.activationStatus { statusLine(message) }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .fill(Color.awesoMux.surface.window)
                .awShadow(.sheet, rendering: .composited)
        }
        .clipShape(RoundedRectangle(cornerRadius: AwRadius.window))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        .onChange(of: query) { _, _ in announceSearchResults() }
        .onChange(of: model.rows) { _, rows in
            if let focusedRowID, !rows.contains(where: { $0.id == focusedRowID && $0.primaryAction != nil }) {
                self.focusedRowID = nil
            }
            guard !model.inventoryUnavailable else { return }
            let cancelInline = inlineRow.map { !rows.contains(where: $0.matchesEndConfirmation) } ?? false
            let cancelSheet = sheetRow.map { !rows.contains(where: $0.matchesEndConfirmation) } ?? false
            guard cancelInline || cancelSheet else { return }
            if cancelInline { inlineRow = nil }
            if cancelSheet { sheetRow = nil }
            model.announce(
                String(
                    localized: "The session changed. End Session was canceled.",
                    comment: "Session Manager announcement when an open confirmation is no longer valid."
                ))
        }
        .onChange(of: model.inventoryUnavailable) { _, unavailable in
            guard unavailable else { return }
            if inlineRow != nil || sheetRow != nil {
                inlineRow = nil
                sheetRow = nil
                model.announce(
                    String(
                        localized: "Couldn’t refresh sessions. End Session was canceled. Try again after the next successful check.",
                        comment: "A failed refresh invalidated an open End Session confirmation."
                    ))
            } else if let message = model.refreshFailureMessage {
                model.announce(message)
            }
        }
        .onDisappear { searchAnnouncementWorkItem?.cancel() }
        .sheet(item: $sheetRow) { row in
            SessionManagerReapSheet(
                row: row,
                reapDisabled: !model.canEndSessions,
                onCancel: { sheetRow = nil },
                onReap: {
                    guard model.canEndSessions else { return }
                    Task { _ = await model.reap(row) }
                    sheetRow = nil
                }
            )
        }
        // No container label: `FloatingPanelTitlebar` carries this panel's
        // identity and hint now, so labelling the container too made VoiceOver
        // announce "Session Manager" on entry and again on the first element
        // inside. `children: .contain` stays — it groups, it does not name.
        .accessibilityElement(children: .contain)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text("Background sessions")
                .awFont(AwFont.Interface.title)
                .foregroundStyle(Color.awesoMux.text)
            if !model.inventoryUnavailable {
                Text(countSummary)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
            }
        }
        .padding(.horizontal, AwSpacing.panelPadding)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
        }
    }

    private var countSummary: String {
        let total = model.rows.count
        let daemons = LocalizedPluralStrings.sessionManagerDaemons(count: total)
        let abandoned = model.rows.filter { $0.lifecycle == .abandoned }.count
        return abandoned > 0 ? "\(daemons) · \(abandoned) abandoned" : daemons
    }

    // MARK: List

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(groups, id: \.lifecycle) { group in
                    groupHeader(group.lifecycle, count: group.rows.count)
                    VStack(spacing: 2) {
                        ForEach(group.rows) { row in
                            rowView(row)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
    }

    private func groupHeader(_ lifecycle: DaemonLifecycle, count: Int) -> some View {
        let tint = DaemonLifecyclePresentation.color(lifecycle)
        let hint = model.inventoryUnavailable ? nil : DaemonLifecyclePresentation.groupHint(lifecycle)
        return HStack(spacing: 8) {
            Image(systemName: DaemonLifecyclePresentation.icon(lifecycle))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            Text(DaemonLifecyclePresentation.label(lifecycle).uppercased())
                .awFont(AwFont.Mono.kicker)
                .tracking(1.5)
                .foregroundStyle(tint)
            Text("\(count)")
                .awFont(AwFont.Mono.kbd)
                .foregroundStyle(Color.awesoMux.textFaint)
            Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
            if let hint {
                Text(hint.uppercased())
                    .awFont(AwFont.Mono.kbd).fontWeight(.bold)
                    .tracking(1)
                    .foregroundStyle(Color.awesoMux.textFaint)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(groupAccessibilityLabel(lifecycle, count: count, hint: hint))
    }

    private func groupAccessibilityLabel(_ lifecycle: DaemonLifecycle, count: Int, hint: String?) -> String {
        var label = "\(DaemonLifecyclePresentation.label(lifecycle)), \(LocalizedPluralStrings.sessionManagerSessions(count: count))"
        if let hint {
            label += ", \(hint)"
        }
        return label
    }
}
