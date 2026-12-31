import AwesoMuxTestSupport
import Foundation
import SQLite3
import Testing
@testable import AwesoMuxCore

extension OpenCodeTranscriptDatabaseTests {
    @Test("an exact session reads committed WAL rows in chronological order")
    func readsLiveWALByExactSessionID() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.insertSession("ses_target")
        try fixture.insertSession("ses_other")
        try fixture.insertMessage(
            id: "msg_2", sessionID: "ses_target", time: 2,
            role: "assistant", part: .init(id: "part_2", content: ["type": "text", "text": "second"])
        )
        try fixture.insertMessage(
            id: "msg_1", sessionID: "ses_target", time: 1,
            role: "user", part: .init(id: "part_1", content: ["type": "text", "text": "first"])
        )
        try fixture.insertMessage(
            id: "msg_other", sessionID: "ses_other", time: 3,
            role: "user", part: .init(id: "part_other", content: ["type": "text", "text": "not ours"])
        )

        let snapshot = try OpenCodeTranscriptDatabase.read(
            dataHome: fixture.dataHome,
            sessionID: "ses_target"
        ).get()

        #expect(snapshot.messages.map(\.id) == ["msg_1", "msg_2"])
        #expect(
            snapshot.messages.flatMap(\.parts).compactMap(\.data).contains {
                String(data: $0, encoding: .utf8)?.contains("first") == true
            })
        #expect(
            !snapshot.messages.flatMap(\.parts).compactMap(\.data).contains {
                String(data: $0, encoding: .utf8)?.contains("not ours") == true
            })
    }

    @Test("non-renderable recent rows cannot hide the last renderable turn")
    func neverEmptyWhenSessionHasARenderableTurn() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.insertSession("ses_target")
        try fixture.insertMessage(
            id: "msg_old", sessionID: "ses_target", time: 1,
            role: "user", part: .init(id: "part_old", content: ["type": "text", "text": "kept"])
        )
        for index in 2...20 {
            try fixture.insertMessage(
                id: "msg_\(index)", sessionID: "ses_target", time: index,
                role: "assistant", part: .init(id: "part_\(index)", content: ["type": "step-start"])
            )
        }

        let snapshot = try OpenCodeTranscriptDatabase.read(
            dataHome: fixture.dataHome,
            sessionID: "ses_target",
            maximumTurns: 1
        ).get()

        #expect(snapshot.messages.map(\.id) == ["msg_old"])
        #expect(!snapshot.isTruncated)
    }

    @Test("read-only open never creates a missing database")
    func missingDatabaseStaysMissing() throws {
        let directory = try TemporaryDirectory(prefix: "opencode-transcript-missing")
        let dataHome = directory.url.appending(path: "opencode", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dataHome, withIntermediateDirectories: true)
        let databaseURL = dataHome.appending(path: "opencode.db")

        #expect(
            OpenCodeTranscriptDatabase.read(dataHome: dataHome, sessionID: "ses_target")
                == .failure(.notFound)
        )
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
    }

    @Test("a closed WAL database remains readable without sidecars or directory writes")
    func readsClosedWALWithoutSidecarsInReadOnlyDirectory() throws {
        let fixture = try Fixture()
        try fixture.insertSession("ses_target")
        try fixture.insertMessage(
            id: "msg_1", sessionID: "ses_target", time: 1,
            role: "user", part: .init(id: "part_1", content: ["type": "text", "text": "deployed"])
        )
        fixture.close()
        try fixture.removeWALSidecars()
        try fixture.makeDataHomeReadOnly()
        defer { try? fixture.restoreDataHomePermissions() }

        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path + "-shm"))

        let snapshot = try OpenCodeTranscriptDatabase.read(
            dataHome: fixture.dataHome,
            sessionID: "ses_target"
        ).get()

        #expect(snapshot.messages.map(\.id) == ["msg_1"])
        #expect(
            snapshot.messages.flatMap(\.parts).compactMap(\.data).contains {
                String(data: $0, encoding: .utf8)?.contains("deployed") == true
            })
    }

    @Test("a symlink cannot redirect the fixed database path")
    func finalSymlinkIsRefused() throws {
        let fixture = try Fixture()
        let target = fixture.databaseURL
        fixture.close()
        let linkHome = fixture.root.url.appending(path: "linked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linkHome.appending(path: "opencode.db"),
            withDestinationURL: target
        )

        #expect(
            OpenCodeTranscriptDatabase.read(dataHome: linkHome, sessionID: "ses_target")
                == .failure(.databaseUnavailable)
        )
    }

    @Test("a corrupt part row cannot leak another session through a shared message id")
    func mismatchedPartSessionIDIsIgnored() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.insertSession("ses_target")
        try fixture.insertSession("ses_other")
        try fixture.insertMessage(
            id: "msg_shared", sessionID: "ses_target", time: 1,
            role: "user", part: .init(id: "part_target", content: ["type": "text", "text": "ours"])
        )
        try fixture.insertForeignPart(
            id: "part_foreign",
            messageID: "msg_shared",
            sessionID: "ses_other",
            time: 2,
            part: ["type": "text", "text": "not ours"]
        )

        let snapshot = try OpenCodeTranscriptDatabase.read(
            dataHome: fixture.dataHome,
            sessionID: "ses_target"
        ).get()

        #expect(snapshot.messages.map(\.id) == ["msg_shared"])
        #expect(
            snapshot.messages.flatMap(\.parts).compactMap(\.data).contains {
                String(data: $0, encoding: .utf8)?.contains("ours") == true
            })
        #expect(
            !snapshot.messages.flatMap(\.parts).compactMap(\.data).contains {
                String(data: $0, encoding: .utf8)?.contains("not ours") == true
            })
    }

    @Test("a cumulative source-byte budget keeps only the newest rows")
    func boundsCumulativeSourceBytes() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.insertSession("ses_target")
        for index in 1...3 {
            try fixture.insertMessage(
                id: "msg_\(index)", sessionID: "ses_target", time: index,
                role: "user", part: .init(id: "part_\(index)", content: ["type": "text", "text": String(repeating: "x", count: 300)])
            )
        }

        let snapshot = try OpenCodeTranscriptDatabase.read(
            dataHome: fixture.dataHome,
            sessionID: "ses_target",
            maximumSourceBytes: 500
        ).get()

        #expect(snapshot.messages.map(\.id) == ["msg_3"])
        #expect(snapshot.isTruncated)
        let retainedBytes = snapshot.messages.reduce(into: 0) { count, message in
            count += message.data?.count ?? 0
            count += message.parts.reduce(0) { $0 + ($1.data?.count ?? 0) }
        }
        #expect(retainedBytes <= 500)
    }
}
