@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum CleanLoadCase: String, CaseIterable {
    case skipCleanArchive = "cleanSnapshotDoesNotCreateSanitizedArchive"
    case emptySnapshotRestoresWithoutQuarantine
    case snapshotAtExactByteCapLoads
    case subThresholdDeepLayoutDecodes
    case documentOnlyWritesV7
    case recentlyClosedTerminalWritesV8
    case mixedSnapshotRetainsHiddenTerminal
    case preserveLegacySnapshot = "upgradeBackupFailurePreservesLegacySnapshot"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: CleanLoadCase.allCases)
    func cleanLoad(_ scenario: CleanLoadCase) throws {
        switch scenario {
        case .skipCleanArchive: try skipCleanArchive()
        case .emptySnapshotRestoresWithoutQuarantine: try emptySnapshotRestoresWithoutQuarantine()
        case .snapshotAtExactByteCapLoads: try snapshotAtExactByteCapLoads()
        case .documentOnlyWritesV7: try documentOnlyWritesV7()
        case .recentlyClosedTerminalWritesV8: try recentlyClosedTerminalWritesV8()
        case .mixedSnapshotRetainsHiddenTerminal: try mixedSnapshotRetainsHiddenTerminal()
        case .preserveLegacySnapshot: try preserveLegacySnapshot()
        case .subThresholdDeepLayoutDecodes: try subThresholdDeepLayoutDecodes()
        }
    }

    private func skipCleanArchive() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try Self.write(Self.snapshot(groupName: "ops"), to: tempDir)

            let result = SessionPersistence.load()

            #expect(result.recoveryWarning == nil)
            #expect(try Self.sanitizedArchives(in: tempDir).isEmpty)
        }
    }

    private func emptySnapshotRestoresWithoutQuarantine() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshot = SessionSnapshot(groups: [], selectedSessionID: nil)
            try Self.write(snapshot, to: tempDir)

            let result = SessionPersistence.load()

            #expect(result.recoveryWarning == nil)
            #expect(result.store.groups.isEmpty)
            #expect(result.store.selectedSessionID == nil)
            #expect(try Self.corruptedArchives(in: tempDir).isEmpty)
            #expect(try Self.sanitizedArchives(in: tempDir).isEmpty)
        }
    }

    private func snapshotAtExactByteCapLoads() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotData = try JSONEncoder().encode(Self.snapshot(groupName: "exact cap"))
            let paddingCount = SessionPersistence.maxSnapshotBytes - snapshotData.count
            try #require(paddingCount > 0)
            var paddedData = snapshotData
            paddedData.append(Data(repeating: 0x20, count: paddingCount))
            #expect(paddedData.count == SessionPersistence.maxSnapshotBytes)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try paddedData.write(to: tempDir.appending(path: "session-state.json"))

            let result = SessionPersistence.load()

            #expect(result.recoveryWarning == nil)
            #expect(result.store.groups.map(\.name) == ["exact cap"])
        }
    }

    private func documentOnlyWritesV7() throws {
        let snapshot = try Self.tabSnapshot(includesTerminalTab: false)
        let document = try #require(snapshot.groups.first?.sessions.first?.layout.firstDocumentGroup?.selectedTab)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(snapshot)
        let plainDocument = try #require(String(data: encoder.encode(document), encoding: .utf8))
        let decoded = try SessionSnapshot.decode(from: data)
        #expect(decoded.schemaVersion == 7)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""tabs":[\#(plainDocument)]"#))
    }

    private func recentlyClosedTerminalWritesV8() throws {
        let mixed = try Self.tabSnapshot(includesTerminalTab: true)
        let group = try #require(mixed.groups.first)
        let session = try #require(group.sessions.first)
        let closed = RecentlyClosedWorkspace(
            sessionID: session.id, title: session.title, isTitleUserEdited: false,
            agentKind: .shell, layout: session.layout, activePaneID: session.activePaneID,
            groupID: group.id, groupName: group.name, groupRemote: nil, indexInGroup: 0, closedAt: Date()
        )
        let store = SessionStore(restoring: SessionSnapshot(groups: [], selectedSessionID: nil, recentlyClosed: [closed]))
        let decoded = try SessionSnapshot.decode(from: JSONEncoder().encode(store.snapshot()))
        #expect(decoded.schemaVersion == 8)
        #expect(decoded.recentlyClosed.first?.layout.paneIDs == closed.layout.paneIDs)
    }

    private func mixedSnapshotRetainsHiddenTerminal() throws {
        try Self.withTemporarySupportDirectory { directory in
            let original = try Self.write(Self.snapshot(groupName: "legacy"), to: directory)
            let store = SessionStore(restoring: try Self.tabSnapshot(includesTerminalTab: true))
            let live = try #require(store.groups.first?.sessions.first)
            let hidden = try #require(live.layout.firstDocumentGroup?.entries.first?.terminal)
            #expect(live.layout.visiblePaneIDs == [live.activePaneID])
            #expect(SurfaceRetainSet.paneIDs(in: store.groups) == [live.activePaneID, hidden.id])
            try SessionPersistence.flush(store).get()

            let restored = try #require(SessionPersistence.load().store.groups.first?.sessions.first)
            #expect(restored.layout.paneIDs == live.layout.paneIDs)
            let restoredHidden = try #require(restored.layout.pane(id: hidden.id))
            #expect(restoredHidden.terminalSessionID == hidden.terminalSessionID)
            #expect(restoredHidden.executionPlan == hidden.executionPlan)
            let archives = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasPrefix("session-state.pre-v8-") }
            let archive = try #require(archives.first)
            #expect(try Data(contentsOf: archive) == original)
            var file = stat()
            #expect(lstat(archive.path, &file) == 0)
            #expect(file.st_mode & 0o777 == 0o600)
        }
    }

    private func preserveLegacySnapshot() throws {
        try Self.withTemporarySupportDirectory { root in
            // Leave space for the live file's atomic temporary name,
            // but exceed PATH_MAX for the longer archive temporary name.
            var directory = root.resolvingSymlinksInPath()
            let parentLength = Int(PATH_MAX) - 70
            while directory.path.utf8.count < parentLength - 1 {
                let count = min(200, parentLength - directory.path.utf8.count - 1)
                directory.append(
                    path: String(repeating: "d", count: count),
                    directoryHint: .isDirectory)
            }

            try SessionPersistence.withTemporarySupportDirectory(directory) {
                let legacy = SessionStore(restoring: Self.snapshot(groupName: "legacy"))
                try SessionPersistence.flush(legacy).get()
                let liveURL = directory.appending(path: "session-state.json")
                let original = try Data(contentsOf: liveURL)
                let store = SessionStore(restoring: try Self.tabSnapshot(includesTerminalTab: true))
                guard case .failure(.writeFailed) = SessionPersistence.flush(store) else {
                    Issue.record("expected upgrade backup to block replacement")
                    return
                }
                #expect(try Data(contentsOf: liveURL) == original)
            }
        }
    }

    private func subThresholdDeepLayoutDecodes() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            // 60 nested splits (~3 brackets each ≈ 180, comfortably under the
            // 256 scan bound AND the restore reducer's depth-64 cap). This proves
            // the ALLOWED side of the boundary decodes without overflowing the
            // recursive Codable walk (Codex's calibration concern) and restores
            // cleanly — no quarantine. A legitimate layout never approaches even
            // this depth; real splits top out in the single digits.
            var layout: TerminalPaneLayout = .pane(
                TerminalPane(title: "leaf", workingDirectory: "~", executionPlan: .local)
            )
            for _ in 0..<60 {
                layout = .split(
                    TerminalSplit(
                        orientation: .vertical,
                        first: .pane(TerminalPane(title: "p", workingDirectory: "~", executionPlan: .local)),
                        second: layout
                    ))
            }
            let session = TerminalSession(
                title: "deep",
                workingDirectory: "~",
                layout: layout,
                activePaneID: layout.firstPaneID
            )
            let snapshot = SessionSnapshot(
                groups: [SessionGroup(name: "main", sessions: [session])],
                selectedSessionID: session.id
            )
            let data = try JSONEncoder().encode(snapshot)
            #expect(
                SessionPersistence.maxJSONNestingDepth(in: data)
                    <= SessionPersistence.maxSnapshotNestingDepth
            )
            try data.write(to: tempDir.appending(path: "session-state.json"))

            let result = SessionPersistence.load()

            // Did NOT quarantine, and the workspace came back.
            if case .archivedSnapshot = result.recoveryWarning?.kind {
                Issue.record("a valid sub-threshold layout must not be quarantined")
            }
            #expect(result.store.groups.count == 1)
            #expect(result.store.groups.first?.sessions.count == 1)
        }
    }
}
