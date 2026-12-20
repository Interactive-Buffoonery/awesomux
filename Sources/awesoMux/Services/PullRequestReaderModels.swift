import Foundation

struct PullRequestSummary: Equatable, Sendable {
    enum State: String, Sendable {
        case open = "OPEN"
        case closed = "CLOSED"
        case merged = "MERGED"
    }

    let id: String
    let repositoryID: String
    let number: Int
    let title: String
    var body: String?
    let url: URL
    let author: String?
    let baseRef: String
    let headRef: String
    let baseOID: String
    let headOID: String
    let state: State
    let reviewDecision: String?
    let mergeState: String?
    let viewerCanUpdate: Bool?
    let changedFiles: Int?
    let isDraft: Bool
    let checkStatus: String?
    let activityMarker: String
}

struct PullRequestCheck: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let status: String
    let conclusion: String?
    let url: URL?
    let headOID: String
}

struct PullRequestComment: Identifiable, Equatable, Sendable {
    let id: String
    let databaseID: Int?
    let author: String?
    let body: String
    let url: URL?
    let createdAt: String
    let viewerCanUpdate: Bool?
    let replyToID: String?
}

struct PullRequestReviewThread: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let diffSide: String
    let startDiffSide: String?
    let line: Int?
    let startLine: Int?
    let originalLine: Int?
    let originalStartLine: Int?
    let originalCommitOID: String?
    let commitOID: String?
    let isOutdated: Bool
    var isResolved: Bool
    let viewerCanReply: Bool
    var viewerCanResolve: Bool
    var viewerCanUnresolve: Bool
    var comments: [PullRequestComment]
    var commentCursor: String?
    var hasMoreComments: Bool { commentCursor != nil }
}

struct PullRequestReview: Identifiable, Equatable, Sendable {
    let id: String
    let comment: PullRequestComment
    let state: String
    let commitOID: String?
}

struct PullRequestDiscussion: Equatable, Sendable {
    var comments: [PullRequestComment] = []
    var threads: [PullRequestReviewThread] = []
    var reviews: [PullRequestReview] = []
    var reviewThreadsAvailable = true
}
