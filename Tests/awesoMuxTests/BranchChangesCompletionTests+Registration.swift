import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension BranchChangesCompletionTests {
    // MARK: - Self-write registration

    enum ObsoleteCompletionCase: String, CaseIterable {
        case supersededRunRegistersItsWrite
        case cancelledCompletionFinalizesItsWrite
        case closedPaneRunRegistersItsWrite
        case supersededFailureRegistersNothing
        case closedOriginatingTabDoesNotReopen
        case closedOriginatingTabDoesNotShowFailure
    }

    @Test(arguments: ObsoleteCompletionCase.allCases)
    func obsoleteCompletion(_ scenario: ObsoleteCompletionCase) throws {
        switch scenario {
        case .supersededRunRegistersItsWrite:
            try checkSupersededRunRegistersItsWrite()
        case .cancelledCompletionFinalizesItsWrite:
            try checkCancelledCompletionFinalizesItsWrite()
        case .closedPaneRunRegistersItsWrite:
            try checkClosedPaneRunRegistersItsWrite()
        case .supersededFailureRegistersNothing:
            try checkSupersededFailureRegistersNothing()
        case .closedOriginatingTabDoesNotReopen:
            try checkClosedOriginatingTabDoesNotReopen()
        case .closedOriginatingTabDoesNotShowFailure:
            try checkClosedOriginatingTabDoesNotShowFailure()
        }
    }

    private func checkSupersededRunRegistersItsWrite() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let coordinator = BranchChangesCoordinator()
        // Two presses on one pane. The first is no longer the pane's current
        // invocation, but a branch switch between them means it rendered into a
        // DIFFERENT cache slot — so its claim succeeded and its bytes landed.
        let stale = coordinator.begin(paneID: terminal.id)
        _ = coordinator.begin(paneID: terminal.id)

        let result = try render(markdown: "# stale\n")
        var alerts: [BranchChangesFailure] = []
        var completedWrites: [URL] = []
        BranchChangesCompletion.apply(
            .success(result),
            paneID: terminal.id,
            ticket: stale,
            store: store,
            coordinator: coordinator,
            completeWrite: { completedWrites.append($0) },
            alert: { alerts.append($0) }
        )

        // Everything user-facing stays suppressed...
        #expect(alerts.isEmpty)
        #expect(completedWrites == [result.fileURL])
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
        // ...but an already-open tab on that file must see the rewrite as ours,
        // not as somebody else's edit.
        let context = DocumentPaneView.selfWriteRegistry.context(
            fileURL: result.fileURL,
            onDiskSource: try #require(result.source)
        )
        #expect(context?.isSelfWrite == true)
    }

    private func checkCancelledCompletionFinalizesItsWrite() throws {
        let paneID = UUID()
        let coordinator = BranchChangesCoordinator()
        let cancelled = coordinator.begin(paneID: paneID)
        _ = coordinator.begin(paneID: paneID)
        let result = try render(markdown: "# cancelled\n")
        var completedWrites: [URL] = []

        BranchChangesCompletion.finalizeWrite(
            .success(result),
            ticket: cancelled,
            coordinator: coordinator,
            completeWrite: { completedWrites.append($0) }
        )

        #expect(completedWrites == [result.fileURL])
        let context = DocumentPaneView.selfWriteRegistry.context(
            fileURL: result.fileURL,
            onDiskSource: try #require(result.source)
        )
        #expect(context?.isSelfWrite == true)
    }

    private func checkClosedPaneRunRegistersItsWrite() throws {
        // A live workspace that never held the pane, so the scan finds no owner.
        let store = SessionStore(groups: [
            SessionGroup(
                name: "work",
                sessions: [TerminalSession(title: "other", workingDirectory: "/tmp")])
        ])
        let gonePaneID = UUID()
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: gonePaneID)

        let result = try render(markdown: "# orphaned\n")
        var alerts: [BranchChangesFailure] = []
        BranchChangesCompletion.apply(
            .success(result),
            paneID: gonePaneID,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { alerts.append($0) }
        )

        #expect(alerts == [.paneClosed])
        let context = DocumentPaneView.selfWriteRegistry.context(
            fileURL: result.fileURL,
            onDiskSource: try #require(result.source)
        )
        #expect(context?.isSelfWrite == true)
    }

    private func checkSupersededFailureRegistersNothing() throws {
        let terminal = pane("zsh")
        let store = SessionStore(groups: [
            SessionGroup(
                name: "work",
                sessions: [
                    TerminalSession(
                        title: "s",
                        workingDirectory: "/tmp",
                        layout: .pane(terminal),
                        activePaneID: terminal.id
                    )
                ])
        ])
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: terminal.id)

        var alerts: [BranchChangesFailure] = []
        BranchChangesCompletion.apply(
            .failure(.superseded),
            paneID: terminal.id,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { alerts.append($0) }
        )

        #expect(alerts.isEmpty, "the run the user is waiting for is the other one")
    }

    private func checkClosedOriginatingTabDoesNotReopen() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        // The tab existed when the refresh started; the user closed it while git ran.
        let closed = try #require(
            store.openDocumentPane(
                fileURL: FileManager.default.temporaryDirectory
                    .appending(path: "awesomux-closed-\(UUID().uuidString).branch-changes.md"),
                in: session.id,
                associatedWith: terminal.id
            )
        )
        store.closeDocumentPane(documentID: closed, in: session.id)
        #expect(!store.containsDocumentTab(closed))
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: terminal.id)
        let result = try render(markdown: "# closed\n")

        var alerts: [BranchChangesFailure] = []
        var completedWrites: [URL] = []
        BranchChangesCompletion.apply(
            .success(result),
            paneID: terminal.id,
            originatingDocumentID: closed,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { completedWrites.append($0) },
            alert: { alerts.append($0) }
        )

        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
        #expect(alerts.isEmpty, "the user closed the tab; there is nothing to report")
        // The bytes still reached disk, so they still have to be claimed as ours.
        #expect(completedWrites == [result.fileURL])
        let context = DocumentPaneView.selfWriteRegistry.context(
            fileURL: result.fileURL,
            onDiskSource: try #require(result.source)
        )
        #expect(context?.isSelfWrite == true)
    }

    private func checkClosedOriginatingTabDoesNotShowFailure() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let closed = try #require(
            store.openDocumentPane(
                fileURL: FileManager.default.temporaryDirectory
                    .appending(path: "awesomux-closed-\(UUID().uuidString).branch-changes.md"),
                in: session.id,
                associatedWith: terminal.id
            )
        )
        store.closeDocumentPane(documentID: closed, in: session.id)
        let coordinator = BranchChangesCoordinator()
        let ticket = coordinator.begin(paneID: terminal.id)
        var alerts: [BranchChangesFailure] = []

        BranchChangesCompletion.apply(
            .failure(.gitUnavailable),
            paneID: terminal.id,
            originatingDocumentID: closed,
            ticket: ticket,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { alerts.append($0) }
        )

        #expect(alerts.isEmpty)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    @Test("a stale completion arriving after the current one cannot roll the registry back")
    func staleLateCompletionCannotRollBackRegistration() throws {
        let terminal = pane("zsh")
        let session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .pane(terminal),
            activePaneID: terminal.id
        )
        let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
        let coordinator = BranchChangesCoordinator()
        let stale = coordinator.begin(paneID: terminal.id)
        let current = coordinator.begin(paneID: terminal.id)

        // One shared path: both runs rendered the same slot. Disk holds the
        // current run's bytes (the slot claim guarantees it); the completions
        // arrive in reverse order.
        let currentRender = try render(markdown: "# current\n")
        let staleRender = OpenedBranchChanges(
            fileURL: currentRender.fileURL,
            identity: currentRender.identity,
            source: "# stale\n"
        )

        BranchChangesCompletion.apply(
            .success(currentRender),
            paneID: terminal.id,
            ticket: current,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { _ in }
        )
        BranchChangesCompletion.apply(
            .success(staleRender),
            paneID: terminal.id,
            ticket: stale,
            store: store,
            coordinator: coordinator,
            completeWrite: { _ in },
            alert: { _ in }
        )

        // The registry must still describe what is on disk — the current
        // run's bytes — not the stale run's.
        let context = DocumentPaneView.selfWriteRegistry.context(
            fileURL: currentRender.fileURL,
            onDiskSource: try #require(currentRender.source)
        )
        #expect(context?.isSelfWrite == true)
        let staleContext = DocumentPaneView.selfWriteRegistry.context(
            fileURL: currentRender.fileURL,
            onDiskSource: try #require(staleRender.source)
        )
        #expect(staleContext?.isSelfWrite != true)
    }
}
