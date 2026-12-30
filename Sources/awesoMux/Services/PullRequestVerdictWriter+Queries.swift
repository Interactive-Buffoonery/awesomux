extension PullRequestVerdictWriter {
    private static let reviewFields = """
        id body state author { login } commit { oid }
        pullRequest { id }
        comments(first: 1) { totalCount }
        """

    static let preflight = """
        query ReviewPreflight($id: ID!, $login: String!, $reconcile: Boolean!) {
            rateLimit { cost }
            viewer { databaseId login }
            node(id: $id) {
                ... on PullRequest {
                    id number url state baseRefOid headRefOid viewerDidAuthor author { login }
                    repository { id nameWithOwner viewerPermission }
                    pending: reviews(first: 1, author: $login, states: [PENDING]) { totalCount }
                    recent: reviews(last: 10, author: $login) { nodes { \(reviewFields) } }
                    reviewThreads(last: 40) @include(if: $reconcile) {
                        nodes {
                            path diffSide startDiffSide line originalLine startLine originalStartLine
                            comments(first: 1) { nodes { body pullRequestReview { id } } }
                        }
                    }
                }
            }
        }
        """

    static let mutation = """
        mutation SubmitReview($input: AddPullRequestReviewInput!) {
            addPullRequestReview(input: $input) {
                clientMutationId
                pullRequestReview { \(reviewFields) }
            }
        }
        """
}
