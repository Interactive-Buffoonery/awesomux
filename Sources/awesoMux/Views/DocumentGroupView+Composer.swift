import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension DocumentGroupView {

    // MARK: - Composer

    var annotationHandoffPresentation: AnnotationHandoffPresentation {
        switch resolveSendTarget(for: document.id) {
        case .available(let target):
            guard let provider = PlanAnnotationAuthor(agentKind: target.agentKind) else {
                // Annotation authorship requires a PlanAnnotationAuthor mapping;
                // providers outside the annotation protocol (Grok, shells)
                // present the generic disabled affordance instead of a "Send
                // to Grok" button that presentComposer would silently refuse.
                return Self.unmappedProviderHandoffPresentation
            }
            return AnnotationHandoffPresentation(
                title: target.agentKind == .codex
                    ? String(localized: "Copy for Codex", comment: "Annotation handoff action for Codex")
                    : String(
                        localized: "Send to \(provider.displayName)",
                        comment: "Annotation handoff button naming the verified target provider"
                    ),
                isEnabled: true,
                unavailableDescription: nil
            )
        case .unavailable(let reason):
            let isCodexCopy = session.layout.documentSendTarget(for: document.id)?.agentKind == .codex
            return AnnotationHandoffPresentation(
                title: isCodexCopy
                    ? String(localized: "Copy for Codex", comment: "Unavailable Codex annotation handoff action")
                    : String(
                        localized: "Send to Agent",
                        comment: "Disabled annotation handoff button when no verified provider is available"
                    ),
                isEnabled: false,
                unavailableDescription: DocumentPaneSendBar.unavailableDescription(for: reason, forCodexCopy: isCodexCopy)
            )
        }
    }

    /// Disabled handoff affordance for a target outside the annotation
    /// protocol, shaped like the generic unavailable presentation.
    static var unmappedProviderHandoffPresentation: AnnotationHandoffPresentation {
        AnnotationHandoffPresentation(
            title: String(
                localized: "Send to Agent",
                comment: "Disabled annotation handoff button when no verified provider is available"
            ),
            isEnabled: false,
            unavailableDescription: String(
                localized: "This agent doesn't support review annotations",
                comment: "Disabled annotation handoff reason when the document's agent has no annotation protocol mapping"
            )
        )
    }

    /// Opens the existing composer, pinning the document + resolved target it
    /// targets. An optional annotation id makes the popover action an explicit
    /// priority without adding another modal picker.
    func presentComposer(
        selectedAnnotationID: String? = nil,
        openAnnotationIDs: [String]? = nil
    ) {
        guard document.isEditable, document.fileURL.isFileURL,
            case .available(let target) = resolveSendTarget(for: document.id),
            let provider = PlanAnnotationAuthor(agentKind: target.agentKind)
        else { return }
        let displayPath = NudgeComposer.absoluteLocalPath(for: document.fileURL) ?? document.fileURL.path
        let resolvedOpenAnnotationIDs =
            openAnnotationIDs
            ?? tabMemory.render(for: document)?.renderedDoc?.openAnnotationIDs
            ?? []
        handoffStatus = nil
        composerCopyDocumentID = target.agentKind == .codex ? document.id : nil
        composerFocusPaneID = target.agentKind == .codex ? nil : target.id
        composerContext = ComposerContext(
            documentID: document.id,
            fileURL: document.fileURL,
            targetPaneID: target.id,
            providerKind: target.agentKind,
            terminalTitle: target.title,
            workingDirectory: target.workingDirectory,
            title: target.agentKind == .codex
                ? String(localized: "Copy for Codex", comment: "Title of the Codex clipboard prompt composer")
                : String(
                    localized: "Send to \(target.agentKind.displayName)",
                    comment: "Title of the multiline provider handoff composer"
                ),
            seed: NudgeComposer.text(
                AnnotationHandoffInput(
                    provider: provider,
                    displayPath: displayPath,
                    selectedAnnotationID: selectedAnnotationID,
                    openAnnotationIDs: resolvedOpenAnnotationIDs
                )
            )
        )
    }

    /// Restores the document for Copy, or the pinned terminal for Send, when the composer
    /// closes (Cancel, Esc, close button, or a successful send) so keyboard/
    /// VoiceOver focus isn't stranded. Uses the captured pane id — which
    /// `focusSurface` safely no-ops for if it died — rather than re-running the
    /// eligibility probe, so an SSH/unverifiable target still restores focus.
    func restoreFocusAfterComposer() {
        if let documentID = composerCopyDocumentID {
            composerCopyDocumentID = nil
            if displayedDocument?.id == documentID {
                documentFocus.request(documentID)
            }
            return
        }
        guard let paneID = composerFocusPaneID else { return }
        runtime.focusSurface(toPane: paneID)
        composerFocusPaneID = nil
    }

    /// Deterministic send target for a document — the same resolver the send bar
    /// uses, so nil associations recover to a direct sibling and stale explicit
    /// ones fail closed. Keyed by document id (not the current selection) so a
    /// pinned composer resolves against session.layout regardless of the tab shown.
    func currentReviewAgent() -> ReviewAgentDestination? {
        guard sessionStore.selectedSessionID == session.id,
            let pane = sessionStore.session(id: session.id)?.activePane,
            pane.agentKindIsRuntimeEstablished,
            ExecutionContext(plan: pane.executionPlan).capability(.stageLocalDocumentPath).isAllowed,
            let foreground = runtime.foregroundComm(in: pane.id),
            AgentPromptGate.foregroundCommandMatches(pane.agentKind, observedCommand: foreground),
            let generation = runtime.foregroundGeneration(in: pane.id)
        else { return nil }
        let title = RichInputStaging.stagedPayload(pane.title)
        return ReviewAgentDestination(paneID: pane.id, generation: generation, label: "\(pane.agentKind.displayName) · \(title)")
    }

    private func resolveSendTarget(for documentID: DocumentPane.ID) -> DocumentNudgeTargetResolution {
        let integrations = appSettingsStore.agentIntegrations.value
        return DocumentPaneSendBar.resolveHandoffTarget(
            in: session.layout,
            for: documentID,
            isIntegrationEnabled: { Self.isIntegrationEnabled($0, integrations: integrations) },
            agentBinaryPath: { kind in
                switch kind {
                case .claudeCode: integrations.claudeCode.binaryPath
                case .codex: integrations.codex.binaryPath
                case .openCode: integrations.openCode.binaryPath
                case .piAgent: integrations.piAgent.binaryPath
                case .grok: integrations.grok.binaryPath
                case .antigravity: integrations.antigravity.binaryPath
                case .shell, .hermes, .generic: nil
                }
            },
            foregroundComm: { runtime.foregroundComm(in: $0) },
            foregroundGeneration: { runtime.foregroundGeneration(in: $0) },
            verifiedWaitingForegroundGeneration: { runtime.verifiedWaitingForegroundGeneration(in: $0) }
        )
    }

    private static func isIntegrationEnabled(_ kind: AgentKind, integrations: AgentIntegrationsConfig) -> Bool {
        switch kind {
        case .claudeCode: integrations.claudeCode.enabled
        case .codex: integrations.codex.enabled
        case .openCode: integrations.openCode.enabled
        case .piAgent: integrations.piAgent.enabled
        case .grok: integrations.grok.enabled
        case .antigravity: integrations.antigravity.enabled
        case .shell, .hermes, .generic: false
        }
    }
    /// Copies Codex drafts; stages other providers into the PINNED terminal.
    /// Codex availability authorizes clipboard delivery only. Re-resolves the
    /// pinned document at submit (the target may have died or its association
    /// changed while the composer was open) and refuses to send if the resolved
    /// target no longer matches — a tab switch can't retarget the paste. The
    /// payload is control-char sanitized before it reaches the live PTY. `.failed`
    /// keeps the composer open with the draft intact.
    func stageComposerText(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        guard let currentDocument = session.layout.firstDocumentGroup?.tab(id: context.documentID),
            currentDocument.fileURL == context.fileURL,
            currentDocument.isEditable,
            currentDocument.fileURL.isFileURL
        else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized:
                        "Couldn't copy — the reviewed document changed or is no longer editable. Close this composer and reopen Copy for Codex.",
                    comment: "Copy refusal when the pinned document changed")
                : String(
                    localized:
                        "Couldn't send — the reviewed document changed or is no longer editable. Close this composer and reopen Send to Agent.",
                    comment: "Composer refusal when the captured local document identity changed"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        guard NudgeComposer.absoluteLocalPath(for: context.fileURL) != nil else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized:
                        "Couldn't copy — this file path contains control or direction-formatting characters. Your draft is preserved.",
                    comment: "Copy refusal when the exact document path is unsafe")
                : String(
                    localized:
                        "Couldn't send — this file path contains control or direction-formatting characters that cannot be pasted exactly. Your draft is preserved.",
                    comment: "Composer refusal when path sanitization would name a different file"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        return stageForCurrentTarget(draft, in: context)
    }

    private func stageForCurrentTarget(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        let resolution = resolveSendTarget(for: context.documentID)
        guard case .available(let target) = resolution, target.id == context.targetPaneID else {
            let reason: String
            if case .unavailable(let why) = resolution {
                reason = DocumentPaneSendBar.unavailableDescription(for: why, forCodexCopy: context.providerKind == .codex)
            } else {
                reason =
                    context.providerKind == .codex
                    ? String(
                        localized: "Couldn't copy — this document's terminal isn't available",
                        comment: "Copy refusal when the associated terminal is unavailable")
                    : String(
                        localized: "Couldn't send — this document's terminal isn't available",
                        comment: "Composer failure when a document has no eligible send target"
                    )
            }
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        guard target.agentKind == context.providerKind else {
            let reason =
                context.providerKind == .codex
                ? String(
                    localized: "Couldn't copy — this document's agent changed. Close this composer and reopen the handoff action.",
                    comment: "Copy refusal when the pinned provider changed")
                : String(
                    localized: "Couldn't send — the receiving terminal's agent changed. Close this composer and reopen Send to Agent.",
                    comment: "Composer refusal when the pinned pane now has a different provider"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        return deliverComposerText(draft, in: context)
    }

    private func deliverComposerText(_ draft: String, in context: ComposerContext) -> RichInputSendResult {
        let payload = RichInputStaging.stagedPayload(draft)
        guard !payload.isEmpty else {
            let reason =
                context.providerKind == .codex
                ? String(localized: "Nothing to copy", comment: "Copy refusal for an empty sanitized prompt")
                : String(
                    localized: "Nothing to send",
                    comment: "Composer failure when the draft is empty after sanitizing"
                )
            TerminalAccessibilityAnnouncer.announce(reason)
            return .failed(reason)
        }
        if context.providerKind == .codex {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(payload, forType: .string) else {
                let reason = String(
                    localized: "Couldn't copy — your draft is preserved. Try again.",
                    comment: "Clipboard handoff failure with the composer still open")
                TerminalAccessibilityAnnouncer.announce(reason)
                return .failed(reason)
            }
            let message = String(
                localized: "Copied for Codex — paste when ready", comment: "Visible and spoken confirmation after copying a document prompt"
            )
            handoffStatus = message
            TerminalAccessibilityAnnouncer.announce(message)
            return .sent
        }
        if runtime.sendText(payload, toPane: context.targetPaneID) {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Pasted into this document's terminal — press Return there to send",
                    comment: "VoiceOver announcement after staging composed text into the associated terminal prompt"
                )
            )
            return .sent
        }
        let reason = String(
            localized: "Couldn't send — this document's terminal isn't running",
            comment: "Composer failure when the target terminal's process has exited"
        )
        TerminalAccessibilityAnnouncer.announce(reason)
        return .failed(reason)
    }
}

struct ReviewAgentDraftPresentation: Identifiable {
    let id = UUID()
    let source: PullRequestAgentDraftSource
    let destination: ReviewAgentDestination?
}

struct ReviewAgentDestination: Equatable {
    let paneID: TerminalPane.ID
    let generation: AgentForegroundIncarnation
    let label: String
}

/// Pins the document + resolved target a composer targets, captured when it
/// opens so a later tab switch can't retarget the send or focus restore.
struct ComposerContext: Identifiable {
    let id = UUID()
    let documentID: DocumentPane.ID
    let fileURL: URL
    let targetPaneID: TerminalPane.ID
    let providerKind: AgentKind
    let terminalTitle: String
    let workingDirectory: String
    let title: String
    let seed: String
}

struct DocumentNudgeSendBarID: Hashable {
    let documentID: DocumentPane.ID
    let shellActivity: ShellActivity?
    let agentKind: AgentKind?
    let agentState: AgentState?

    init(documentID: DocumentPane.ID, target: TerminalPane?) {
        self.documentID = documentID
        shellActivity = target?.shellActivity
        agentKind = target?.agentKind
        agentState = target?.agentState
    }
}

enum DocumentPaneMode {
    case document
    case files
}
