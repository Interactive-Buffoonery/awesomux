import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SessionManagerPanel {

    // MARK: Reap confirm

    /// Orphans (abandoned/expired) get the cheap inline confirm; live/restorable
    /// sessions get the full sheet that names what's lost.
    func confirmOrReap(_ row: DaemonRow) {
        switch row.lifecycle {
        case .abandoned, .expired:
            inlineRow = row
        case .owned, .detachedRestorable:
            sheetRow = row
        case .inUseElsewhere:
            return
        }
    }

    func inlineConfirm(_ row: DaemonRow) -> some View {
        HStack(spacing: 12) {
            Text("End this ")
                .foregroundStyle(Color.awesoMux.text2)
                + Text(DaemonLifecyclePresentation.label(row.lifecycle).lowercased())
                .foregroundStyle(Color.awesoMux.peach).bold()
                + Text(" daemon? This discards its scrollback.")
                .foregroundStyle(Color.awesoMux.text2)
            Spacer(minLength: 0)
            Button("Cancel") { inlineRow = nil }
                .buttonStyle(SessionManagerGhostButtonStyle())
            Button {
                guard model.canEndSessions else { return }
                Task { _ = await model.reap(row) }
                inlineRow = nil
            } label: {
                Label("Clean up", systemImage: "trash")
            }
            .buttonStyle(SessionManagerDangerButtonStyle())
            .disabled(!model.canEndSessions)
        }
        .awFont(AwFont.Interface.meta)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.awesoMux.peach.opacity(0.3)).frame(height: 0.5)
        }
    }

    // MARK: Empty and unavailable states

    func unavailableState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundStyle(Color.awesoMux.peach)
                .accessibilityHidden(true)
            Text(message)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "moon.zzz")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Color.awesoMux.textFaint)
            VStack(spacing: 7) {
                Text("No background sessions")
                    .awFont(AwFont.Interface.title)
                    .foregroundStyle(Color.awesoMux.text)
                Text(
                    "Every session is attached to an open pane. When you quit with a session running, it keeps the shell and scrollback alive — and shows up here to pin or end."
                )
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            }
            HStack(spacing: 7) {
                Circle().fill(Color.awesoMux.green).frame(width: 6, height: 6)
                Text("nothing to clean up")
                    .awFont(AwFont.Mono.meta)
            }
            .foregroundStyle(Color.awesoMux.green)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color.awesoMux.green.opacity(0.12), in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .stroke(Color.awesoMux.green.opacity(0.3), lineWidth: 0.5)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("No background sessions. Nothing to clean up.")
    }

    // MARK: Footer

    func statusLine(_ message: String) -> some View {
        Text(message)
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AwSpacing.panelPadding)
            .padding(.vertical, 6)
            .accessibilityAddTraits(.updatesFrequently)
    }

    var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: "clock.badge.xmark")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.awesoMux.textFaint)
                    Text("Auto-cleanup")
                        .foregroundStyle(Color.awesoMux.text3)
                    Text(capChipText)
                        .awFont(AwFont.Mono.kbd)
                        .foregroundStyle(Color.awesoMux.text)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.pill))
                        .overlay {
                            RoundedRectangle(cornerRadius: AwRadius.pill)
                                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
                        }
                }
                .awFont(AwFont.Interface.meta)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(autoCleanupAccessibilityLabel)

                Button(action: onConfigureAutoCleanup) {
                    Text("Configure ›")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.accent)
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    String(
                        localized: "Configure auto-cleanup in Settings",
                        comment: "Session Manager button that opens the auto-cleanup controls in Terminal settings"
                    ))
            }

            HStack(spacing: 6) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.awesoMux.accent)
                Text("pinned are exempt")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text3)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                String(
                    localized: "Pinned sessions are exempt.",
                    comment: "Session Manager footer accessibility summary for pinned sessions"
                ))

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Text("pin · end session").foregroundStyle(Color.awesoMux.textFaint)
                KBD("Esc")
                Text("dismiss").foregroundStyle(Color.awesoMux.textFaint)
            }
            .awFont(AwFont.Mono.kbd)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.awesoMux.surface.chrome)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
    }

    private var capChipText: String {
        if model.cleanupPaused {
            return String(localized: "paused", comment: "Session Manager footer when auto-cleanup is temporarily unavailable.")
        }
        guard let minutes = model.cleanupAgeMinutes else {
            return String(localized: "off", comment: "Session Manager footer when auto-cleanup is disabled.")
        }
        let age = Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow))
        return String(localized: "\(age) old", comment: "Minimum age for session cleanup, such as 7d old.")
    }

    private var autoCleanupAccessibilityLabel: String {
        if model.cleanupPaused {
            return String(localized: "Auto-cleanup is paused.", comment: "Session Manager footer when auto-cleanup is unavailable.")
        }
        guard let minutes = model.cleanupAgeMinutes else {
            return String(
                localized: "Auto-cleanup is off.",
                comment: "Session Manager footer accessibility summary when auto-cleanup is disabled"
            )
        }
        if minutes.isMultiple(of: 1440) {
            return LocalizedPluralStrings.sessionManagerAutoCleanupDays(count: minutes / 1440)
        }
        let age = LocalizedPluralStrings.terminalCapAge(minutes: minutes)
        return String(
            localized: "Clean up idle sessions at least \(age) old.",
            comment: "Session Manager accessibility summary for a custom age, such as 2 hours."
        )
    }

    func announceSearchResults() {
        searchAnnouncementWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            let count = groups.reduce(0) { $0 + $1.rows.count }
            model.announce(
                count == 0
                    ? String(
                        localized: "No matching sessions",
                        comment: "Session Manager search announcement when no sessions match"
                    )
                    : LocalizedPluralStrings.sessionManagerSessions(count: count)
            )
        }
        searchAnnouncementWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
    }
}
