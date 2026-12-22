import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

struct IssueReaderTests {
    @Test func redirectsIssueResponseThatRepresentsPullRequest() throws {
        let profile = SourceControlProfile(expectedAccount: .init(id: 17, login: "developer"))
        let issue = try #require(
            IssueIdentity(
                host: "github.com", repository: "org/repo", number: 42,
                account: .init(profileID: profile.id, id: 17, login: "developer")
            ))
        let response = Data(
            """
            {
              "title": "A pull request", "state": "open", "created_at": "2026-01-01T00:00:00Z",
              "labels": [], "comments": 0, "html_url": "https://github.com/org/repo/pull/42",
              "pull_request": {}
            }
            """.utf8)
        let reader = IssueReader(identity: issue, profile: profile)
        let entry = try IssueReader.decode(IssueReader.Entry.self, from: response)
        guard case .pullRequest(let pull) = try reader.result(for: entry) else {
            Issue.record("Issue response did not route to a pull request")
            return
        }
        #expect(pull.webURL.absoluteString == "https://github.com/org/repo/pull/42")
        #expect(pull.profileID == profile.id)
        #expect(pull.accountID == 17)
    }
}

extension IssueReaderTests {
    @MainActor
    @Test func connectionRevocationRejectsInFlightReply() throws {
        let issue = try #require(IssueIdentity(host: "github.com", repository: "org/repo", number: 42))
        let presentation = IssuePresentation(identity: issue)
        let request = UUID()
        let credential = UUID()
        presentation.request = request
        presentation.credential = credential

        presentation.revoke()

        #expect(presentation.credential == nil)
        #expect(!presentation.accepts(request: request, replyCredential: credential, currentCredential: credential))
    }
    @MainActor
    @Test func tokenRotationKeepsVerifiedRefresh() throws {
        let profileID = UUID()
        let issue = try #require(
            IssueIdentity(
                host: "github.com", repository: "org/repo", number: 42,
                account: .init(profileID: profileID, id: 17, login: "developer")
            ))
        let presentation = IssuePresentation(identity: issue)
        let request = UUID()
        let previous = UUID()
        let verified = UUID()
        presentation.request = request
        presentation.credential = previous

        NotificationCenter.default.post(name: ForgeClient.identityDidChange, object: profileID)

        #expect(presentation.credential == nil)
        #expect(presentation.accepts(request: request, replyCredential: verified, currentCredential: verified))
        #expect(!presentation.accepts(request: request, replyCredential: previous, currentCredential: verified))
    }
}
