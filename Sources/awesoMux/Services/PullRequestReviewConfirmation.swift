import AwesoMuxCore
import Foundation

enum PullRequestReviewVerdict: String, CaseIterable, Sendable {
    case comment = "COMMENT"
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"

    var providerState: String {
        switch self {
        case .comment: "COMMENTED"
        case .approve: "APPROVED"
        case .requestChanges: "CHANGES_REQUESTED"
        }
    }
}

struct PullRequestReviewLineDraft: Identifiable, Sendable {
    let id: UUID
    let location: UnifiedPatch.Location
    let startLine: Int?
    let body: String

    init(id: UUID = UUID(), location: UnifiedPatch.Location, startLine: Int? = nil, body: String) {
        self.id = id
        self.location = location
        self.startLine = startLine
        self.body = body
    }
}

struct PullRequestReviewConfirmation: Sendable {
    struct Thread: Encodable, Hashable, Sendable {
        let path: String
        let side: String
        let line: Int
        let startLine: Int?
        let startSide: String?
        let body: String
    }

    let id = UUID()
    let target: PullRequestWriteTarget
    let revision: PublishedChangesRevision
    let verdict: PullRequestReviewVerdict
    let body: String
    let lineDrafts: [PullRequestReviewLineDraft]
    let threads: [Thread]
    let expiresAt: ContinuousClock.Instant

    init(
        target: PullRequestWriteTarget, reviewedRevision: PublishedChangesRevision,
        snapshot: PublishedChangesSnapshot? = nil, verdict: PullRequestReviewVerdict,
        body: String, lineDrafts: [PullRequestReviewLineDraft]
    ) throws {
        guard target.state == .open,
            reviewedRevision.head == target.headOID.lowercased(),
            reviewedRevision.base == target.baseOID.lowercased()
        else { throw PullRequestWriteError.revisionChanged }
        guard Self.accepts(body: body), lineDrafts.count <= 20,
            Set(lineDrafts.map(\.id)).count == lineDrafts.count,
            verdict != .requestChanges || Self.hasText(body),
            verdict != .comment || Self.hasText(body) || !lineDrafts.isEmpty
        else { throw PullRequestWriteError.invalidDraft }
        let threads: [Thread]
        if lineDrafts.isEmpty {
            threads = []
        } else {
            guard let snapshot, snapshot.revision.matches(reviewedRevision),
                snapshot.to == reviewedRevision.head, snapshot.comparison == .entire,
                snapshot.fallback == nil, !snapshot.patch.isTruncated,
                snapshot.credentialGeneration == target.credentialGeneration
            else { throw PullRequestWriteError.revisionChanged }
            threads = try lineDrafts.map { try Self.thread(for: $0, in: snapshot.patch) }
            guard Set(threads).count == threads.count else { throw PullRequestWriteError.invalidDraft }
        }

        self.target = target
        revision = reviewedRevision
        self.verdict = verdict
        self.body = Self.hasText(body) ? body : ""
        self.lineDrafts = lineDrafts
        self.threads = threads
        expiresAt = .now.advanced(by: .seconds(120))
    }

    private static func thread(for draft: PullRequestReviewLineDraft, in patch: UnifiedPatch) throws -> Thread {
        let location = draft.location
        let start = draft.startLine ?? location.line
        guard accepts(body: draft.body), hasText(draft.body) else { throw PullRequestWriteError.invalidDraft }
        guard isProviderPath(location.path),
            start > 0, location.line <= Int(Int32.max), start <= location.line,
            location.line - start <= 100
        else { throw PullRequestReviewSubmissionError.invalidLocation }

        let side = location.side
        let matches = patch.files.filter { file in
            let path = side == .old ? file.oldPath : file.newPath
            return path?.utf8.elementsEqual(location.path.utf8) == true
        }
        guard matches.count == 1, let file = matches.first, let path = file.path, isProviderPath(path),
            !file.isBinary, file.hasInlinePatch
        else { throw PullRequestReviewSubmissionError.invalidLocation }

        let matchingHunks = file.hunks.filter { hunk in
            guard hunk.isComplete else { return false }
            let rows = hunk.rows.compactMap { row -> Int? in
                switch (side, row.kind) {
                case (.old, .deletion): row.oldLine
                case (.new, .addition), (.new, .context): row.newLine
                default: nil
                }
            }
            let lineNumbers = Set(rows.filter { (start...location.line).contains($0) })
            return lineNumbers.count == location.line - start + 1
        }
        guard matchingHunks.count == 1 else { throw PullRequestReviewSubmissionError.invalidLocation }

        let providerSide = side == .old ? "LEFT" : "RIGHT"
        let startLine = start == location.line ? nil : start
        return Thread(
            path: path, side: providerSide, line: location.line,
            startLine: startLine, startSide: startLine == nil ? nil : providerSide, body: draft.body)
    }

    private static func isProviderPath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 4096
            && !path.contains("\0") && !path.contains("\u{FFFD}")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private static func accepts(body: String) -> Bool {
        body.utf8.count <= 32 * 1024 && !body.contains("\0")
    }

    private static func hasText(_ body: String) -> Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct PullRequestReviewReceipt: Equatable, Sendable {
    let id: String
    let commitOID: String
    let verdict: PullRequestReviewVerdict
    let recovered: Bool
}

enum PullRequestReviewSubmissionError: LocalizedError, Sendable {
    case providerReviewPending
    case confirmationAlreadyUsed
    case invalidLocation
    case outcomeUnknown

    var errorDescription: String? {
        switch self {
        case .providerReviewPending:
            String(localized: "Finish or discard your pending review on GitHub before submitting another.")
        case .invalidLocation:
            String(localized: "A comment no longer matches the published diff. Remove it and select a line in the current revision.")
        case .confirmationAlreadyUsed:
            String(localized: "This review confirmation has already been submitted.")
        case .outcomeUnknown:
            String(localized: "GitHub may have received this review. Check its status before submitting again.")
        }
    }
}
