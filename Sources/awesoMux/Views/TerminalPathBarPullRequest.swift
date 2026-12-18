import Foundation

// MARK: - PullRequestInfo

/// The open GitHub pull request associated with the active pane's branch, as
/// surfaced by the Path Bar's PR chip. Only OPEN PRs are represented — a closed
/// or merged PR produces no chip.
struct PullRequestInfo: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case open
        case draft
        case inReview
    }

    let number: Int
    let url: URL
    let state: State

    init(number: Int, url: URL, state: State) {
        self.number = number
        self.url = url
        self.state = state
    }
}
