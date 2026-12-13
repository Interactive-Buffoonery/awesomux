import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Full reap-confirm sheet for a *non-orphan* daemon (owned or detached). Names
/// the shell and scrollback that will be lost, even if an open pane reconnects. Orphans use
/// the cheaper inline confirm in `SessionManagerPanel`.
///
/// The "clear reopen entry / permanent close" checkbox from the mockup is
/// deliberately omitted here — that's tracked separately (INT-282) and out of
/// scope for this surface.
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
                    .foregroundStyle(Color.aw.red)
                Text("End this session?")
                    .awFont(AwFont.UI.title)
                    .foregroundStyle(Color.aw.text)
            }

            // The daemon, restated with its lifecycle, activity, identity, owner.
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
                        .foregroundStyle(Color.aw.accent)
                    }
                }
                ShortID(id: row.id)
                HStack(spacing: 14) {
                    OwnerCell(owner: row.owner)
                    Text("\(RelativeAge.string(sinceEpoch: row.createdEpoch, now: Int(Date().timeIntervalSince1970))) · \(LocalizedPluralStrings.sessionManagerClients(count: row.clients))")
                        .awFont(AwFont.Mono.kbd)
                    .foregroundStyle(Color.aw.kbdText)
                }
            }
            .padding(12)
            .background(Color.aw.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.panel))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .stroke(Color.aw.border2, lineWidth: 0.5)
            }

            Text(consequence)
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.railText)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(verbatim: "$ amx kill \(row.id.rawValue) --force")
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.aw.railText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.aw.surface.chrome2, in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .stroke(Color.aw.border2, lineWidth: 0.5)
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
