extension PullRequestConversationWriter {
    static let commentFields = """
        id databaseId body url createdAt viewerCanUpdate author { login ... on User { databaseId } }
        """
    static let reviewCommentFields = "\(commentFields) pullRequest { id } replyTo { id }"

    static let inspectionQuery = """
        query PullRequestActionState(
          $pullID: ID!, $threadID: ID!, $includeThread: Boolean!,
          $includeBody: Boolean!, $includeRoot: Boolean!, $generalComments: Boolean!, $threadReplies: Boolean!
        ) {
          pull: node(id: $pullID) {
            ... on PullRequest {
              id number url headRefOid baseRefOid state
              repository { id nameWithOwner }
              locked viewerCanUpdate
              body @include(if: $includeBody)
              comments(last: 15) @include(if: $generalComments) { nodes { \(commentFields) } }
            }
          }
          thread: node(id: $threadID) @include(if: $includeThread) {
            ... on PullRequestReviewThread {
              id pullRequest { id } isResolved viewerCanReply viewerCanResolve viewerCanUnresolve
              root: comments(first: 1) @include(if: $includeRoot) { nodes { \(reviewCommentFields) } }
              recent: comments(last: 15) @include(if: $threadReplies) { nodes { \(reviewCommentFields) } }
            }
          }
        }
        """
}
