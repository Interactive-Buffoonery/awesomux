import AwesoMuxCore
import Foundation

/// Only the selected terminal's input path enters this registry. The reader's
/// viewer ID is installed while visible and removed when its pane is hidden.
@MainActor
enum PullRequestTerminalActivity {
    private struct Audience {
        var feeds: [UUID: PullRequestFeed] = [:]
        var lastInput: ContinuousClock.Instant?
    }

    private static var audiences: [TerminalSession.ID: Audience] = [:]

    static func setFeed(_ feed: PullRequestFeed?, for sessionID: TerminalSession.ID, viewer: UUID) {
        if let feed {
            audiences[sessionID, default: Audience()].feeds[viewer] = feed
        } else {
            audiences[sessionID]?.feeds.removeValue(forKey: viewer)
            if audiences[sessionID]?.feeds.isEmpty == true { audiences.removeValue(forKey: sessionID) }
        }
    }

    static func noteInput(in sessionID: TerminalSession.ID) {
        guard let audience = audiences[sessionID],
            audience.lastInput.map({ $0.duration(to: .now) >= .seconds(1) }) ?? true
        else { return }
        audiences[sessionID]?.lastInput = .now
        for feed in audience.feeds.values {
            feed.noteActivity()
        }
    }
}
