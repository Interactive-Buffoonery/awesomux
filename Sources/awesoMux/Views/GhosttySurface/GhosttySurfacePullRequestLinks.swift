import AwesoMuxCore
import Foundation

extension GhosttySurfaceNSView {
    private static let pullRequestLinkExpression = try? NSRegularExpression(
        pattern: #"https://[^\s<>\"\u001B]+/pull/[0-9]+(?:[^\s<>\"\u001B]*)?"#
    )

    func detectPullRequestLinks(in visibleText: String) {
        guard let expression = Self.pullRequestLinkExpression,
            let session = sessionStore.session(id: sessionID),
            let pane = session.layout.pane(id: paneID)
        else { return }
        // Reuse the bounded viewport sample. Only URL candidates leave this method.
        let text = String(visibleText.prefix(65_536))
        let range = NSRange(text.startIndex..., in: text)
        var candidates: [URL] = []
        expression.enumerateMatches(in: text, range: range) { match, _, stop in
            guard let match, let range = Range(match.range, in: text) else { return }
            let value = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ").,;]}"))
            guard let url = URL(string: value) else { return }
            candidates.append(url)
            if candidates.count >= 8 { stop.pointee = true }
        }
        TerminalPRLinks.shared.detect(candidates, pane: pane)
    }
}
