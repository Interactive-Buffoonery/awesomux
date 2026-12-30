import Foundation

/// Status of the newest published workflow run for the active branch.
struct CIStatusInfo: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case failing
        case running
    }

    let state: State
    let url: URL
    let runDatabaseID: Int
    let workflowName: String?

    private static let runningStatuses: Set<String> = [
        "queued", "in_progress", "requested", "waiting", "pending",
    ]

    init?(status: String, conclusion: String?, url: URL, runDatabaseID: Int, workflowName: String?) {
        if Self.runningStatuses.contains(status) {
            self.state = .running
        } else if status == "completed", let conclusion,
            ["failure", "timed_out", "startup_failure"].contains(conclusion)
        {
            self.state = .failing
        } else {
            return nil
        }
        self.url = url
        self.runDatabaseID = runDatabaseID
        self.workflowName = Self.sanitizedDisplay(workflowName)
    }

    /// Strips C0/DEL control bytes and bidi override/embedding/isolate format
    /// characters from gh-supplied display text (the workflow name), then caps its
    /// length. The name comes from a workflow file in a repo the user may not
    /// control and is rendered into the tooltip and VoiceOver label, so a U+202E
    /// override could otherwise spoof it — same treatment the branch label gets.
    private static func sanitizedDisplay(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let speechSafe = TerminalAccessibilityPathFormatter.sanitizedForSpeech(raw)
        let filtered = speechSafe.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x202A...0x202E,  // LRE RLE PDF LRO RLO
                0x2066...0x2069:  // LRI RLI FSI PDI
                false
            default:
                true
            }
        }
        let result = String(String.UnicodeScalarView(filtered))
            .trimmingCharacters(in: .whitespaces)
        guard !result.isEmpty else {
            return nil
        }
        return String(result.prefix(120))
    }
}
