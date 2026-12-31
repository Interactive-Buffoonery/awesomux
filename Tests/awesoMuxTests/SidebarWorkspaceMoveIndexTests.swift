import AwesoMuxCore
import Testing
@testable import awesoMux

@Suite("Sidebar visible workspace move indices")
struct SidebarWorkspaceMoveIndexTests {
    @Test @MainActor func removingHiddenPrefixBeforeAMoveUsesCurrentStoredOrder() throws {
        let pinned = TerminalSession(title: "pinned", workingDirectory: "~")
        let first = TerminalSession(title: "a", workingDirectory: "~")
        let second = TerminalSession(title: "b", workingDirectory: "~")
        let third = TerminalSession(title: "c", workingDirectory: "~")
        let group = SessionGroup(name: "work", sessions: [pinned, first, second, third])
        let store = SessionStore(groups: [group])
        store.closeSession(id: pinned.id, captureRecentlyClosed: false)
        let index = try #require(
            SidebarInsertionResolver.storedWorkspaceTargetIndex(
                sourceID: first.id, visibleTargetIndex: 1,
                visibleIDs: [first.id, second.id, third.id], storedIDs: store.groups[0].sessions.map(\.id)))
        store.moveSession(id: first.id, toGroupID: group.id, atIndex: index)
        #expect(store.groups[0].sessions.map(\.id) == [second.id, first.id, third.id])
    }

    @Test(arguments: [
        ("a", 1, ["a", "b"], ["pinned", "a", "b"], 2),
        ("c", 0, ["a", "b", "c"], ["pinned", "a", "needs", "b", "c"], 1),
        ("a", 1, ["a", "b", "c"], ["pinned", "a", "needs", "b", "c"], 3),
        ("a", 1, ["a", "b"], ["a", "needs", "b", "pinned"], 2),
        ("a", 0, ["a", "b"], ["a", "pinned", "b"], 0),
        ("a", 0, ["a"], ["pinned", "a", "needs"], 1),
        ("incoming", 1, ["a", "b"], ["pinned", "a", "needs", "b"], 3),
        ("incoming", 0, [], ["pinned", "needs"], 2),
    ])
    func workspaceMoveIndex(source: String, target: Int, visible: [String], stored: [String], expected: Int) {
        #expect(
            SidebarInsertionResolver.storedWorkspaceTargetIndex(
                sourceID: source, visibleTargetIndex: target,
                visibleIDs: visible, storedIDs: stored) == expected)
    }

}
