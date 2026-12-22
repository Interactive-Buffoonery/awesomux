@testable import AwesoMuxCore
import Foundation
import Testing

struct IssueIdentityTests {
    @Test func parsesOnlyCanonicalIssueTargets() throws {
        let url = try #require(URL(string: "https://github.example:8443/Org/Repo/issues/42"))
        let issue = try #require(IssueIdentity(url: url))
        #expect(issue.webURL.absoluteString == "https://github.example:8443/org/repo/issues/42")
        #expect(IssueIdentity(url: url.appending(queryItems: [.init(name: "x", value: "1")])) == nil)
        #expect(IssueIdentity(url: URL(string: "https://github.example/org/repo/pull/42")!) == nil)
    }

    @Test func snapshotKeepsIssuePositionAndUsesV8() throws {
        let issue = try #require(IssueIdentity(url: URL(string: "https://github.com/org/repo/issues/42")!))
        var tab = DocumentPane(identity: issue)
        tab.title = "Private provider title"
        tab.issueViewPosition = .init(offset: 240, discussionPage: 2)
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .vertical,
                first: .pane(TerminalPane(title: "Shell", workingDirectory: "/tmp", executionPlan: .local)),
                second: .documentGroup(DocumentGroup(tabs: [tab], selectedTabID: tab.id)),
                firstFraction: 0.6
            ))
        let snapshot = SessionSnapshot(
            groups: [SessionGroup(name: "Work", sessions: [TerminalSession(title: "Shell", workingDirectory: "/tmp", layout: layout)])],
            selectedSessionID: nil
        )
        #expect(snapshot.schemaVersion == 8)
        let data = try JSONEncoder().encode(snapshot)
        #expect(!String(decoding: data, as: UTF8.self).contains(tab.title))
        let restored = try SessionSnapshot.decode(from: data).groups.first?.sessions.first?.layout.firstDocumentGroup?.selectedTab
        #expect(restored?.issueIdentity == issue)
        #expect(restored?.issueViewPosition == IssueViewPosition(offset: 240, discussionPage: 2))
    }
}
