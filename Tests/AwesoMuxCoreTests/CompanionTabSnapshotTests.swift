import Foundation
import Testing
@testable import AwesoMuxCore

struct CompanionTabSnapshotTests {
    @Test(arguments: [false, true])
    func roundTripsWithoutChangingSchema(terminal: Bool) throws {
        let (snapshot, expected) = fixture(terminal: terminal)
        let restored = try SessionSnapshot.decode(from: JSONEncoder().encode(snapshot))
        #expect(restored.schemaVersion == (terminal ? 8 : 7))
        let layout = try #require(restored.groups.first?.sessions.first?.layout)
        #expect(layout.firstDocumentGroup?.companion == expected)
        #expect(layout.firstDocumentGroup?.entries.first?.id == expected.tabID)
        #expect(layout.visiblePaneIDs.contains(expected.tabID) == terminal)
    }

    @Test(arguments: ["missing anchor", "wrong type"])
    func recoversTabsFromInvalidCompanion(problem: String) throws {
        let (snapshot, expected) = fixture(terminal: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try #require(String(data: encoder.encode(snapshot), encoding: .utf8))
        let companion = try #require(String(data: encoder.encode(expected), encoding: .utf8))
        let invalid =
            problem == "missing anchor"
            ? companion.replacingOccurrences(of: expected.anchorPaneID.uuidString, with: UUID().uuidString)
            : "false"
        let restored = try SessionSnapshot.decode(
            from: Data(json.replacingOccurrences(of: #""companion":"# + companion, with: #""companion":"# + invalid).utf8)
        )
        let group = try #require(restored.groups.first?.sessions.first?.layout.firstDocumentGroup)
        #expect(group.companion == nil)
        #expect(group.entries.map(\.id) == snapshot.groups[0].sessions[0].layout.firstDocumentGroup?.entries.map(\.id))
    }

    @Test("closing a pane beside a companion shell keeps focus where the user is typing", arguments: [false, true])
    func closingPaneKeepsFocus(closesAnchor: Bool) throws {
        let (snapshot, companion) = fixture(terminal: true)
        var session = snapshot.groups[0].sessions[0]
        let other = TerminalPane(title: "Other", workingDirectory: "/tmp", executionPlan: .local)
        if closesAnchor {
            // The strip's shell replaces the last anchor, so the companion returns to the strip.
            var group = try #require(session.layout.firstDocumentGroup)
            group.entries.append(.terminal(other))
            group.selectedTabID = other.id
            session.layout = try #require(session.layout.replacingDocumentGroup(id: group.id, with: group))
            session.activePaneID = companion.tabID
        } else {
            session.layout = session.layout.wrappedInRootSplit(adding: other, on: .right)
            session.activePaneID = other.id
        }

        let closed = try #require(
            PaneLayoutReducer.closePane(id: closesAnchor ? companion.anchorPaneID : companion.tabID, in: session)?.session)

        #expect(closed.activePaneID == session.activePaneID)
        #expect(closed.layout.visiblePaneIDs.contains(session.activePaneID))
    }

    @Test("moving a shell back to tabs leaves another shell focused", arguments: [false, true])
    func returningTabKeepsFocus(browserSelected: Bool) throws {
        let (snapshot, companion) = fixture(terminal: true)
        var session = snapshot.groups[0].sessions[0]
        let selected = TerminalPane(title: "Selected", workingDirectory: "/tmp", executionPlan: .local, isBrowser: browserSelected)
        var group = try #require(session.layout.firstDocumentGroup)
        group.entries.append(.terminal(selected))
        group.selectedTabID = selected.id
        session.layout = try #require(session.layout.replacingDocumentGroup(id: group.id, with: group))
        let typingID = browserSelected ? companion.anchorPaneID : selected.id
        session.activePaneID = typingID

        let (returned, tab) = try #require(PaneLayoutReducer.toggleCompanion(in: session, keepingFocus: true))

        #expect(tab.id == companion.tabID)
        #expect(returned.layout.firstDocumentGroup?.companion == nil)
        #expect(returned.activePaneID == typingID)
        #expect(returned.layout.visiblePaneIDs.contains(selected.id))
    }

    @Test("growing a shell shown below another moves the line between them")
    func growingCompanionMovesItsOwnDivider() throws {
        let (snapshot, companion) = fixture(terminal: true)
        var session = snapshot.groups[0].sessions[0]
        session.activePaneID = companion.tabID

        let grown = try #require(PaneLayoutReducer.resizeActiveSplit(by: 0.1, in: session))

        #expect(abs((grown.layout.firstDocumentGroup?.companion?.firstFraction ?? 0) - 0.3) < 0.001)
    }

    private func fixture(terminal: Bool) -> (SessionSnapshot, DocumentGroup.Companion) {
        let anchor = TerminalPane(title: "Anchor", workingDirectory: "/tmp", executionPlan: .local)
        let moved: PaneTab =
            terminal
            ? .terminal(TerminalPane(title: "Shell", workingDirectory: "/tmp", executionPlan: .local))
            : .document(DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/first.md"), title: "First"))
        let neighbor = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/second.md"), title: "Second")
        var group = DocumentGroup(entries: [moved, .document(neighbor)], selectedTabID: neighbor.id)
        let companion = DocumentGroup.Companion(tabID: moved.id, anchorPaneID: anchor.id, firstFraction: 0.4)
        group.companion = companion
        let session = TerminalSession(
            title: "Workspace", workingDirectory: "/tmp",
            layout: .split(TerminalSplit(orientation: .vertical, first: .pane(anchor), second: .documentGroup(group)))
        )
        return (SessionSnapshot(groups: [SessionGroup(name: "Group", sessions: [session])], selectedSessionID: session.id), companion)
    }
}
