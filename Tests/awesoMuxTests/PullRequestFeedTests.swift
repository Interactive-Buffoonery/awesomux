import Testing
@testable import awesoMux

@MainActor
struct PullRequestFeedTests {
    @Test func localCommentCannotBridgeMissingPages() {
        let repository = ForgeRepository(profile: SourceControlProfile(), slug: "owner/project")
        let feed = PullRequestFeed.acquire(repository, number: 1)
        func comment(_ number: Int) -> PullRequestComment {
            PullRequestComment(
                id: String(number), databaseID: number, author: nil, body: "", url: nil,
                createdAt: "", viewerCanUpdate: nil, replyToID: nil)
        }
        func page(_ range: ClosedRange<Int>, before: String? = nil) -> PullRequestReader.DiscussionPage {
            .init(discussion: .init(comments: range.map(comment)), cursors: .init(comments: before))
        }

        feed.applyDiscussionPage(page(1...10), loadingMore: false, intent: .explicit)
        feed.applyComment(comment(31))
        feed.applyDiscussionPage(page(22...31, before: "22"), loadingMore: false, intent: .automatic)
        #expect(feed.hasMoreDiscussion)

        feed.applyDiscussionPage(page(12...21, before: "12"), loadingMore: true, intent: .explicit)
        feed.applyDiscussionPage(page(2...11, before: "2"), loadingMore: true, intent: .explicit)
        feed.applyDiscussionPage(page(1...1), loadingMore: true, intent: .explicit)
        feed.applyDiscussionPage(page(22...31, before: "22"), loadingMore: false, intent: .automatic)
        #expect(!feed.hasMoreDiscussion)
        #expect(feed.discussion.comments.compactMap(\.databaseID).sorted() == Array(1...31))
    }
}
