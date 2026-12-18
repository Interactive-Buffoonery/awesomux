import AwesoMuxCore
import Foundation
import Testing

@Suite("Pull request document flow")
struct PullRequestDocumentFlowTests {
    @MainActor
    @Test func restoresBoundReviewAndOnlyItsNavigationState() throws {
        let identity = try #require(
            PullRequestIdentity(
                profileID: UUID(), host: "forge.example:8443", accountID: 42,
                accountLogin: "reader", repository: "owner/project", number: 12
            ))
        let state = PullRequestViewState(view: .changes, section: .conversation, anchor: "review-17")
        let paneID = UUID()
        let document = DocumentPane(identity: identity, associatedTerminalPaneID: paneID, viewState: state)

        let data = try JSONEncoder().encode(document)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(
            Set(object.keys) == [
                "id", "fileURL", "title", "associatedTerminalPaneID", "generatedDocumentKind",
                "pullRequestIdentity", "pullRequestViewState",
            ])
        #expect(object["fileURL"] as? String == "https://forge.example:8443/owner/project/pull/12")
        let restored = try JSONDecoder().decode(DocumentPane.self, from: data)
        #expect(restored.id == document.id)
        #expect(restored.pullRequestIdentity == identity)
        #expect(restored.pullRequestViewState == state)
        #expect(restored.associatedTerminalPaneID == paneID)
        #expect(restored.pullRequestOpenRequestID == nil)
        #expect(!restored.isEditable)
        #expect(!restored.fileURL.isFileURL)

        object["pullRequestViewState"] = nil
        let withoutViewState = try JSONSerialization.data(withJSONObject: object)
        let defaults = try JSONDecoder().decode(DocumentPane.self, from: withoutViewState)
        #expect(defaults.pullRequestViewState == PullRequestViewState())
    }

    @Test(arguments: ["legacy", "corrupt", "future"])
    func dropsOnlyUnsupportedReviewWhileKeepingLocalDocument(mode: String) throws {
        let local = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/notes.md"), title: "notes.md")
        let localJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local))
        let droppedID = UUID()
        var review: [String: Any] = [
            "id": droppedID.uuidString, "fileURL": "file:///tmp/cached.md",
            "title": "Legacy PR", "generatedDocumentKind": "pullRequest",
        ]
        if mode != "legacy" {
            review["pullRequestIdentity"] = [
                "version": mode == "future" ? 2 : 1,
                "profileID": UUID().uuidString, "host": "forge.example",
                "accountID": 42, "accountLogin": "reader",
                "repository": mode == "corrupt" ? "../repo" : "owner/repo", "number": 12,
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString, "selectedTabID": droppedID.uuidString, "tabs": [review, localJSON],
        ])
        let restored = try JSONDecoder().decode(DocumentGroup.self, from: data)
        #expect(restored.tabs == [local])
        #expect(restored.selectedTabID == local.id)
    }
}
