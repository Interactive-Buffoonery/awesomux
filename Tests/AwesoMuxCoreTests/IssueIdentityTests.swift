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
        let encodedText = try #require(String(data: data, encoding: .utf8))
        #expect(!encodedText.contains(tab.title))
        let restored = try SessionSnapshot.decode(from: data).groups.first?.sessions.first?.layout.firstDocumentGroup?.selectedTab
        #expect(restored?.issueIdentity == issue)
        #expect(restored?.issueViewPosition == IssueViewPosition(offset: 240, discussionPage: 2))
    }

    @Test(arguments: [true, false])
    func companionIssueResolvingToOpenReviewKeepsADraft(composing: Bool) throws {
        let issue = try #require(IssueIdentity(url: URL(string: "https://github.com/org/repo/issues/42")!))
        let review = try #require(
            PullRequestIdentity(
                profileID: UUID(), host: "github.com", accountID: 1, accountLogin: "reader", repository: "org/repo", number: 42))
        let notes = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/notes.md"), title: "notes.md")
        let issueTab = DocumentPane(identity: issue)
        let reviewTab = DocumentPane(identity: review)
        let shell = TerminalPane(title: "Shell", workingDirectory: "/tmp", executionPlan: .local)
        var group = DocumentGroup(tabs: [notes, issueTab, reviewTab], selectedTabID: notes.id)
        group.companion = .init(tabID: issueTab.id, anchorPaneID: shell.id, firstFraction: 0.5)
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .vertical,
                first: .pane(shell),
                second: .documentGroup(group), firstFraction: 0.6
            ))

        let updated = PaneLayoutReducer.updateIssueTab(
            issueTab, viewPosition: nil, pullRequest: review, replacingMainSelection: !composing,
            in: TerminalSession(title: "Shell", workingDirectory: "/tmp", layout: layout))

        let result = try #require(updated?.layout.firstDocumentGroup)
        #expect(result.selectedTabID == (composing ? notes.id : reviewTab.id))
        #expect(result.tabs.map(\.id) == [notes.id, reviewTab.id])
        #expect(result.tabs.last?.pullRequestOpenRequestID != nil)
    }
}
