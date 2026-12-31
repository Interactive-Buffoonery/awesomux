import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

/// Runs a Path Bar status lookup (`git status`, `gh pr view`, `gh run list`) for
/// a repo/branch and returns stdout on success, or nil on any failure (tool
/// missing, non-zero exit, timeout). Injected into the resolvers so tests never
/// shell out.
typealias StatusCommandRunner = @Sendable (_ repoRoot: String, _ branch: String) async -> Data?

/// Which path bar foldout is open. One optional drives every foldout so opening
/// one closes another and SessionDetailView's click-elsewhere scrim can key
/// on a single `!= nil`.
enum PathBarMenu: Equatable {
    case openTarget
    case branches
    case remoteStatus
    case overflow
}

struct ResolveKey: Equatable {
    /// Re-resolve when the active pane itself changes — a split focus switch or a
    /// recycle can swap to a different pane with the same cwd/title but different
    /// remote state, which the cwd/title fields alone wouldn't catch.
    let activePaneID: TerminalPane.ID?
    let workingDirectory: String
    let paneTitle: String
    let fallbackProject: String
    let isActive: Bool
    let executionPlan: PaneExecutionPlan
    /// Re-resolve when remote state flips even if cwd/title are unchanged.
    let remoteHost: String?
    /// Re-resolve when a runtime-observed remote changes its displayed cwd.
    let remoteWorkingDirectory: String?
    let remoteConnectionHealth: RemoteConnectionHealth
}

struct MenuDismissKey: Equatable {
    let activePaneID: TerminalPane.ID?
    let remoteHost: String?
    let workingDirectory: String
}

/// Key for the bridge-pane cwd poll task (`bridgePollKey`). Omits
/// `workingDirectory` on purpose — bridge panes never emit OSC 7, so
/// `workingDirectory` is always the stale value; including it would restart
/// the poll on every write-back, creating a spin loop.
struct BridgePollKey: Equatable {
    let activePaneID: TerminalPane.ID?
    /// The AMX session the loop QUERIES. A same-pane replacement (recycle,
    /// respawn, restore-time regeneration) keeps `activePaneID` and swaps this,
    /// and the task captures it once at start — so without it the loop keeps
    /// polling `amx cwd` against the retired session id forever.
    let terminalSessionID: TerminalSessionID?
    /// Whether the active pane carries established bridge metadata — the poll's
    /// own start guard. A surface publishes `established` only AFTER it spawns,
    /// so a pane's first render is always `.empty`; without this field the
    /// reconstructed key compares equal on that flip, `.task(id:)` never
    /// re-evaluates, and the poll never starts at all.
    let isBridgeEstablished: Bool
    let isCommandBridgeEnabled: Bool
    let isActive: Bool
    let executionPlan: PaneExecutionPlan
    let remoteHost: String?
}

struct RemoteIndicatorCopy: Equatable {
    let health: RemoteConnectionHealth
    let icon: String
    let help: String
    let accessibilityLabel: String
    let accessibilityValue: String
    let accessibilityHint: String
}

enum PathBarExecutionAnnouncementState: Equatable {
    case local
    case remote(host: String, health: RemoteConnectionHealth)

    init(pane: TerminalPane?) {
        guard let pane, let remoteHost = pane.remotePresentationHost else {
            self = .local
            return
        }
        self = .remote(
            host: remoteHost,
            health: pane.remoteConnectionHealth
        )
    }
}

enum PathBarExecutionAnnouncement {
    static func message(
        from previous: PathBarExecutionAnnouncementState,
        to current: PathBarExecutionAnnouncementState
    ) -> String? {
        switch (previous, current) {
        case (.local, .local):
            nil
        case (_, let .remote(host, _)) where remoteHost(in: previous) != host:
            String(
                localized: "Pane now runs on \(host).",
                comment: "VoiceOver announcement when the focused pane changes to remote execution"
            )
        case (.remote, .local):
            String(
                localized: "Pane now runs locally.",
                comment: "VoiceOver announcement when the focused pane changes to local execution"
            )
        case (let .remote(host, oldHealth), .remote(_, let newHealth))
        where oldHealth != newHealth:
            switch newHealth {
            case .active:
                String(
                    localized: "Connection to \(host) is active.",
                    comment: "VoiceOver announcement when a remote pane connection recovers"
                )
            case .possiblyStale:
                String(
                    localized: "Connection to \(host) may be stale.",
                    comment: "VoiceOver announcement when a remote pane connection may be stale"
                )
            }
        default:
            nil
        }
    }

    private static func remoteHost(in state: PathBarExecutionAnnouncementState) -> String? {
        guard case let .remote(host, _) = state else { return nil }
        return host
    }
}

struct PathBarForgeBadgeKey: Equatable {
    let root: String
    let branch: String
    let generation: UUID

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.generation == rhs.generation && lhs.root.utf8.elementsEqual(rhs.root.utf8)
            && sameRef(lhs.branch, rhs.branch)
    }

    // Git can store distinct refs whose names compare equal as Swift strings.
    static func sameRef(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }
}

struct PathBarForgeBadgeTaskKey: Equatable {
    let source: PathBarForgeBadgeKey?
    let refreshRevision: UInt64
}

struct TerminalPathButtonStyle: ButtonStyle {
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let accent = Color.awesoMux.accent(accentResolver.accent)
        configuration.label
            .background(
                accent.opacity(configuration.isPressed ? 0.18 : 0.08),
                in: RoundedRectangle(cornerRadius: AwRadius.pill)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.pill)
                    .stroke(accent.opacity(isEnabled ? 0.38 : 0.16), lineWidth: 0.5)
            }
    }
}
