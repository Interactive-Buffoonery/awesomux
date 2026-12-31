import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import Testing

@testable import awesoMux

@Suite("Daemon garbage collector launch policy")
struct DaemonGarbageCollectorTests {
    static let orphanUUID = "44444444-4444-4444-8444-444444444444"

    func makeStatusDirectory(files: [String: Date]) throws -> String {
        let directory = NSTemporaryDirectory() + "gc-test-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for (name, mtime) in files {
            let path = directory + "/" + name
            FileManager.default.createFile(atPath: path, contents: Data("{}".utf8))
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
        }
        return directory
    }

    enum UnavailableSessionListCase: String, CaseIterable {
        case statusSweepAbortsOnNilList
        case logSweepAbortsOnNilList
    }

    @Test(arguments: UnavailableSessionListCase.allCases)
    func unavailableSessionList(_ scenario: UnavailableSessionListCase) throws {
        switch scenario {
        case .statusSweepAbortsOnNilList:
            let orphan = "\(Self.orphanUUID)-0a1b2c3d.status.jsonl"
            let directory = try makeStatusDirectory(files: [
                orphan: Date(timeIntervalSinceNow: -86_400)
            ])
            defer { try? FileManager.default.removeItem(atPath: directory) }

            DaemonGarbageCollector.sweepStaleStatusFiles(
                live: nil,
                gcStart: Int(Date().timeIntervalSince1970),
                directory: directory
            )

            #expect(FileManager.default.fileExists(atPath: directory + "/" + orphan))
        case .logSweepAbortsOnNilList:
            let orphan = "\(Self.orphanUUID).log"
            let directory = try makeStatusDirectory(files: [
                orphan: Date(timeIntervalSinceNow: -86_400)
            ])
            defer { try? FileManager.default.removeItem(atPath: directory) }

            DaemonGarbageCollector.sweepSessionLogs(
                live: nil,
                owned: [],
                gcStart: Int(Date().timeIntervalSince1970),
                directory: directory
            )

            #expect(FileManager.default.fileExists(atPath: directory + "/" + orphan))
        }
    }

    enum DirectorySquattersCase: String, CaseIterable {
        case statusSweepSparesDirectories
        case logSweepSparesDirectories
    }

    @Test(arguments: DirectorySquattersCase.allCases)
    func directorySquatters(_ scenario: DirectorySquattersCase) throws {
        switch scenario {
        case .statusSweepSparesDirectories:
            let directory = try makeStatusDirectory(files: [:])
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let squatter = directory + "/\(Self.orphanUUID)-0a1b2c3d.status.jsonl"
            try FileManager.default.createDirectory(atPath: squatter, withIntermediateDirectories: false)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: squatter
            )

            DaemonGarbageCollector.sweepStaleStatusFiles(
                live: [],
                gcStart: Int(Date().timeIntervalSince1970),
                directory: directory
            )

            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: squatter, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
        case .logSweepSparesDirectories:
            let directory = try makeStatusDirectory(files: [:])
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let squatter = directory + "/\(Self.orphanUUID).log"
            try FileManager.default.createDirectory(atPath: squatter, withIntermediateDirectories: false)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: squatter
            )

            DaemonGarbageCollector.sweepSessionLogs(
                live: [],
                owned: [],
                gcStart: Int(Date().timeIntervalSince1970),
                directory: directory
            )

            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: squatter, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
        }
    }

    @Test("status sweep spares attached sessions, reclaims unattached generations")
    func statusSweepUsesAttachmentAsTheDiscriminator() throws {
        let sessionID = TerminalSessionID(rawValue: Self.orphanUUID)!
        let file = "\(Self.orphanUUID)-0a1b2c3d.status.jsonl"
        let directory = try makeStatusDirectory(files: [
            file: Date(timeIntervalSinceNow: -86_400)
        ])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let gcStart = Int(Date().timeIntervalSince1970)

        // An attached client (clients > 0) protects the file however old.
        DaemonGarbageCollector.sweepStaleStatusFiles(
            live: [LiveDaemon(id: sessionID, pid: 1, createdEpoch: 1, clients: 1)],
            gcStart: gcStart,
            directory: directory
        )
        #expect(FileManager.default.fileExists(atPath: directory + "/" + file))

        // A live but unattached daemon does not: the stale generation is
        // reclaimed even though the session itself persists.
        DaemonGarbageCollector.sweepStaleStatusFiles(
            live: [LiveDaemon(id: sessionID, pid: 1, createdEpoch: 1, clients: 0)],
            gcStart: gcStart,
            directory: directory
        )
        #expect(!FileManager.default.fileExists(atPath: directory + "/" + file))
    }

    @Test("log sweep spares an owned session's log even with no live daemon")
    func logSweepSparesOwnedForResurrection() throws {
        // A session dead at the list snapshot but present in `owned` may be
        // recreated by restore, reopening the same log path mid-sweep — so its
        // log must survive even though no daemon is live for it.
        let ownedUUID = "77777777-7777-4777-8777-777777777777"
        let ownedLog = "\(ownedUUID).log"
        let orphanLog = "\(Self.orphanUUID).log"
        let old = Date(timeIntervalSinceNow: -86_400)
        let directory = try makeStatusDirectory(files: [ownedLog: old, orphanLog: old])
        defer { try? FileManager.default.removeItem(atPath: directory) }

        DaemonGarbageCollector.sweepSessionLogs(
            live: [],
            owned: [TerminalSessionID(rawValue: ownedUUID)!],
            gcStart: Int(Date().timeIntervalSince1970),
            directory: directory
        )

        #expect(FileManager.default.fileExists(atPath: directory + "/" + ownedLog))
        #expect(!FileManager.default.fileExists(atPath: directory + "/" + orphanLog))
    }

}
