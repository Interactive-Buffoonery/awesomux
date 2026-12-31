@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

@Suite("SessionPersistence shared-state serialization", .serialized)
struct SessionPersistenceDomainTests {}

extension SessionPersistenceDomainTests {
    @MainActor
    @Suite("SessionPersistence load")
    struct SessionPersistenceLoadTests {}
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    static func deeplyNestedSnapshotJSON(depth: Int) -> String {
        func pane() -> String {
            "{\"pane\":{\"id\":\"\(UUID().uuidString)\",\"title\":\"p\","
                + "\"workingDirectory\":\"~\",\"agentKind\":\"shell\","
                + "\"agentExecutionState\":\"idle\",\"unreadNotificationCount\":0}}"
        }
        var layout = pane()
        for _ in 0..<depth {
            layout =
                "{\"split\":{\"id\":\"\(UUID().uuidString)\",\"orientation\":\"vertical\","
                + "\"firstFraction\":0.5,\"first\":\(pane()),\"second\":\(layout)}}"
        }
        let sessionID = UUID().uuidString
        return "{\"schemaVersion\":2,\"groups\":[{\"id\":\"\(UUID().uuidString)\","
            + "\"name\":\"g\",\"sessions\":[{\"id\":\"\(sessionID)\",\"title\":\"t\","
            + "\"workingDirectory\":\"~\",\"isTitleUserEdited\":false,"
            + "\"layout\":\(layout),\"activePaneID\":\"\(UUID().uuidString)\"}]}],"
            + "\"selectedSessionID\":\"\(sessionID)\"}"
    }

    static var v6MixedSnapshotFixtureURL: URL {
        // Generated with JSONEncoder from the schema-v6 models at d432831.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Fixtures/session-state-v6-mixed-documents.json")
    }

    static func withTemporarySupportDirectory(
        _ operation: (URL) throws -> Void
    ) throws {
        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-session-persistence")
        let tempDir = temporaryDirectory.url
        defer { withExtendedLifetime(temporaryDirectory) {} }

        try SessionPersistence.withTemporarySupportDirectory(tempDir) {
            try operation(tempDir)
        }
    }

    static func withTemporarySupportDirectoryAsync(
        _ operation: (URL) async throws -> Void
    ) async throws {
        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-session-persistence")
        let tempDir = temporaryDirectory.url
        defer { withExtendedLifetime(temporaryDirectory) {} }

        try await SessionPersistence.withTemporarySupportDirectoryAsync(tempDir) {
            try await operation(tempDir)
        }
    }

    @discardableResult
    static func write(
        _ snapshot: SessionSnapshot,
        to tempDir: URL,
        url: URL? = nil
    ) throws -> Data {
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true
        )
        try data.write(to: url ?? tempDir.appending(path: "session-state.json"))
        return data
    }

    static func sanitizedArchives(in tempDir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("session-state.sanitized-")
                && $0.pathExtension == "json"
        }
    }

    static func corruptedArchives(in tempDir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("session-state.corrupted-")
                && $0.pathExtension == "json"
        }
    }

    static func unsavedArchives(in tempDir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("session-state.unsaved-")
                && $0.pathExtension == "json"
        }
    }

    static func tabSnapshot(includesTerminalTab: Bool) throws -> SessionSnapshot {
        let source = try #require(Self.snapshot(groupName: "replacement").groups.first?.sessions.first)
        let document = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/document.md"), title: "doc")
        let target = try #require(RemoteTarget(user: "dev", host: "buildbox.example"))
        let hidden = TerminalPane(title: "hidden", workingDirectory: "~", executionPlan: .ssh(SSHExecution(target: target)))
        let group = DocumentGroup(
            entries: includesTerminalTab ? [.terminal(hidden), .document(document)] : [.document(document)],
            selectedTabID: document.id
        )
        var workspace = source
        workspace.layout = .split(
            TerminalSplit(
                orientation: .vertical, first: source.layout, second: .documentGroup(group)
            ))
        return SessionSnapshot(
            groups: [SessionGroup(name: "replacement", sessions: [workspace])],
            selectedSessionID: workspace.id
        )
    }

    static func snapshot(groupName: String) -> SessionSnapshot {
        let pane = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let session = TerminalSession(
            title: "shell",
            workingDirectory: "~",
            agentKind: .shell,
            agentState: .idle,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        return SessionSnapshot(
            groups: [SessionGroup(name: groupName, sessions: [session])],
            selectedSessionID: session.id
        )
    }

    static func remoteSnapshot(
        groupName: String,
        cacheURL: URL,
        remotePath: String
    ) -> SessionSnapshot {
        let terminal = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let document = DocumentPane(
            fileURL: cacheURL,
            title: cacheURL.lastPathComponent,
            remoteResourceIdentity: ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "devbox")!),
                path: ResourcePath(rawValue: remotePath)
            )
        )
        let session = TerminalSession(
            title: "shell",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(terminal),
                    second: .documentGroup(
                        DocumentGroup(tabs: [document], selectedTabID: document.id)
                    )
                )
            ),
            activePaneID: terminal.id
        )
        return SessionSnapshot(
            groups: [SessionGroup(name: groupName, sessions: [session])],
            selectedSessionID: session.id
        )
    }
}
