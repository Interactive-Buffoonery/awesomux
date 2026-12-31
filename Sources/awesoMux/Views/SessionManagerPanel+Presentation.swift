import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - Lifecycle presentation

/// View-side presentation for a `DaemonLifecycle`: the label, tint, SF Symbol,
/// group ordering, and the "safe to clean up" / "can't clean up" group hint. Colour
/// only ever *reinforces* — every state is carried by an icon + text label too,
/// so the surface stays legible under colour-blindness and Increase Contrast.
enum DaemonLifecyclePresentation {
    static let groupOrder: [DaemonLifecycle] = [
        .owned, .detachedRestorable, .abandoned, .expired, .inUseElsewhere,
    ]

    static func label(_ lifecycle: DaemonLifecycle) -> String {
        switch lifecycle {
        case .owned: "Owned"
        case .detachedRestorable: "Detached"
        case .abandoned: "Abandoned"
        case .expired: "Expired"
        case .inUseElsewhere: "Elsewhere"
        }
    }

    static func color(_ lifecycle: DaemonLifecycle) -> Color {
        switch lifecycle {
        case .owned: Color.awesoMux.teal
        case .detachedRestorable: Color.awesoMux.sky
        case .abandoned: Color.awesoMux.peach
        case .expired: Color.awesoMux.red
        case .inUseElsewhere: Color.awesoMux.lavender
        }
    }

    static func icon(_ lifecycle: DaemonLifecycle) -> String {
        switch lifecycle {
        case .owned: "link"
        case .detachedRestorable: "moon"
        case .abandoned: "exclamationmark.triangle"
        case .expired: "clock.badge.xmark"
        case .inUseElsewhere: "macwindow.on.rectangle"
        }
    }

    /// Footer-style hint shown beside the group label. Orphan groups read "safe
    /// to clean up"; `inUseElsewhere` reads "can't clean up". Live/restorable
    /// groups get none — their reap is the graduated-confirm path, not a one-click.
    static func groupHint(_ lifecycle: DaemonLifecycle) -> String? {
        switch lifecycle {
        case .abandoned, .expired: "safe to clean up"
        case .inUseElsewhere: "can't clean up"
        case .owned, .detachedRestorable: nil
        }
    }
}

enum SessionManagerPrimaryAction: Equatable { case open, restore, recover }

extension DaemonRow {
    var primaryAction: SessionManagerPrimaryAction? {
        guard !isRemoteCarrier else { return nil }
        return switch lifecycle {
        case .owned: .open
        case .detachedRestorable: .restore
        case .abandoned, .expired: .recover
        case .inUseElsewhere: nil
        }
    }

    func matches(query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return [label, directory, groupName, agentKind?.displayName, id.rawValue]
            .compactMap { $0 }
            .contains { $0.localizedStandardContains(query) }
    }
}

// MARK: - Atoms

/// Activity dot + text. Busy = a filled green dot with a soft halo; idle = a
/// hollow ring. The "busy" / "idle" word is always present so activity never
/// rides on colour alone.
struct ActivityIndicator: View {
    let activity: DaemonActivity

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if activity == .busy {
                    Circle()
                        .fill(Color.awesoMux.green)
                        .frame(width: 7, height: 7)
                        .awGlow(color: Color.awesoMux.green.opacity(0.5), radius: 3)
                } else {
                    Circle()
                        .stroke(Color.awesoMux.textFaint, lineWidth: 1)
                        .frame(width: 7, height: 7)
                }
            }
            Text(activity == .busy ? "busy" : "idle")
                .awFont(AwFont.Mono.kbd)
                .foregroundStyle(activity == .busy ? Color.awesoMux.green : Color.awesoMux.textFaint)
        }
        .accessibilityHidden(true)
    }
}

/// Tinted state tag — icon + uppercase label. Used in the group header (and the
/// reap sheet) to name the lifecycle without relying on colour.
struct StateTag: View {
    let lifecycle: DaemonLifecycle

    var body: some View {
        let tint = DaemonLifecyclePresentation.color(lifecycle)
        HStack(spacing: 6) {
            Image(systemName: DaemonLifecyclePresentation.icon(lifecycle))
                .font(.system(size: 11, weight: .semibold))
            Text(DaemonLifecyclePresentation.label(lifecycle).uppercased())
                .awFont(AwFont.Mono.pill).fontWeight(.bold)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(tint.opacity(0.34), lineWidth: 0.5)
        }
    }
}

struct ShortID: View {
    let id: TerminalSessionID

    var body: some View {
        (Text("amx:").foregroundStyle(Color.awesoMux.textFaint)
            + Text(SessionManagerPanel.shortIDSuffix(id)).foregroundStyle(Color.awesoMux.text2))
            .awFont(AwFont.Mono.meta)
    }
}

struct OwnerCell: View {
    let owner: String?

    var body: some View {
        if let owner {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    // Snapshot-only: this bare NSHostingController panel root reads the live accent mailbox at each per-summon rebind.
                    .fill(Color.awesoMux.accent)
                    .frame(width: 6, height: 6)
                Text(owner)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.awesoMux.textFaint.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text("no owner")
                    .awFont(AwFont.Interface.meta).italic()
                    .foregroundStyle(Color.awesoMux.textFaint)
            }
        }
    }
}

extension SessionManagerPrimaryAction {
    var label: String {
        switch self {
        case .open: String(localized: "Open session", comment: "Session Manager action to select an open session")
        case .restore: String(localized: "Restore session", comment: "Session Manager action to restore a detached session")
        case .recover: String(localized: "Recover session", comment: "Session Manager action to recover an abandoned session")
        }
    }

    func successLabel(for sessionLabel: String) -> String {
        let format =
            switch self {
            case .open: String(localized: "Opened session %@.", comment: "Session Manager successful open announcement")
            case .restore: String(localized: "Restored session %@.", comment: "Session Manager successful restore announcement")
            case .recover: String(localized: "Recovered session %@.", comment: "Session Manager successful recovery announcement")
            }
        return String(format: format, sessionLabel)
    }
}

// MARK: - Button styles

struct SessionManagerGhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text2)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(
                configuration.isPressed ? Color.awesoMux.surface.hover : Color.clear,
                in: RoundedRectangle(cornerRadius: AwRadius.button)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .stroke(Color.awesoMux.border2, lineWidth: 0.5)
            }
    }
}

struct SessionManagerDangerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .awFont(AwFont.Interface.meta).fontWeight(.semibold)
            .foregroundStyle(Color.awesoMux.status.onLoud)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(
                Color.awesoMux.red.opacity(configuration.isPressed ? 0.85 : 1),
                in: RoundedRectangle(cornerRadius: AwRadius.button)
            )
    }
}

struct SessionEndIcon: View {
    var body: some View {
        Image(systemName: "trash")
            .font(.system(size: 12))
            .foregroundStyle(Color.awesoMux.text2)
            .frame(width: 28, height: 28)
    }
}
