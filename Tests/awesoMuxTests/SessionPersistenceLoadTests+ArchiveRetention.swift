@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum ArchiveRetentionCase: String, CaseIterable {
    case corruptedArchivesArePruned
    case keepEarliestCapture = "unsavedArchiveRetentionPreservesEarliestCapture"
    case pinCurrentIncident = "unsavedArchiveRetentionPinsCurrentIncident"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: ArchiveRetentionCase.allCases)
    func archiveRetention(_ scenario: ArchiveRetentionCase) async throws {
        switch scenario {
        case .corruptedArchivesArePruned: try corruptedArchivesArePruned()
        case .keepEarliestCapture: try keepEarliestCapture()
        case .pinCurrentIncident: try await pinCurrentIncident()
        }
    }

    private func corruptedArchivesArePruned() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            // Each load() quarantines the snapshot; repeat well past the cap and
            // confirm the archives don't accumulate unbounded.
            for _ in 0..<(SessionPersistence.maxQuarantineArchives + 5) {
                try Data("{not-json".utf8).write(to: snapshotURL)
                _ = SessionPersistence.load()
            }

            let archives = try Self.corruptedArchives(in: tempDir)
            #expect(archives.count == SessionPersistence.maxQuarantineArchives)
        }
    }

    private func keepEarliestCapture() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try Data("{not-json".utf8).write(to: snapshotURL)
            #expect(SessionPersistence.load().recoveryWarning?.preventsInitialSave == true)

            // `archiveTimestamp()` only has second resolution and these flushes
            // land inside one second, so pin each archive's creation date by
            // hand rather than trusting the sort to break real-world ties.
            // Dates are in the past, which also keeps the freshly written file
            // genuinely newest at every prune.
            let epoch = Date(timeIntervalSince1970: 1_700_000_000)
            var dated: Set<URL> = []
            let quitCount = SessionPersistence.maxQuarantineArchives + 2
            for index in 0..<quitCount {
                let flushResult = SessionPersistence.flush(
                    SessionStore(restoring: Self.snapshot(groupName: "quit \(index)"))
                )
                guard case .failure(.warningNotActive) = flushResult else {
                    Issue.record("expected the recovery gate to refuse quit \(index)")
                    return
                }
                for archive in try Self.unsavedArchives(in: tempDir) where !dated.contains(archive) {
                    try FileManager.default.setAttributes(
                        [.creationDate: epoch.addingTimeInterval(TimeInterval(index))],
                        ofItemAtPath: archive.path
                    )
                    dated.insert(archive)
                }
                if index == 0 {
                    let markerURL = tempDir.appending(path: "session-state.unsaved.incident")
                    let markerFileName = try String(contentsOf: markerURL, encoding: .utf8)
                    #expect(
                        try Self.unsavedArchives(in: tempDir).contains {
                            $0.lastPathComponent == markerFileName
                        }
                    )
                    let permissions =
                        try FileManager.default
                        .attributesOfItem(atPath: markerURL.path)[.posixPermissions] as? NSNumber
                    #expect(permissions?.int16Value == 0o600)
                }
            }

            let survivors = try Self.unsavedArchives(in: tempDir).map {
                try SessionSnapshot.decode(from: Data(contentsOf: $0)).groups.map(\.name).joined()
            }
            #expect(survivors.count == SessionPersistence.maxQuarantineArchives)
            // The pre-incident capture survives, the newest survives, and the
            // two evictions came out of the middle.
            #expect(survivors.contains("quit 0"))
            #expect(survivors.contains("quit \(quitCount - 1)"))
            #expect(!survivors.contains("quit 1"))
            #expect(!survivors.contains("quit 2"))
        }
    }

    private func pinCurrentIncident() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data("{first-incident".utf8).write(to: snapshotURL)
            let firstWarning = try #require(SessionPersistence.load().recoveryWarning)
            let epoch = Date(timeIntervalSince1970: 1_700_000_000)
            var dated: Set<URL> = []

            try seedOldIncident(in: tempDir, epoch: epoch, dated: &dated)

            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: SessionStore(restoring: Self.snapshot(groupName: "resolved")),
                warning: firstWarning
            ).get()
            try Data("{second-incident".utf8).write(to: snapshotURL)
            #expect(SessionPersistence.load().recoveryWarning?.preventsInitialSave == true)

            let currentIncidentCount = SessionPersistence.maxQuarantineArchives + 2
            for index in 0..<currentIncidentCount {
                _ = SessionPersistence.flush(
                    SessionStore(restoring: Self.snapshot(groupName: "current incident \(index)"))
                )
                for archive in try Self.unsavedArchives(in: tempDir) where !dated.contains(archive) {
                    try FileManager.default.setAttributes(
                        [.creationDate: epoch.addingTimeInterval(TimeInterval(100 + index))],
                        ofItemAtPath: archive.path
                    )
                    dated.insert(archive)
                }
            }

            let survivors = try Self.unsavedArchives(in: tempDir).map {
                try SessionSnapshot.decode(from: Data(contentsOf: $0)).groups.map(\.name).joined()
            }
            #expect(survivors.count == SessionPersistence.maxQuarantineArchives)
            #expect(survivors.contains("current incident 0"))
            #expect(survivors.contains("current incident \(currentIncidentCount - 1)"))
            #expect(!survivors.contains("old incident 0"))
            #expect(!survivors.contains("current incident 1"))
            #expect(!survivors.contains("current incident 2"))
        }
    }

    private func seedOldIncident(in tempDir: URL, epoch: Date, dated: inout Set<URL>) throws {
        for index in 0..<3 {
            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "old incident \(index)"))
            )
            for archive in try Self.unsavedArchives(in: tempDir) where !dated.contains(archive) {
                try FileManager.default.setAttributes(
                    [.creationDate: epoch.addingTimeInterval(TimeInterval(index))],
                    ofItemAtPath: archive.path
                )
                dated.insert(archive)
            }
        }
    }
}

// The three load-time families re-archive the same bad snapshot every
// relaunch, so their oldest copy is the most redundant. The quit-time
// family inverts that: each file is a different session, and the earliest
// is the one taken closest to the incident. Oldest-first eviction there
// deletes the most valuable copy first.

// A detached debounced save can complete after a quit-time flush created
// a newer incident marker. Its snapshot predates that incident, so its
// success must not drop the pin and expose the first archive to eviction.

// Archives on disk without any marker mean an incident that began before
// the marker mechanism shipped. Anchoring the newest capture there would
// let pruning evict the earliest one — the very capture #339 keeps.
