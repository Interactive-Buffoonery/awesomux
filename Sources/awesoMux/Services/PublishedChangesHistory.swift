import AwesoMuxCore
import CryptoKit
import Foundation

@MainActor
enum PublishedChangesHistory {
    struct Record: Codable {
        let firstSeen: PublishedChangesRevision
        var reviewed: PublishedChangesRevision?
        var lastObserved: Date? = nil

        var mostRecentActivity: Date {
            max(lastObserved ?? firstSeen.seenAt, reviewed?.seenAt ?? firstSeen.seenAt)
        }
    }

    private static let defaultsKey = "publishedChangesRevisionHistory.v1"
    private static let capacity = 256
    // Fold touches into the next write rather than writing defaults on every observation.
    private static var observed: [String: Date] = [:]

    static func observe(
        identity: PullRequestIdentity, providerID: String, revision: PublishedChangesRevision
    ) -> Record {
        let key = storageKey(identity, providerID: providerID)
        var entries = read()
        if let existing = entries[key] {
            let now = Date.now
            observed[key] = now
            if observed.count > capacity, let oldest = observed.min(by: { $0.value < $1.value })?.key {
                observed[oldest] = nil
            }
            return existing
        }
        let record = Record(firstSeen: revision, reviewed: nil)
        entries[key] = record
        write(entries)
        return record
    }

    static func markReviewed(
        identity: PullRequestIdentity, providerID: String, revision: PublishedChangesRevision
    ) -> Record {
        let key = storageKey(identity, providerID: providerID)
        var entries = read()
        var record = entries[key] ?? Record(firstSeen: revision, reviewed: nil)
        record.reviewed = PublishedChangesRevision(base: revision.base, head: revision.head)
        entries[key] = record
        write(entries)
        return record
    }

    private static func storageKey(_ identity: PullRequestIdentity, providerID: String) -> String {
        let fields = [
            identity.profileID.uuidString, identity.host, String(identity.accountID), identity.accountLogin,
            identity.repository, String(identity.number), providerID,
        ]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func read() -> [String: Record] {
        guard let stored = UserDefaults.standard.data(forKey: defaultsKey), stored.count <= 512 * 1024,
            let entries = try? JSONDecoder().decode([String: Record].self, from: stored)
        else { return [:] }
        return entries.filter { _, record in
            [record.firstSeen, record.reviewed].compactMap { $0 }.allSatisfy {
                PublishedChangesRevision.isObjectID($0.base) && PublishedChangesRevision.isObjectID($0.head)
            }
        }
    }

    private static func write(_ entries: [String: Record]) {
        let touched = entries.map { key, value in
            var record = value
            if let lastObserved = observed[key] {
                record.lastObserved = max(lastObserved, record.mostRecentActivity)
            }
            return (key: key, value: record)
        }
        let recent = touched.sorted { $0.value.mostRecentActivity > $1.value.mostRecentActivity }
            .prefix(capacity)
        let capped = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        if let bytes = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(bytes, forKey: defaultsKey)
            observed.removeAll()
        }
    }
}
