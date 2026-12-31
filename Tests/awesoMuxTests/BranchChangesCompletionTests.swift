import Foundation
import Testing

@testable import AwesoMuxCore
@testable import awesoMux

@MainActor
@Suite("Branch changes completion")
struct BranchChangesCompletionTests {

    // MARK: - Fixtures

    /// A render result standing in for one the opener produced. The file is
    /// never created: nothing here reads the bytes back, only whether the write
    /// was claimed as awesoMux's own. Unique per call, because the self-write
    /// registry is a process-wide static shared with every other test.
    func render(
        markdown: String,
        branch: String? = "feature/x"
    ) throws -> OpenedBranchChanges {
        OpenedBranchChanges(
            fileURL: FileManager.default.temporaryDirectory
                .appending(path: "awesomux-completion-\(UUID().uuidString).branch-changes.md"),
            identity: try #require(
                BranchChangesIdentity(
                    gitBranch: branch,
                    baseRef: "refs/remotes/origin/main",
                    repositoryName: "awesomux"
                )
            ),
            source: markdown
        )
    }

    func pane(_ title: String) -> TerminalPane {
        TerminalPane(title: title, workingDirectory: "/tmp", executionPlan: .local)
    }

    // MARK: - The tab that asked

    @Test("a refresh after a branch switch replaces its originating tab")
    func branchSwitchRefreshReplacesOriginatingTab() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let originalIdentity = try #require(
            BranchChangesIdentity(
                gitBranch: "feature/old",
                baseRef: "refs/remotes/origin/main",
                repositoryName: "awesomux"
            )
        )
        let originalURL = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-origin-\(UUID().uuidString).branch-changes.md")
        let existing = try #require(
            store.openDocumentPane(
                fileURL: originalURL,
                in: session.id,
                associatedWith: terminal.id,
                branchChangesIdentity: originalIdentity
            )
        )
        let originalTab = try #require(
            store.session(id: session.id)?.layout.firstDocumentGroup?.tab(id: existing)
        )
        var documentMemory = DocumentTabMemory()
        documentMemory.setCollapsedSections(["Sources/App.swift"], for: originalTab)
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: terminal.id)
        let result = try render(markdown: "# live\n", branch: "feature/new")
        var changedComparisons: [BranchChangesIdentity] = []
        var focusRequests: [(DocumentPane.ID, TerminalSession.ID)] = []

        BranchChangesCompletion.apply(
            .success(result),
            paneID: terminal.id,
            originatingDocumentID: existing,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { Issue.record("unexpected failure alert: \($0)") },
            comparisonDidChange: { changedComparisons.append($0) },
            requestFocus: { focusRequests.append(($0, $1)) }
        )

        let group = try #require(store.session(id: session.id)?.layout.firstDocumentGroup)
        let refreshed = try #require(group.tab(id: existing))
        #expect(group.tabs.count == 1)
        #expect(refreshed.fileURL == result.fileURL.standardizedFileURL)
        #expect(refreshed.title == result.identity.documentTitle)
        #expect(refreshed.associatedTerminalPaneID == terminal.id)
        #expect(refreshed.branchChangesIdentity == result.identity)
        #expect(refreshed.generatedDocumentKind == .branchChanges)
        #expect(documentMemory.collapsedSections(for: refreshed).isEmpty)
        #expect(changedComparisons == [result.identity])
        #expect(focusRequests.count == 1)
        #expect(focusRequests.first?.0 == existing)
        #expect(focusRequests.first?.1 == session.id)
    }

    // MARK: - Superseded tab Refresh

    @Test("a menu run that replaces a tab's Refresh says so when it lands elsewhere")
    func supersededTabRefreshIsDisclosed() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let refreshingTab = try #require(
            store.openDocumentPane(
                fileURL: FileManager.default.temporaryDirectory
                    .appending(path: "awesomux-old-\(UUID().uuidString).branch-changes.md"),
                in: session.id,
                associatedWith: terminal.id
            )
        )
        let coordinator = BranchChangesCoordinator()
        _ = coordinator.begin(paneID: terminal.id, originatingDocumentID: refreshingTab)
        // Two menu presses: the disclosure must survive the middle run being
        // superseded in turn.
        _ = coordinator.begin(paneID: terminal.id)
        let menu = coordinator.begin(paneID: terminal.id)
        let result = try render(markdown: "# switched\n", branch: "feature/new")
        var interrupted: [BranchChangesIdentity] = []

        BranchChangesCompletion.apply(
            .success(result),
            paneID: terminal.id,
            ticket: menu,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { Issue.record("unexpected failure alert: \($0)") },
            refreshWasSuperseded: { interrupted.append($0) }
        )

        #expect(interrupted == [result.identity])
        coordinator.finish(menu, paneID: terminal.id)

        // A later, unrelated menu run has nothing to disclose.
        let later = coordinator.begin(paneID: terminal.id)
        BranchChangesCompletion.apply(
            .success(try render(markdown: "# later\n", branch: "feature/later")),
            paneID: terminal.id,
            ticket: later,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { Issue.record("unexpected failure alert: \($0)") },
            refreshWasSuperseded: { _ in Issue.record("no Refresh was in flight") }
        )
    }

    @Test("no supersede notice when the menu run lands in that tab or the tab closed")
    func supersededTabRefreshStaysQuietWhenNothingWasLost() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let result = try render(markdown: "# same slot\n")
        let sameSlotTab = try #require(
            store.openDocumentPane(
                fileURL: result.fileURL,
                in: session.id,
                associatedWith: terminal.id,
                branchChangesIdentity: result.identity
            )
        )
        let coordinator = BranchChangesCoordinator()
        _ = coordinator.begin(paneID: terminal.id, originatingDocumentID: sameSlotTab)
        let sameSlot = coordinator.begin(paneID: terminal.id)
        BranchChangesCompletion.apply(
            .success(result),
            paneID: terminal.id,
            ticket: sameSlot,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { Issue.record("unexpected failure alert: \($0)") },
            refreshWasSuperseded: { _ in Issue.record("the tab itself was refreshed") }
        )
        coordinator.finish(sameSlot, paneID: terminal.id)

        store.closeDocumentPane(documentID: sameSlotTab, in: session.id)
        _ = coordinator.begin(paneID: terminal.id, originatingDocumentID: sameSlotTab)
        let afterClose = coordinator.begin(paneID: terminal.id)
        BranchChangesCompletion.apply(
            .success(try render(markdown: "# closed\n", branch: "feature/new")),
            paneID: terminal.id,
            ticket: afterClose,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { Issue.record("unexpected failure alert: \($0)") },
            refreshWasSuperseded: { _ in Issue.record("the interrupted tab is gone") }
        )
    }

    // MARK: - Following the pane

    @Test("the tab follows a pane that moved to another workspace")
    func openFollowsMovedPane() throws {
        let staying = pane("staying")
        let moving = pane("moving")
        let source = TerminalSession(
            title: "source",
            workingDirectory: "/tmp",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(staying),
                    second: .pane(moving),
                    firstFraction: 0.5
                )
            ),
            activePaneID: moving.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [source])])
        let movedID = try #require(store.movePaneToNewWorkspace(id: moving.id, in: source.id))
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: moving.id)

        let result = try render(markdown: "# moved\n")
        var alerts: [BranchChangesFailure] = []
        BranchChangesCompletion.apply(
            .success(result),
            paneID: moving.id,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { alerts.append($0) }
        )

        #expect(alerts.isEmpty, "a live pane that only changed workspace is not a closed pane")
        #expect(
            store.session(id: source.id)?.layout.firstDocumentGroup == nil,
            "the tab must not land in the workspace the press came from"
        )
        let group = try #require(store.session(id: movedID)?.layout.firstDocumentGroup)
        let tab = try #require(group.tabs.first)
        #expect(tab.fileURL == result.fileURL)
        #expect(tab.associatedTerminalPaneID == moving.id)
        #expect(tab.branchChangesIdentity == result.identity)
    }

}
