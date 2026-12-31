import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

// MARK: - DocumentPaneSendBar

/// A bottom action bar hosting the prominent "Send to Agent" button. Lives below
/// the rendered document (rather than in the title bar) so the primary action — push
/// your review comments to the agent — reads as a real call-to-action instead of a
/// glyph that's easily lost in the chrome.
struct DocumentPaneSendBar: View {
    let pane: DocumentPane
    let session: TerminalSession
    let runtime: GhosttyRuntime
    /// Set true by the parent on the `> 0 -> 0` resolve transition (INT-683). The
    /// notice clears on state change — a new comment, a file switch, or the pane
    /// closing — not on a timer, so it tracks the actual review state rather than
    /// vanishing on a clock (HIG: prefer clearing status on cause, not timeout).
    @Binding var showAllResolvedNotice: Bool

    /// Opens the multiline composer for this document. Hosted by the enclosing
    /// group (above this bar's shell-activity-keyed identity) so an in-flight
    /// draft survives the bar being torn down and rebuilt when the target pane's
    /// shell activity flips.
    let onCompose: () -> Void
    var handoffStatus: String?

    /// Branch-diff file-section keys in document order, and this tab's folded
    /// set — the footer's Collapse All / Expand All writes the whole set back
    /// through `onSetCollapsedSections`. Empty on every other document kind.
    var sectionKeys: [String] = []
    var collapsedSections: Set<String> = []
    var onSetCollapsedSections: (Set<String>) -> Void = { _ in }

    /// Whether the last nudge attempt found no live surface — shown briefly so the
    /// user knows the action failed rather than silently no-oping.
    @State var nudgeFailed = false
    /// Why the last Resume click failed, kept typed rather than collapsed into
    /// `nudgeFailed`. Six reasons share one Boolean otherwise, and the button's
    /// generic "this document's terminal isn't running" is the wrong sentence
    /// for five of them. Unlike the nudge flash, a typed
    /// denial PERSISTS: it names world state the user can act on, and the
    /// caption and accessibility label both read it until the verdict changes
    /// or the next attempt starts.
    @State var resumeFailure: AgentTranscriptResumeUnavailableReason?
    /// A Resume attempt is awaiting its session-log probe. Drives the button's
    /// disabled state; the send itself is guarded in
    /// `AgentTranscriptResumeStaging`, which also sees the menu command.
    @State var resumeInFlight = false
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    // Same convention as TerminalPaneView/SidebarSessionTile: read settings
    // through the environment-injected store, not `runtime`'s provider-closure
    // indirection, so enabling an integration recomputes `body` immediately
    // instead of waiting on an unrelated render.
    @Environment(AppSettingsStore.self) var appSettingsStore
    @Environment(\.branchChangesRefresh) var branchChangesRefresh
    @Environment(\.remoteMarkdownRefresh) var remoteMarkdownRefresh
    /// Optional on purpose: the terminal panels host this bar from their own
    /// environment roots, which do not carry the app's coordinator. A missing
    /// coordinator means no busy state, never a crash.
    @Environment(BranchChangesCoordinator.self) var branchChangesCoordinator: BranchChangesCoordinator?
    /// Same optional contract as `branchChangesCoordinator`: survives
    /// `DocumentNudgeSendBarID` remounts so a mid-refresh shell-activity flip
    /// cannot clear the busy latch and double-announce.
    @Environment(RemoteMarkdownRefreshCoordinator.self) var remoteMarkdownRefreshCoordinator: RemoteMarkdownRefreshCoordinator?
    /// Bridges the gap between the click and the coordinator's set updating, so
    /// a double-click cannot start two runs. Cleared in the refresh completion.
    @State var refreshRequested = false
    /// Local gap-fill only — authoritative in-flight state is
    /// `remoteMarkdownRefreshCoordinator` (see above).
    @State var remoteRefreshRequested = false

    /// INT-569 field diagnostics: the one line that says why a send bar is
    /// disabled. Each individual probe already names its own guard, but nothing
    /// logged the resolved verdict, so a denial whose probes all pass was
    /// invisible.
    private nonisolated static let nudgeGateLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "DocumentNudgeGate"
    )

    var nudgeResolution: DocumentNudgeTargetResolution {
        let resolved = resolvedNudgeTarget
        switch resolved {
        case .available(let target):
            Self.nudgeGateLogger.debug(
                "nudge verdict: document \(pane.id.uuidString, privacy: .public) AVAILABLE via pane \(target.id.uuidString, privacy: .public) kind \(String(describing: target.agentKind), privacy: .public)"
            )
        case .unavailable(let reason):
            // The resolution already logged `p_comm`. Probing again would
            // repeat a syscall on each render of a disabled send bar.
            // Keep the recursive lookup in one log interpolation so it runs
            // once for all fields and only when debug logging is enabled.
            Self.nudgeGateLogger.debug(
                "nudge verdict: document \(pane.id.uuidString, privacy: .public) DENIED \(String(describing: reason), privacy: .public); \(Self.deniedTargetDescription(session.layout, pane.id), privacy: .public)"
            )
        }
        return resolved
    }

    /// One layout walk, rendered lazily from inside the log interpolation.
    private static func deniedTargetDescription(
        _ layout: TerminalPaneLayout,
        _ documentID: DocumentPane.ID
    ) -> String {
        guard let target = layout.documentSendTarget(for: documentID) else {
            return "target pane none"
        }
        return
            "target pane \(target.id.uuidString) kind \(target.agentKind) state \(target.agentState)"
    }

    private var resolvedNudgeTarget: DocumentNudgeTargetResolution {
        let integrations = appSettingsStore.agentIntegrations.value
        return Self.resolveHandoffTarget(
            in: session.layout,
            for: pane.id,
            isIntegrationEnabled: { AgentConfigHome.setup(for: $0, in: integrations).enabled },
            agentBinaryPath: { AgentConfigHome.setup(for: $0, in: integrations).binaryPath },
            foregroundComm: { runtime.foregroundComm(in: $0) },
            foregroundGeneration: { runtime.foregroundGeneration(in: $0) },
            verifiedWaitingForegroundGeneration: { runtime.verifiedWaitingForegroundGeneration(in: $0) }
        )
    }

    static func resolveHandoffTarget(
        in layout: TerminalPaneLayout,
        for documentID: DocumentPane.ID,
        isIntegrationEnabled: (AgentKind) -> Bool,
        agentBinaryPath: (AgentKind) -> String? = { _ in nil },
        foregroundComm: (TerminalPane.ID) -> String?,
        foregroundGeneration: (TerminalPane.ID) -> AgentForegroundIncarnation? = { _ in nil },
        verifiedWaitingForegroundGeneration: (TerminalPane.ID) -> AgentForegroundIncarnation? = { _ in nil }
    ) -> DocumentNudgeTargetResolution {
        let resolution = layout.documentNudgeTarget(for: documentID)
        guard case .available(let target) = resolution else { return resolution }
        // One live probe per resolution: the SSH safety check and the prompt
        // gate both read the same observed foreground process name. Absent
        // evidence fails closed before either check.
        guard let observedComm = foregroundComm(target.id) else {
            return .unavailable(.localTerminalUnverified)
        }
        // Normalized like every other name comparison in this chain. `ssh` is
        // denied either way (it is on the gate's non-agent list), but this
        // branch owns the reason the USER reads, and an unnormalized compare
        // would show them the generic denial instead of "exit SSH".
        if AgentPromptGate.normalizedForegroundName(observedComm) == "ssh" {
            return .unavailable(.foregroundSSH)
        }
        // Clipboard handoff never writes terminal input, so Codex does not need
        // trusted Waiting evidence. Every other provider retains the send gate.
        if target.agentKind == .codex {
            guard
                AgentPromptGate.foregroundCommandMatches(
                    .codex, observedCommand: observedComm,
                    configuredBinaryCandidate: {
                        guard let path = agentBinaryPath(.codex), !path.isEmpty else { return nil }
                        return URL(fileURLWithPath: path).resolvingSymlinksInPath().lastPathComponent
                    })
            else { return .unavailable(.noVerifiedAgent) }
            return resolution
        }
        // Verified-agent-prompt gate (INT-569).
        switch AgentPromptGate.verdict(
            agentKind: target.agentKind,
            agentState: target.agentState,
            isIntegrationEnabled: isIntegrationEnabled,
            observedForegroundCommand: observedComm,
            verifiedWaitingForegroundGeneration: verifiedWaitingForegroundGeneration(target.id),
            observedForegroundGeneration: foregroundGeneration(target.id),
            configuredBinaryCandidate: {
                guard let path = agentBinaryPath(target.agentKind), !path.isEmpty else {
                    return nil
                }
                // `p_comm` names the RESOLVED file: a `claude` symlink to
                // `versions/2.1.214` observes as "2.1.214", so resolve the
                // configured path before taking its basename.
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().lastPathComponent
            }
        ) {
        case .verified:
            return resolution
        case .unavailable(let reason):
            return .unavailable(reason)
        }
    }

    var isCodexCopy: Bool {
        session.layout.documentSendTarget(for: pane.id)?.agentKind == .codex
    }

    func sendUnavailableDescription(
        for resolution: DocumentNudgeTargetResolution
    ) -> String? {
        guard case .unavailable(let reason) = resolution else { return nil }
        return Self.unavailableDescription(for: reason, forCodexCopy: isCodexCopy)
    }

    /// Localized reason a document can't be sent. Shared with the composer sheet
    /// (hosted above the send bar's churning identity) so both surfaces speak the
    /// same language for an unavailable target.
    static func unavailableDescription(for reason: DocumentNudgeUnavailableReason, forCodexCopy: Bool = false) -> String {
        if forCodexCopy {
            switch reason {
            case .noVerifiedAgent:
                return String(
                    localized: "Couldn't verify Codex in this document's terminal",
                    comment: "Copy refusal when the foreground executable is not Codex")
            case .foregroundSSH:
                return String(
                    localized: "Exit SSH to copy this local document path for Codex",
                    comment: "Copy refusal while the associated terminal is inside SSH")
            default: break
            }
        }

        return standardUnavailableDescription(for: reason)
    }
    private static func standardUnavailableDescription(for reason: DocumentNudgeUnavailableReason) -> String {
        switch reason {
        case .foregroundSSH:
            return String(
                localized: "Exit SSH to send this local document path",
                comment: "Unavailable reason for sending a Mac-local document path while the terminal is inside manual SSH"
            )
        case .localTerminalUnverified:
            return String(
                localized: "Couldn't verify a local terminal for this document path",
                comment: "Unavailable reason for sending a Mac-local document path when foreground process evidence is unavailable"
            )
        case .readOnlyRemoteSnapshot:
            return String(
                localized: "Remote Markdown snapshots are read-only and cannot be sent",
                comment: "Unavailable reason for sending a read-only remote Markdown snapshot to an agent"
            )
        case .terminalUnavailable:
            return String(
                localized: "This document's terminal isn't available",
                comment: "Unavailable reason for sending a document when its associated terminal is gone"
            )
        case .requiresLocalTerminal:
            return String(
                localized: "Local document paths can only be sent to a local terminal",
                comment: "Unavailable reason for sending a Mac-local document path to a declared SSH terminal"
            )
        case .noVerifiedAgent:
            return String(
                localized: "Sending is available when a supported agent is waiting in this document's terminal",
                comment: "Unavailable reason when the document's terminal is not running a verified supported agent"
            )
        case .agentIntegrationDisabled(let kind):
            return String(
                localized: "Enable the \(kind.displayName) integration in Settings to send",
                comment: "Unavailable reason when the target agent's integration is disabled in settings"
            )
        case .agentNotReceptive(let kind):
            return String(
                localized: "\(kind.displayName) isn't waiting for input yet",
                comment: "Unavailable reason when the target agent is not currently waiting at its prompt"
            )
        }
    }

    /// Names the agent whenever one was identified — the verified target AND
    /// the agent-specific denials (not receptive, integration disabled): a
    /// disabled "Send to Claude" with the caption explaining why beats an
    /// anonymous button when the gate knows who is there. Generic "Send to
    /// Agent" only when no agent was identified, so the wording still never
    /// claims an agent that wasn't detected. Enabled state and caption come
    /// from the same resolution (one-verdict invariant).
    static func sendButtonTitle(
        for resolution: DocumentNudgeTargetResolution
    ) -> String {
        let namedKind: AgentKind?
        switch resolution {
        case .available(let target):
            namedKind = target.agentKind
        case .unavailable(.agentNotReceptive(let kind)),
            .unavailable(.agentIntegrationDisabled(let kind)):
            namedKind = kind
        case .unavailable:
            namedKind = nil
        }
        guard let namedKind else {
            return String(
                localized: "Send to Agent",
                comment: "Generic send-bar button title when no agent was identified in the target terminal"
            )
        }
        if namedKind == .codex {
            return String(localized: "Copy for Codex", comment: "Document handoff button that opens a clipboard prompt composer")
        }
        return String(
            localized: "Send to \(namedKind.displayName)",
            comment: "Send-bar button title naming the agent identified in the target terminal"
        )
    }
}
