import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    var projectTranscriptBrowserContext: ProjectTranscriptBrowserContext? {
        Self.projectTranscriptBrowserContext(
            store: sessionStore, integrations: appSettingsStore.agentIntegrations.value
        )
    }

    @MainActor
    static func projectTranscriptBrowserContext(
        store: SessionStore, integrations: AgentIntegrationsConfig
    ) -> ProjectTranscriptBrowserContext? {
        guard let session = store.selectedSession,
            let pane = session.activePane,
            WorkspacePaneCapabilities.terminal(pane).localFileAccess,
            pane.workingDirectory.hasPrefix("/"),
            pane.workingDirectory.utf8.count <= 4096
        else { return nil }
        return ProjectTranscriptBrowserContext(
            sessionID: session.id, paneID: pane.id, directory: pane.workingDirectory,
            integrations: integrations
        )
    }

    func browseProjectTranscripts() {
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented else { return }
        guard let context = projectTranscriptBrowserContext else {
            if let pane = sessionStore.selectedSession?.activePane,
                !WorkspacePaneCapabilities.terminal(pane).localFileAccess
            {
                showAgentTranscriptFailureAlert(.unavailable(.remoteExecution))
            } else {
                AppDialog.notice(
                    String(
                        localized: "No Project Directory",
                        comment: "Alert title when project transcripts have no local directory to inspect"
                    ),
                    String(
                        localized: "Choose a local terminal with a reported working directory, then try again.",
                        comment: "Explanation when project transcript browsing has no local directory"
                    ))
            }
            return
        }
        projectTranscriptOpenTask?.cancel()
        projectTranscriptFocusIntent?.cancel()
        projectTranscriptFocusIntent = nil
        projectTranscriptRenderGate.invalidate()
        projectTranscriptBrowserRequest = ProjectTranscriptBrowserRequest(context: context)
    }

    func openProjectTranscript(
        _ entry: AgentProjectTranscriptEntry,
        request: ProjectTranscriptBrowserRequest
    ) {
        guard projectTranscriptBrowserRequest?.id == request.id,
            projectTranscriptBrowserContext == request.context
        else { return }
        projectTranscriptOpenTask?.cancel()
        projectTranscriptFocusIntent?.cancel()
        let context = request.context
        var focusIntent = documentTabActions.beginFocusIntentDismissingSheet(
            in: NSApp.awesoMuxPrimaryContentWindow, initiatingEvent: NSApp.currentEvent,
            isContextCurrent: { [sessionStore, appSettingsStore] in
                Self.projectTranscriptBrowserContext(
                    store: sessionStore, integrations: appSettingsStore.agentIntegrations.value
                ) == context
            }
        )
        projectTranscriptFocusIntent = focusIntent
        projectTranscriptBrowserRequest = nil
        let gate = projectTranscriptRenderGate
        let stamp = gate.claim()
        projectTranscriptOpenTask = Task { @MainActor in
            defer { focusIntent?.cancel() }
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Opening agent transcript.",
                    comment: "VoiceOver announcement when rendering a pane's agent transcript starts"
                ))
            let worker = Task.detached(priority: .userInitiated) {
                AgentTranscriptOpener.openProjectTranscript(
                    entry, projectDirectory: URL(fileURLWithPath: request.context.directory),
                    shouldCommit: { !Task.isCancelled && gate.isCurrent(stamp) }
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, gate.isCurrent(stamp),
                projectTranscriptBrowserContext == request.context
            else {
                if case .success(let opened) = result {
                    AgentTranscriptStore().completeWrite(at: opened.fileURL)
                    SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
                }
                return
            }
            AgentTranscriptCompletion.apply(
                result,
                paneID: request.context.paneID,
                store: sessionStore,
                completeWrite: { AgentTranscriptStore().completeWrite(at: $0) },
                schedulePrune: { SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore) },
                alert: showAgentTranscriptFailureAlert,
                requestFocus: { tabID, sessionID in
                    if documentTabActions.requestFocusAfterSheet(for: tabID, in: sessionID, intent: focusIntent) {
                        focusIntent = nil
                    }
                }
            )
        }
    }

    /// Renders the active pane's agent session to Markdown and opens it beside
    /// the terminal.
    ///
    /// The render is a detached task because it is real work: up to 32 MiB read
    /// and converted, measured at 0.34 s for a 27 MB Claude session. Everything
    /// the render needs is copied out of the pane first, so a pane closing
    /// mid-render cannot be observed half-way. Completion resolves the pane's
    /// current owner and discards the open if that pane has closed.
    func openAgentTranscriptForActivePane() {
        // Same first line as Show Scrollback: this command is gated on
        // `isAnySheetPresented`, so a stale wedge would leave it silently dead.
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession,
            let pane = session.layout.pane(id: session.activePaneID)
        else {
            return
        }
        let identity = AgentTranscriptPaneInputs.lookupIdentity(
            paneKind: pane.agentKind,
            liveSessionID: sessionStore.agentProviderSessionID(for: pane.id),
            lastEnded: sessionStore.lastEndedAgentTranscriptIdentity(for: pane.id)
        )
        let attempts = AgentTranscriptPaneInputs.resolutionAttempts(
            for: identity?.agentKind ?? pane.agentKind,
            integrations: appSettingsStore.agentIntegrations.value
        )
        guard !attempts.isEmpty else {
            let reason = AgentTranscriptPaneInputs.emptyLookupReason(
                paneKind: pane.agentKind,
                lastEndedKind: sessionStore.lastEndedAgentKind(for: pane.id)
            )
            showAgentTranscriptFailureAlert(.unavailable(reason))
            return
        }
        let executionPlan = pane.executionPlan
        let reportedSessionID = identity?.sessionID
        let paneID = pane.id
        var focusIntent = documentTabActions.beginFocusIntent()

        Task { @MainActor in
            defer { focusIntent?.cancel() }
            // Matches the remote-Markdown document load: announce the start,
            // then the outcome. Failure keeps announcing through its alert.
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Opening agent transcript.",
                    comment: "VoiceOver announcement when rendering a pane's agent transcript starts"
                )
            )
            let result = await Task.detached(priority: .userInitiated) {
                () -> Result<OpenedAgentTranscript, AgentTranscriptOpenFailure> in
                var firstFailure: AgentTranscriptOpenFailure?
                for attempt in attempts {
                    let outcome = AgentTranscriptOpener.open(
                        agentKind: attempt.kind,
                        executionPlan: executionPlan,
                        configHome: attempt.configHome,
                        reportedSessionID: reportedSessionID
                    )
                    if case .failure(let failure) = outcome {
                        firstFailure = firstFailure ?? failure
                        continue
                    }
                    return outcome
                }
                return .failure(firstFailure ?? .unavailable(.notFound))
            }.value

            AgentTranscriptCompletion.apply(
                result,
                paneID: paneID,
                store: sessionStore,
                completeWrite: { AgentTranscriptStore().completeWrite(at: $0) },
                schedulePrune: { SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore) },
                alert: showAgentTranscriptFailureAlert,
                requestFocus: { tabID, sessionID in
                    guard let intent = focusIntent else { return }
                    if documentTabActions.requestFocus(
                        for: tabID,
                        in: sessionID,
                        intent: intent
                    ) {
                        focusIntent = nil
                    }
                }
            )
        }
    }

    /// Re-fetches the remote Markdown file behind one document tab. Same apply
    /// path as restore re-fetch and the live link open — policy + openDocumentPane.
    func refreshRemoteMarkdown(
        sessionID: TerminalSession.ID,
        documentID: DocumentPane.ID,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let session = sessionStore.session(id: sessionID),
            let tab = session.layout.firstDocumentGroup?.tab(id: documentID),
            let identity = tab.remoteResourceIdentity
        else {
            completion()
            return
        }
        Task { @MainActor in
            defer { completion() }
            _ = await RemoteMarkdownTabRefresh.refresh(
                identity: identity,
                documentID: documentID,
                in: sessionID,
                associatedWith: tab.associatedTerminalPaneID,
                sessionStore: sessionStore,
                selectingTab: true,
                announceOutcome: true,
                coordinator: remoteMarkdownRefreshCoordinator
            )
        }
    }
}

extension AwesoMuxApp {
    /// The send bar's Resume button refuses first responder, so this command
    /// provides Full Keyboard Access and switch control. Both routes use
    /// `AgentTranscriptResumeStaging`'s in-flight guard so concurrent invocations
    /// cannot stage the payload twice.
    func resumeSelectedTranscriptSession() {
        guard let session = sessionStore.selectedSession,
            let tab = selectedSessionTranscriptTab,
            let identity = tab.agentTranscriptIdentity
        else {
            // Say so rather than returning silently. The command stays enabled
            // precisely so this path is reachable — see `noTranscriptSelected`.
            showResumeUnavailableAlert(.noTranscriptSelected)
            return
        }
        Task { @MainActor in
            let outcome = await AgentTranscriptResumeStaging.stage(
                identity: identity,
                documentID: tab.id,
                layout: session.layout,
                integrations: appSettingsStore.agentIntegrations.value,
                foregroundComm: { ghosttyRuntime.foregroundComm(in: $0) },
                sendText: { ghosttyRuntime.sendText($0, toPane: $1) }
            )
            switch outcome {
            case .staged:
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Pasted into this transcript's terminal — press Return there to resume",
                        comment: "VoiceOver announcement after staging a resume command into the associated terminal"
                    ),
                    // `.high`, because staging changes the terminal's contents
                    // and the surface posts `.valueChanged` for that in the same
                    // breath. At `.medium` the content change won and a
                    // VoiceOver user heard the command text read out with no
                    // indication of what had happened to it — verified live.
                    // This sentence carries the whole staged-not-run
                    // distinction, which is the point of never auto-submitting.
                    priority: .high
                )
            case .alreadyStaging:
                // Not a denial — nothing is wrong — but silence here would be
                // this route's version of a dead command: the button's
                // disabled state and busy label never reach someone driving
                // the menu, and the probe can take seconds on a cold directory
                // walk. Mirror the button's busy sentence instead. The button
                // route speaks the identical sentence for the mirror-image
                // race (a click while the menu owns the probe).
                TerminalAccessibilityAnnouncer.announceResumeAlreadyChecking()
            case .unavailable(let reason):
                // An alert rather than the button's inline caption: this route
                // can run while the send bar is scrolled out of view, and a
                // denial nobody can see reads as a dead menu item. Same warning
                // shape as the transcript-open failure below.
                showResumeUnavailableAlert(reason)
            }
        }
    }

    private func showResumeUnavailableAlert(
        _ reason: AgentTranscriptResumeUnavailableReason
    ) {
        AppDialog.notice(
            String(
                localized: "Can't Resume This Session",
                comment: "Alert title shown when a transcript's resume command cannot be staged."),
            DocumentPaneSendBar.resumeUnavailableDescription(for: reason))
    }

    private func showAgentTranscriptFailureAlert(_ failure: AgentTranscriptOpenFailure) {
        AppDialog.notice(
            String(
                localized: "No Agent Transcript",
                comment: "Alert title shown when awesoMux cannot open a pane's agent transcript."),
            AgentTranscriptOpener.unavailableDescription(for: failure))
    }
}
