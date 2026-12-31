import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneSendBar {

    var body: some View {
        HStack(spacing: 0) {
            if let origin = pane.remoteSnapshotOrigin {
                remoteSnapshotControls(origin: origin)
            } else if let identity = pane.agentTranscriptIdentity {
                // Resume REPLACES Send on a transcript tab rather than sitting
                // beside it: a transcript is not editable, so it can hold no
                // review comments, and Send to Agent would have nothing to send.
                resumeControl(identity: identity)
            } else if pane.generatedDocumentKind == .branchChanges {
                branchChangesControls
            } else if pane.generatedDocumentKind != nil {
                readOnlyGeneratedDocumentLabel
            } else {
                // Resolve once per render: the resolution issues a live foreground
                // probe, and the title, the unavailable description, and the
                // caption all derive from the same verdict (one-verdict invariant).
                let resolution = nudgeResolution
                let unavailableDescription = sendUnavailableDescription(for: resolution)
                VStack(spacing: 3) {
                    SendToAgentButton(
                        purpose: isCodexCopy ? .copyForCodex : .sendToAgent,
                        title: isCodexCopy
                            ? String(localized: "Copy for Codex", comment: "Document handoff action for the associated Codex terminal")
                            : Self.sendButtonTitle(for: resolution),
                        failed: nudgeFailed,
                        unavailableDescription: unavailableDescription,
                        action: requestCompose
                    )
                    .frame(height: 28)
                    if let handoffStatus, case .available(let target) = resolution, target.agentKind == .codex {
                        Text(handoffStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.aw.text2)
                    }
                    if let unavailableDescription {
                        // Visible "why" for the disabled state. The button's
                        // accessibility label already speaks the same string,
                        // so the caption hides from VoiceOver to avoid a
                        // double announcement.
                        Text(unavailableDescription)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.aw.text2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(DocumentPaneChrome.barBackground(edge: .top))
        // The resolved notice floats as a small toast centered above the
        // full-width Send button rather than sharing its row — the button spans
        // the bar, so there's no in-line room for it (INT-683). The overlay
        // draws upward out of the bar's top edge over the pane, and never
        // reflows the button.
        .overlay(alignment: .top) {
            if showAllResolvedNotice {
                AllCommentsResolvedNotice {
                    showAllResolvedNotice = false
                }
                .offset(y: -30)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showAllResolvedNotice)
        .accessibilityElement(children: .contain)
        // Structured reset: when nudgeFailed flips true, sleep 2s then clear it.
        .task(id: nudgeFailed) {
            guard nudgeFailed else { return }
            try? await ContinuousClock().sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            // A typed Resume denial must NOT share this flash: its reason is
            // world state (the log is gone, an agent took the terminal), and
            // both the caption and the button's accessibility label derive
            // from it. Persist it until the verdict changes or the next
            // attempt, so a VoiceOver user who missed the one-shot
            // announcement can still read why from the button itself.
            guard resumeFailure == nil else { return }
            nudgeFailed = false
        }
        // The typed Resume denial's lifetime: the reason it names is state of
        // the world, so it clears when that state changes (the verdict flips)
        // or when the next attempt starts, never on a timer. On a plain
        // document there is no Resume control and nothing to clear.
        .onChange(of: resumeVerdict) {
            guard pane.agentTranscriptIdentity != nil else { return }
            resumeFailure = nil
            nudgeFailed = false
        }
    }
}

extension DocumentPaneSendBar {

    // MARK: - Resume

    /// The transcript tab's primary action: stage this session's resume command
    /// into the adjacent terminal, never submit it.
    @ViewBuilder
    private func resumeControl(identity: AgentTranscriptIdentity) -> some View {
        let verdict = resumeVerdict
        let unavailableDescription = Self.resumeUnavailableDescription(for: verdict)
        // A click-time failure has its own sentence, and the verdict that
        // produced the button is often still `.eligible` when it happens (the
        // log went missing, an agent took the foreground during the probe).
        // Shown as the caption so the reason is visible, not only spoken.
        let failureDescription = resumeFailure.map(Self.resumeUnavailableDescription(for:))
        let caption = unavailableDescription ?? failureDescription
        VStack(spacing: 3) {
            SendToAgentButton(
                purpose: .resumeSession,
                title: String(
                    localized: "Resume \(identity.agentKind.displayName)",
                    comment: "Send-bar button title on a transcript tab, naming the agent to resume"
                ),
                failed: nudgeFailed,
                failureDescription: failureDescription,
                isBusy: resumeInFlight,
                unavailableDescription: unavailableDescription,
                action: { stageResume(identity: identity) }
            )
            .frame(height: 28)
            if let caption {
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.aw.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// The cheap half of the policy — association, local execution, and the
    /// target's live foreground process.
    ///
    /// Deliberately does NOT probe the provider's session log: that is a
    /// directory walk, and this recomputes on every render of the bar. The
    /// log-still-exists check belongs at click time, in `stageResume`.
    private var resumeVerdict: AgentTranscriptResumeVerdict {
        let target = session.layout.documentNudgeTarget(for: pane.id)
        let observedComm: String? = {
            guard case .available(let resolved) = target else { return nil }
            return runtime.foregroundComm(in: resolved.id)
        }()
        return AgentTranscriptResumePolicy.verdict(
            target: target,
            observedForegroundCommand: observedComm,
            identity: pane.agentTranscriptIdentity
        )
    }

    static func resumeUnavailableDescription(
        for verdict: AgentTranscriptResumeVerdict
    ) -> String? {
        guard case .unavailable(let reason) = verdict else { return nil }
        return resumeUnavailableDescription(for: reason)
    }

    static func resumeUnavailableDescription(
        for reason: AgentTranscriptResumeUnavailableReason
    ) -> String {
        switch reason {
        case .terminalUnavailable:
            return String(
                localized: "This transcript's terminal isn't available",
                comment: "Unavailable reason for resuming a session when its associated terminal is gone"
            )
        case .requiresLocalTerminal:
            return String(
                localized: "Sessions can only be resumed in a local terminal",
                comment: "Unavailable reason for resuming a session into a terminal that runs over SSH"
            )
        case .foregroundUnverified:
            return String(
                localized: "Couldn't verify what's running in this transcript's terminal",
                comment: "Unavailable reason for resuming a session when foreground process evidence is unavailable"
            )
        case .agentRunning:
            return String(
                localized: "This session is still running and can’t be resumed",
                comment: "Unavailable reason for resuming a session while an agent still holds the terminal"
            )
        case .foregroundBusy:
            return String(
                localized: "Resume is available at a shell prompt — this terminal is busy",
                comment: "Unavailable reason for resuming a session while a non-shell program holds the terminal"
            )
        case .transcriptMissing:
            return String(
                localized: "This session's log is no longer available, so it can't be resumed",
                comment: "Unavailable reason for resuming a session whose provider log has been deleted"
            )
        case .noResumeSyntax(let kind):
            return String(
                localized: "awesoMux doesn't know how to resume a \(kind.displayName) session",
                comment: "Unavailable reason for resuming a provider awesoMux has no resume command for"
            )
        case .noTranscriptSelected:
            return String(
                localized: "Select an agent transcript tab first — Resume acts on the transcript you're reading",
                comment:
                    "Unavailable reason for resuming when the selected document tab is not an agent transcript"
            )
        }
    }

    /// Stages `claude --resume`, `codex resume`, or `pi --session` into the
    /// adjacent terminal as an editable draft.
    ///
    /// Never auto-submitted, matching the shipped Send to Agent posture: the
    /// user presses Return.
    ///
    /// The ladder itself — eligibility, the detached session-log probe, the
    /// foreground recheck, and the separator that keeps the staged line off the
    /// end of a half-typed command — lives in `AgentTranscriptResumeStaging`,
    /// because the menu/palette command runs the identical sequence and this
    /// button cannot be reached by keyboard at all.
    private func stageResume(identity: AgentTranscriptIdentity) {
        guard !resumeInFlight else { return }
        resumeInFlight = true
        resumeFailure = nil
        nudgeFailed = false
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Checking this session's log",
                comment: "VoiceOver announcement when Resume starts probing whether the session log still exists"
            )
        )
        Task { @MainActor in
            let outcome = await AgentTranscriptResumeStaging.stage(
                identity: identity,
                documentID: pane.id,
                layout: session.layout,
                integrations: appSettingsStore.agentIntegrations.value,
                foregroundComm: { runtime.foregroundComm(in: $0) },
                sendText: { runtime.sendText($0, toPane: $1) }
            )
            resumeInFlight = false
            switch outcome {
            case .staged:
                nudgeFailed = false
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Pasted into this transcript's terminal — press Return there to resume",
                        comment: "VoiceOver announcement after staging a resume command into the associated terminal"
                    ),
                    // See the matching call in `AwesoMuxApp`: at `.medium` the
                    // terminal's own `.valueChanged` for the newly staged text
                    // preempted this, so the user heard the command but not
                    // that it was staged rather than run.
                    priority: .high
                )
            case .alreadyStaging:
                // The menu/palette command owns this document's send.
                // Reporting a failure the user did not cause would be a lie —
                // but staying silent would be this click's version of a dead
                // command: this route's local busy state never saw the other
                // route's probe, so without speech nothing here distinguishes
                // "already checking" from an ignored click. Same sentence and
                // priority as the app-level route.
                TerminalAccessibilityAnnouncer.announceResumeAlreadyChecking()
            case .unavailable(let reason):
                reportResumeUnavailable(reason)
            }
        }
    }

    private func reportResumeUnavailable(_ reason: AgentTranscriptResumeUnavailableReason) {
        resumeFailure = reason
        nudgeFailed = true
        TerminalAccessibilityAnnouncer.announce(Self.resumeUnavailableDescription(for: reason))
    }

    // MARK: - Composer

    /// Opens the composer (hosted by the enclosing group) when the target is
    /// eligible; otherwise reports the reason on the button rather than opening a
    /// composer that can't send. The composer replaces the old one-shot send: the
    /// user revises or extends the review nudge before staging it.
    private func requestCompose() {
        let resolution = nudgeResolution
        guard case .available = resolution else {
            reportNudgeUnavailable(resolution)
            return
        }
        onCompose()
    }

    private func reportNudgeUnavailable(_ resolution: DocumentNudgeTargetResolution) {
        nudgeFailed = true
        TerminalAccessibilityAnnouncer.announce(
            sendUnavailableDescription(for: resolution)
                ?? String(
                    localized: "Couldn't send — this document's terminal isn't available",
                    comment: "VoiceOver announcement when a document has no eligible send target"
                )
        )
    }

}
