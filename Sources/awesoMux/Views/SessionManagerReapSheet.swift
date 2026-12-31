import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Full reap-confirm sheet for a *non-orphan* daemon (owned or detached). Names
/// the shell and scrollback that will be lost, even if an open pane reconnects. Orphans use
/// the cheaper inline confirm in `SessionManagerPanel`.
@MainActor
struct SessionManagerReapSheet: View {
    let row: DaemonRow
    let reapDisabled: Bool
    let onCancel: () -> Void
    let onReap: () -> Void

    private var isOwned: Bool { row.lifecycle == .owned }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("END SESSION")
                    .awFont(AwFont.Mono.kicker)
                    .tracking(1.5)
                    .foregroundStyle(Color.awesoMux.red)
                Text("End this session?")
                    .awFont(AwFont.Interface.title)
                    .foregroundStyle(Color.awesoMux.text)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    StateTag(lifecycle: row.lifecycle)
                    ActivityIndicator(activity: row.activity)
                    Spacer(minLength: 0)
                    if row.pinned {
                        HStack(spacing: 5) {
                            Image(systemName: "pin.fill").font(.system(size: 10))
                            Text("pinned").awFont(AwFont.Mono.kbd)
                        }
                        // Snapshot-only: this sheet lives under the bare Session Manager panel root and reads the live accent mailbox per summon.
                        .foregroundStyle(Color.awesoMux.accent)
                    }
                }
                ShortID(id: row.id)
                HStack(spacing: 14) {
                    OwnerCell(owner: row.owner)
                    Text(
                        "\(RelativeAge.string(sinceEpoch: row.createdEpoch, now: Int(Date().timeIntervalSince1970))) · \(LocalizedPluralStrings.sessionManagerClients(count: row.clients))"
                    )
                    .awFont(AwFont.Mono.kbd)
                    .foregroundStyle(Color.awesoMux.kbdText)
                }
            }
            .padding(12)
            .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.panel))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .stroke(Color.awesoMux.border2, lineWidth: 0.5)
            }

            Text(consequence)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(verbatim: "$ amx kill \(row.id.rawValue) --force")
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.railText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.awesoMux.surface.chrome2, in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .stroke(Color.awesoMux.border2, lineWidth: 0.5)
            }

            AwDecisionFooter(
                action: String(localized: "End Session"),
                hint: String(localized: "Press ⌘Return to end the session. Return or Esc cancels."),
                disabled: reapDisabled, cancel: onCancel, accept: onReap)
        }
        .dialogSurface()
        .accessibilityLabel("Confirm ending \(row.owner ?? "this session")")
    }

    private var consequence: String {
        if isOwned {
            if row.activity == .busy {
                return String(
                    localized:
                        "This session belongs to an open pane. Ending it stops its shell and the running process and discards its scrollback.",
                    comment: "End Session warning for a busy open pane.")
            }
            return String(
                localized: "This session belongs to an open pane. Ending it stops its shell and discards its scrollback.",
                comment: "End Session warning for an idle open pane.")
        }
        if row.activity == .busy {
            return String(
                localized:
                    "This session is detached but can be restored. Ending it stops the shell and the running process and discards its scrollback — relaunch will no longer bring it back.",
                comment: "End Session warning for a busy detached session.")
        }
        return String(
            localized:
                "This session is detached but can be restored. Ending it stops the shell and discards its scrollback — relaunch will no longer bring it back.",
            comment: "End Session warning for an idle detached session.")
    }
}
