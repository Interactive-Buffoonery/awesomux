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
        let json = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        let companion = String(decoding: try encoder.encode(expected), as: UTF8.self)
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
