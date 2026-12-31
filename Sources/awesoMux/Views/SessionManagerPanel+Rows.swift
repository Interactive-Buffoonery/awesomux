import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SessionManagerPanel {

    // MARK: Row

    @ViewBuilder
    func rowView(_ row: DaemonRow) -> some View {
        let isConfirming = inlineRow?.matchesEndConfirmation(row) == true
        VStack(spacing: 0) {
            rowSummary(row)

            if isConfirming, let inlineRow {
                inlineConfirm(inlineRow)
            }
        }
        .focusable(row.primaryAction != nil)
        .focused($focusedRowID, equals: row.id)
        .focusEffectDisabled()
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard focusedRowID == row.id,
                row.primaryAction != nil,
                model.activatingID == nil,
                press.modifiers.subtracting(.capsLock).isEmpty
            else { return .ignored }
            onActivate(row)
            return .handled
        }
        .awFocusRing(focusedRowID == row.id, cornerRadius: AwRadius.panel)
        .background {
            RoundedRectangle(cornerRadius: AwRadius.panel)
                .fill(isConfirming ? Color.awesoMux.peach.opacity(0.08) : Color.awesoMux.surface.hover.opacity(0.0))
        }
        .overlay(alignment: .leading) {
            if row.pinned {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.awesoMux.accent)
                    .frame(width: 2)
                    .padding(.vertical, 8)
                    .awGlow(color: Color.awesoMux.accentGlow, radius: 4)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.panel)
                .stroke(
                    isConfirming
                        ? Color.awesoMux.peach.opacity(0.45)
                        : (row.pinned ? Color.awesoMux.accent.opacity(0.22) : Color.clear),
                    lineWidth: 0.5
                )
        }
        .accessibilityElement(children: .contain)
    }

    private func rowSummary(_ row: DaemonRow) -> some View {
        HStack(spacing: 14) {
            ActivityIndicator(activity: row.activity)
                .frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.label).lineLimit(1).truncationMode(.middle)
                    .awFont(AwFont.Interface.meta).foregroundStyle(Color.awesoMux.text)
                ShortID(id: row.id)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.directory ?? "—")
                .lineLimit(1).truncationMode(.middle)
                .awFont(AwFont.Mono.meta).foregroundStyle(Color.awesoMux.text2)
                .frame(width: 180, alignment: .leading)
            Text(
                RelativeAge.string(
                    sinceEpoch: row.createdEpoch,
                    now: Int(Date().timeIntervalSince1970)
                )
            )
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(row.lifecycle == .expired ? Color.awesoMux.red : Color.awesoMux.text2)
            .frame(width: 44, alignment: .trailing)
            Text("\(row.clients)")
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(row.clients > 0 ? Color.awesoMux.text : Color.awesoMux.textFaint)
                .frame(width: 36, alignment: .trailing)
            actions(row)
                .frame(width: 100, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func actions(_ row: DaemonRow) -> some View {
        if row.lifecycle == .inUseElsewhere {
            // Non-actionable: attached by another client.
            HStack(spacing: 5) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 11))
                Text("in use")
                    .awFont(AwFont.Mono.kbd)
            }
            .foregroundStyle(Color.awesoMux.textFaint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rowAccessibilityLabel(row) + ", can't clean up while in use elsewhere")
        } else {
            HStack(spacing: 2) {
                primaryButton(row)
                if !row.isRemoteCarrier {
                    Button {
                        model.setPinned(!row.pinned, for: row.id)
                    } label: {
                        Image(systemName: row.pinned ? "pin.fill" : "pin")
                            .font(.system(size: 12))
                            .foregroundStyle(row.pinned ? Color.awesoMux.accent : Color.awesoMux.textFaint)
                            .frame(width: 28, height: 28)
                            .background(
                                row.pinned ? Color.awesoMux.accentSoft : Color.clear,
                                in: RoundedRectangle(cornerRadius: AwRadius.button)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.activatingID != nil || !model.pinsReadable)
                    .accessibilityLabel(row.pinned ? "Unpin session" : "Pin session")
                    .accessibilityHint("Pinned sessions are exempt from auto-cleanup.")
                }

                Button {
                    confirmOrReap(row)
                } label: {
                    SessionEndIcon()
                }
                .buttonStyle(.plain)
                .disabled(!model.canEndSessions)
                .accessibilityLabel("End session")
                .accessibilityHint("Stops the session's shell and discards its scrollback.")
            }
            // Compose the row's identity into one spoken element ahead of the
            // buttons so VoiceOver reads state + activity + owner + age before
            // the actions, without swallowing the buttons' own labels.
            .accessibilityElement(children: .contain)
            .accessibilityLabel(rowAccessibilityLabel(row))
        }
    }

    @ViewBuilder
    private func primaryButton(_ row: DaemonRow) -> some View {
        if let primaryAction = row.primaryAction {
            Button {
                onActivate(row)
            } label: {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.awesoMux.text3)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(model.activatingID != nil)
            .accessibilityLabel(
                String(
                    format: String(
                        localized: "%1$@ %2$@",
                        comment: "Session Manager action followed by the session name"
                    ),
                    primaryAction.label, row.label
                )
            )
            .accessibilityHint(
                row.directory
                    ?? String(
                        localized: "Session directory unavailable",
                        comment: "Session Manager action hint when the session directory is unknown"
                    )
            )
            .help(primaryAction.label)
        }
    }

    private func rowAccessibilityLabel(_ row: DaemonRow) -> String {
        var parts = [
            DaemonLifecyclePresentation.label(row.lifecycle),
            row.activity == .busy ? "busy" : "idle",
            row.label,
            row.directory
                ?? String(
                    localized: "directory unavailable",
                    comment: "Session Manager row description when the session directory is unknown"
                ),
            "\(RelativeAge.string(sinceEpoch: row.createdEpoch, now: Int(Date().timeIntervalSince1970))) old",
            LocalizedPluralStrings.sessionManagerClients(count: row.clients),
        ]
        if row.pinned { parts.append("pinned") }
        parts.append(row.shortID)
        return parts.joined(separator: ", ")
    }
}
