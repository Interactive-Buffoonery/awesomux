import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import os
import SwiftUI

extension GhosttyRuntime {
    @MainActor
    static func openRecentLink(
        _ value: String,
        in sessionID: TerminalSession.ID,
        associatedWith paneID: TerminalPane.ID,
        sessionStore: SessionStore
    ) async {
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID) else {
            return
        }

        if RemoteMarkdownReadRouting.isRemoteFileContext(pane),
            RemoteMarkdownReference.isPotentialPayload(value)
        {
            await openRecentRemoteLink(value, sessionID: sessionID, paneID: paneID, sessionStore: sessionStore)
            return
        }

        if let url = OpenURLAction.resolve(value) {
            await TerminalPRLinks.shared.route(url, sessionID: sessionID, paneID: paneID, store: sessionStore)
            return
        }

        guard MarkdownLinkIntercept.isRelativeDocumentCandidate(value) else {
            terminalLinkOpenFailurePresenter(nil)
            return
        }
        var workingDirectory = pane.workingDirectory
        if pane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata,
            let fresh = await AmxBackend.queryCwd(pane.terminalSessionID)
        {
            workingDirectory = fresh
        }
        guard
            let url = MarkdownLinkIntercept.documentURL(
                forSchemelessPath: value,
                relativeTo: workingDirectory
            )
        else {
            terminalLinkOpenFailurePresenter(nil)
            return
        }
        sessionStore.openDocumentPane(
            fileURL: url,
            in: sessionID,
            associatedWith: paneID
        )
    }

    private static func openRecentRemoteLink(
        _ value: String, sessionID: TerminalSession.ID, paneID: TerminalPane.ID, sessionStore: SessionStore
    ) async {
        guard let path = RemoteMarkdownReference.remotePath(from: value),
            let captured = RemoteMarkdownReadRouting.origin(sessionID: sessionID, paneID: paneID, store: sessionStore),
            let read = await RemoteMarkdownReadRouting.authorize(path: path, origin: captured, store: sessionStore),
            RemoteMarkdownReadRouting.consume(read, store: sessionStore)
        else { return }
        await fetchRecentLink(read, sessionID: sessionID, paneID: paneID, sessionStore: sessionStore)
    }

    private static func fetchRecentLink(
        _ read: RemoteMarkdownReadRouting.Read, sessionID: TerminalSession.ID, paneID: TerminalPane.ID, sessionStore: SessionStore
    ) async {
        let reference = read.reference
        let prepared =
            recentLinkRemoteSnapshotProvider?(reference, sessionID)
            ?? read.fetcher(store: sessionStore).startAttempt(reference, consumer: .failurePresenter, announcementSessionID: sessionID)
        let origin = RemoteMarkdownFetchProgressCoordinator.Origin.surface(paneID: paneID)
        let progress = RemoteMarkdownFetchProgressCoordinator.shared
        _ = progress.begin(
            sessionID: sessionID,
            identity: reference.identity,
            origin: origin
        )
        if prepared.ownsAnnouncements {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownLoading()
        }
        defer {
            progress.finish(
                sessionID: sessionID,
                identity: reference.identity,
                origin: origin
            )
        }
        let attempt = await RemoteMarkdownReadRouting.wait(for: read) { await prepared.value() }
        guard RemoteMarkdownReadRouting.validate(read, store: sessionStore), !Task.isCancelled else { return }
        guard let outcome = attempt.outcome else {
            if attempt.cohort.claimOutcome(sessionID: sessionID) { remoteMarkdownFetchFailurePresenter(nil) }
            return
        }
        let hadVisibleDocument =
            sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?
            .selectedTab != nil
        let previousRemoteIdentity =
            sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?
            .selectedTab?.remoteResourceIdentity
        let currentRemoteIdentity = outcome.snapshot.identity
        let openedID = RemoteMarkdownTabRefresh.apply(
            outcome,
            in: sessionID,
            associatedWith: paneID,
            sessionStore: sessionStore,
            readPolicy: read.attempt.readPolicy,
            selectingTab: true
        )
        // When no document view was mounted, DocumentGroupView's .onChange
        // never fires, so this call is the only announcement. Otherwise
        // speak only for a same-identity in-place refresh, where
        // DocumentGroupView intentionally suppresses "Now showing".
        if openedID != nil,
            !hadVisibleDocument || previousRemoteIdentity == currentRemoteIdentity,
            attempt.cohort.claimOutcome(sessionID: sessionID)
        {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdown(outcome)
        }
    }

    @MainActor
    static func openURLAction(
        _ action: OpenURLAction, from view: GhosttySurfaceNSView,
        capturedOrigin: RemoteMarkdownReadOrigin? = nil, localDestination: TerminalConfig.LocalLinkDestination? = nil
    ) async {
        let workspaceID = view.sessionID
        let paneID = view.paneID
        if let capturedOrigin,
            capturedOrigin.sessionID != workspaceID || capturedOrigin.paneID != paneID
                || RemoteMarkdownReadRouting.current(capturedOrigin, store: view.sessionStore) != capturedOrigin
        {
            return
        }
        guard let pane = view.sessionStore.session(id: workspaceID)?.layout.pane(id: paneID) else {
            if RemoteMarkdownReadRouting.isRemoteFileContext(view.pane), RemoteMarkdownReference.isPotentialPayload(action.value) {
                return
            }
            if let url = action.url {
                openURL(url)
            }
            return
        }

        if RemoteMarkdownReadRouting.isRemoteFileContext(pane), RemoteMarkdownReference.isPotentialPayload(action.value) {
            await openRemoteLink(action, view: view, workspaceID: workspaceID, paneID: paneID, capturedOrigin: capturedOrigin)
            return
        }

        if let url = action.url {
            await TerminalPRLinks.shared.route(
                url, sessionID: workspaceID, paneID: paneID, store: view.sessionStore,
                browserSettings: view.runtime.terminalBrowserSettings, localDestination: localDestination)
            return
        }

        await openRelativeDocument(action, pane: pane, view: view, workspaceID: workspaceID, paneID: paneID)
    }

    private static func openRelativeDocument(
        _ action: OpenURLAction, pane: TerminalPane, view: GhosttySurfaceNSView, workspaceID: TerminalSession.ID, paneID: TerminalPane.ID
    ) async {
        guard MarkdownLinkIntercept.isRelativeDocumentCandidate(action.value) else {
            terminalLinkOpenFailurePresenter(view)
            return
        }

        var workingDirectory = pane.workingDirectory
        if pane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata,
            let fresh = await AmxBackend.queryCwd(pane.terminalSessionID)
        {
            workingDirectory = fresh
        }
        guard
            let url = MarkdownLinkIntercept.documentURL(
                forSchemelessPath: action.value,
                relativeTo: workingDirectory
            )
        else {
            terminalLinkOpenFailurePresenter(view)
            return
        }
        view.sessionStore.openDocumentPane(
            fileURL: url,
            in: workspaceID,
            associatedWith: paneID
        )
    }

    private static func openRemoteLink(
        _ action: OpenURLAction, view: GhosttySurfaceNSView, workspaceID: TerminalSession.ID, paneID: TerminalPane.ID,
        capturedOrigin: RemoteMarkdownReadOrigin?
    ) async {
        guard let path = RemoteMarkdownReference.remotePath(from: action.value),
            let captured = capturedOrigin
                ?? RemoteMarkdownReadRouting.origin(sessionID: workspaceID, paneID: paneID, store: view.sessionStore),
            let read = await RemoteMarkdownReadRouting.authorize(path: path, origin: captured, store: view.sessionStore),
            DeferredPaneEventDispatchGuard.shouldApply(
                capturedSessionID: workspaceID, capturedPaneID: paneID,
                currentSessionID: view.sessionID, currentPaneID: view.paneID
            ),
            RemoteMarkdownReadRouting.consume(read, store: view.sessionStore)
        else { return }
        await fetchRemoteLink(read, view: view, workspaceID: workspaceID, paneID: paneID)
    }

    private static func fetchRemoteLink(
        _ read: RemoteMarkdownReadRouting.Read, view: GhosttySurfaceNSView, workspaceID: TerminalSession.ID, paneID: TerminalPane.ID
    ) async {
        let reference = read.reference
        let prepared = read.fetcher(store: view.sessionStore).startAttempt(
            reference,
            consumer: .failurePresenter,
            announcementSessionID: workspaceID
        )
        let origin = RemoteMarkdownFetchProgressCoordinator.Origin.surface(paneID: paneID)
        let progress = RemoteMarkdownFetchProgressCoordinator.shared
        _ = progress.begin(
            sessionID: workspaceID,
            identity: reference.identity,
            origin: origin
        )
        if prepared.ownsAnnouncements {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownLoading()
        }
        defer {
            progress.finish(
                sessionID: workspaceID,
                identity: reference.identity,
                origin: origin
            )
        }
        let attempt = await RemoteMarkdownReadRouting.wait(for: read) { await prepared.value() }
        guard RemoteMarkdownReadRouting.validate(read, store: view.sessionStore), !Task.isCancelled else { return }
        guard let outcome = attempt.outcome else {
            if attempt.cohort.claimOutcome(sessionID: workspaceID) { remoteMarkdownFetchFailurePresenter(view) }
            return
        }
        // A rejected dispatch means the pane/session moved on while this
        // fetch was in flight — stale, not a failure this call caused, so
        // no alert (matches the pane-recycle guard's existing contract
        // elsewhere: silently drop, don't tell the user their CURRENT
        // pane failed at something that was actually for a past one).
        guard
            DeferredPaneEventDispatchGuard.shouldApply(
                capturedSessionID: workspaceID,
                capturedPaneID: paneID,
                currentSessionID: view.sessionID,
                currentPaneID: view.paneID
            )
        else { return }
        let openedID = RemoteMarkdownTabRefresh.apply(
            outcome,
            in: workspaceID,
            associatedWith: paneID,
            sessionStore: view.sessionStore,
            readPolicy: read.attempt.readPolicy,
            selectingTab: true
        )
        if openedID != nil, attempt.cohort.claimOutcome(sessionID: workspaceID) {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdown(outcome)
        }
    }
}
