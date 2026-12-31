import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension DocumentGroupView {

    func captureScrollPosition() -> Bool {
        if let (tabID, capture) = pullRequestScrollCapture, tabID == document.id {
            tabMemory.storePullRequestScroll(capture(), for: document)
        }
        if let anchor = scrollAnchorCapture.registeredCapture(for: document.id)?() {
            tabMemory.storeScrollAnchor(anchor, for: document)
        }
        guard let (tabID, capture) = annotationDraftCapture, tabID == document.id,
            let draft = capture()
        else { return false }
        tabMemory.storeAnnotationDraft(draft, for: document)
        return true
    }

    func syncRevisionMonitor(for group: AwesoMuxCore.DocumentGroup) {
        revisionMonitor.sync(
            tabs: group.tabs,
            selectedTabID: group.selectedTabID,
            companionTabID: group.companion?.tabID,
            cachedSource: { tabMemory.render(for: $0)?.renderedDoc?.source }
        )
    }

    var revisionAutoCollapseTaskID: RevisionAutoCollapseTaskID {
        let indicator = revisionMonitor.indicator(for: document)
        return RevisionAutoCollapseTaskID(
            generation: indicator?.generation,
            canRun: indicator?.presentation == .expanded
                && mode == .document
                && terminalContent == nil
                && controlActiveState != .inactive
                && !revisionInteractionActive
        )
    }

    func setFilesVisible(_ visible: Bool) {
        if !visible {
            fileBrowserFocusRequestID = nil
        }
        guard visible != (mode == .files) else { return }
        if visible {
            fileBrowserFocusRequestID = nil
            // Entering Files mode unmounts DocumentPaneView, killing the
            // capture closure's coordinator. Capture before changing mode.
            if let capture = scrollAnchorCapture.registeredCapture(for: document.id) {
                tabMemory.storeScrollAnchor(
                    capture(),
                    for: document
                )
            }
            scrollAnchorCapture.stopAcceptingRegistrations()
            revisionMonitor.collapse(for: document)
            revisionInteractionActive = false
        } else {
            scrollAnchorCapture.resumeAcceptingRegistrations()
        }
        mode = visible ? .files : .document
    }

    func scrollFragmentTargetToTop(tabID: DocumentPane.ID) -> Bool {
        guard
            let currentGroup = sessionStore.session(id: session.id)?.layout.documentGroup(id: group.id),
            let target = currentGroup.tab(id: tabID)
        else { return false }
        return DocumentGroupFragmentLanding.scrollToTop(
            tabID: tabID,
            access: scrollAnchorCapture,
            storeAnchor: { anchor in
                tabMemory.storeScrollAnchor(anchor, for: target)
            }
        )
    }

    func consumeFileBrowserRequest() {
        guard !isCompanion else { return }
        guard
            let request = documentTabActions.consumeFileBrowserRequest(
                in: session.id,
                groupID: group.id,
                documentID: document.id
            )
        else { return }
        guard
            group.selectedTabID == document.id
        else {
            return
        }
        setFilesVisible(true)
        fileBrowserFocusRequestID = request.id
    }

    func requestDocumentFocus(_ tabID: DocumentPane.ID) {
        if displayedDocument?.id == tabID, displayedDocument?.issueIdentity != nil {
            issueReaderFocused = true
        } else {
            documentFocus.request(tabID)
        }
    }

    func applyPendingFocusRequest() {
        guard
            let tabID = displayedDocument?.id,
            let currentGroup = sessionStore.session(id: session.id)?.layout.firstDocumentGroup,
            tabID == (isCompanion ? currentGroup.companion?.tabID : currentGroup.selectedTabID),
            let request = documentTabActions.consumeFocusRequest(in: session.id, tabID: tabID)
        else { return }
        setFilesVisible(false)
        if let intent = request.intent, intent.waitsForSheetDismissal {
            documentFocus.request(tabID, preserving: intent)
        } else {
            request.intent?.cancel()
            requestDocumentFocus(tabID)
        }
    }

    var selectedTaskProgress: TaskProgress? {
        guard let progress = tabMemory.render(for: document)?.renderedDoc?.taskProgress,
            progress.total > 0
        else {
            return nil
        }
        return progress
    }

    var filesToggleHelp: String {
        // Before the remote branch: browsing ends in `replaceDocumentTab`, which
        // is gated on `isEditable`, so on a transcript the toggle is a dead end
        // and has to say why rather than fall through to "Show Markdown files
        // in …" — or, worse, to the remote-snapshot sentence for a local file.
        if document.generatedDocumentKind == .agentTranscript {
            return String(
                localized: "Rendered agent transcripts can't browse to other files",
                comment: "Help text for the Files toggle when the visible document is a rendered agent transcript"
            )
        }
        if document.generatedDocumentKind == .branchChanges {
            return String(
                localized: "Rendered branch changes can't browse to other files",
                comment: "Help text for the Files toggle when the visible document is a rendered branch diff"
            )
        }
        if let origin = document.remoteSnapshotOrigin {
            return String(
                localized: "Remote snapshot from \(origin)",
                comment: "Help text for the Files toggle when the visible document is a read-only remote snapshot"
            )
        }
        if document.generatedDocumentKind != nil {
            return String(
                localized: "Generated documents can't browse to other files",
                comment: "Help text for the Files toggle when a generated document has unknown provenance"
            )
        }
        if mode == .files {
            return String(
                localized: "Back to \(document.title)",
                comment: "Help text for the Files toggle while the file browser is showing"
            )
        }
        guard
            let rootURL = DocumentFileBrowserView.rootURL(
                in: session,
                associatedWith: document.associatedTerminalPaneID
            )
        else {
            return String(
                localized: "Show Markdown files from this document's terminal folder",
                comment: "Help text for the Files toggle when no browse folder is known yet"
            )
        }
        return String(
            localized: "Show Markdown files in \(rootURL.path)",
            comment: "Help text for the Files toggle naming the folder it will browse"
        )
    }
}
