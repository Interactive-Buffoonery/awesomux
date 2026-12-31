import AwesoMuxTestSupport
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

extension BridgeAttachAssemblyTests {
    @Test("state write cannot interleave with an identity-checked stale delete")
    func stateWriteSerializesWithStaleDelete() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-state-race-\(UUID().uuidString)", isDirectory: true)
        let (bridgeDirectory, wrapperDirectory) = try makeRaceDirectories(in: root)
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let enteredURL = root.appendingPathComponent("delete-entered")
        let releaseURL = root.appendingPathComponent("delete-release")
        let (oldChannel, successor) = try await seedState(at: stateURL)
        let successorWrite = try #require(
            AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/ctl/%C", remote: Self.remote, channel: successor
            )
        )

        try installRemoveWrapper(in: wrapperDirectory)
        let environment = [
            "PATH": wrapperDirectory.path + ":/usr/bin:/bin",
            "RACE_TARGET": stateURL.path,
            "RACE_ENTERED": enteredURL.path,
            "RACE_RELEASE": releaseURL.path,
        ]
        let staleDelete = try Self.startShell(
            AmxBackend.bridgeStateFileRemoveRemoteScript(
                stateFilePath: stateURL.path,
                remoteSocketPath: oldChannel.remoteSocketPath
            ),
            environment: environment
        )
        try #require(await Self.waitForFile(enteredURL))

        let successorWriteProcess = try Self.startShell(
            try #require(AmxBackend.bridgeStateFileWriteRemoteScript(channel: successor)),
            stdin: successorWrite.stdinData
        )
        try await ContinuousClock().sleep(for: .milliseconds(300))
        let successorFinishedBeforeDelete = !successorWriteProcess.isRunning
        try Data().write(to: releaseURL)
        try await staleDelete.waitUntilExitEventually()
        try await successorWriteProcess.waitUntilExitEventually()

        #expect(!successorFinishedBeforeDelete)
        #expect(staleDelete.terminationStatus == 0)
        #expect(successorWriteProcess.terminationStatus == 0)
        let finalState = try JSONDecoder().decode(
            BridgeStateFile.self,
            from: Data(contentsOf: stateURL)
        )
        #expect(finalState.socket == successor.remoteSocketPath)
        #expect(finalState.token == successor.token)
    }

    @Test("a signalled holder cannot remove its successor's lease")
    func signalledHolderCannotRemoveSuccessorLease() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-lock-signal-\(UUID().uuidString)", isDirectory: true)
        let bridgeDirectory = root.appendingPathComponent("bridge", isDirectory: true)
        try fileManager.createDirectory(
            at: bridgeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let lockURL = URL(fileURLWithPath: stateURL.path + ".lock", isDirectory: true)
        let firstEnteredURL = root.appendingPathComponent("first-entered")
        let secondEnteredURL = root.appendingPathComponent("second-entered")
        let secondReleaseURL = root.appendingPathComponent("second-release")
        let first = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(firstEnteredURL.path));"
                    // Sentinel is never written by design — the test terminates
                    // this shell explicitly below. The bound is the backstop for
                    // when it doesn't get that far.
                    + " "
                    + ShellWait.untilExists(
                        path: root.appendingPathComponent("never-release").path
                    )
            )
        )
        try #require(await Self.waitForFile(firstEnteredURL))
        let second = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(secondEnteredURL.path));"
                    + " "
                    + ShellWait.untilExists(path: secondReleaseURL.path)
            )
        )

        first.terminate()
        try #require(await Self.waitForFile(secondEnteredURL))
        try await first.waitUntilExitEventually()
        #expect(first.terminationStatus != 0)
        #expect(fileManager.fileExists(atPath: lockURL.path))
        #expect(second.isRunning)

        try Data().write(to: secondReleaseURL)
        try await second.waitUntilExitEventually()
        #expect(second.terminationStatus == 0)
        #expect(!fileManager.fileExists(atPath: lockURL.path))
    }
}

extension BridgeAttachAssemblyTests {
    @Test("an owner publishing its lease cannot have its empty lock parent stolen")
    func publishingLeaseCannotHaveParentStolen() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-lock-publish-\(UUID().uuidString)", isDirectory: true)
        let (bridgeDirectory, wrapperDirectory) = try makeRaceDirectories(in: root)
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let lockURL = URL(fileURLWithPath: stateURL.path + ".lock", isDirectory: true)
        let parentPublishedURL = root.appendingPathComponent("parent-published")
        let releasePublisherURL = root.appendingPathComponent("release-publisher")
        let firstEnteredURL = root.appendingPathComponent("first-entered")
        let secondEnteredURL = root.appendingPathComponent("second-entered")
        try installMakeDirectoryWrapper(in: wrapperDirectory)
        let first = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(firstEnteredURL.path))"
            ),
            environment: [
                "PATH": wrapperDirectory.path + ":/usr/bin:/bin",
                "RACE_LOCK": lockURL.path,
                "RACE_PARENT_PUBLISHED": parentPublishedURL.path,
                "RACE_RELEASE_PUBLISHER": releasePublisherURL.path,
            ]
        )
        let parentPublished = await Self.waitForFile(parentPublishedURL)
        if !parentPublished {
            try Data().write(to: releasePublisherURL)
            try await first.waitUntilExitEventually()
        }
        try #require(parentPublished)

        let second = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(secondEnteredURL.path))"
            )
        )
        try await ContinuousClock().sleep(for: .milliseconds(300))
        let secondFinishedBeforePublication = !second.isRunning
        let secondEnteredBeforePublication = fileManager.fileExists(atPath: secondEnteredURL.path)
        try Data().write(to: releasePublisherURL)
        try await first.waitUntilExitEventually()
        try await second.waitUntilExitEventually()

        #expect(!secondFinishedBeforePublication)
        #expect(!secondEnteredBeforePublication)
        #expect(first.terminationStatus == 0)
        #expect(second.terminationStatus == 0)
        #expect(fileManager.fileExists(atPath: firstEnteredURL.path))
        #expect(fileManager.fileExists(atPath: secondEnteredURL.path))
        #expect(!fileManager.fileExists(atPath: lockURL.path))
    }

    @Test("an abandoned empty lock parent fails closed after the bounded wait")
    func abandonedEmptyParentFailsClosed() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-lock-abandoned-\(UUID().uuidString)", isDirectory: true)
        let bridgeDirectory = root.appendingPathComponent("bridge", isDirectory: true)
        try fileManager.createDirectory(
            at: bridgeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let lockURL = URL(fileURLWithPath: stateURL.path + ".lock", isDirectory: true)
        let enteredURL = root.appendingPathComponent("entered")
        try fileManager.createDirectory(at: lockURL, withIntermediateDirectories: false)

        let completion = EventRecorder<Void>()
        let process = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(enteredURL.path))"
            ),
            completion: completion
        )
        let finishedWithinBound = await completion.waitForCount(1, deadline: .seconds(45))
        if !finishedWithinBound { process.terminate() }
        try await process.waitUntilExitEventually()

        #expect(finishedWithinBound)
        #expect(process.terminationStatus != 0)
        #expect(!fileManager.fileExists(atPath: enteredURL.path))
        #expect(fileManager.fileExists(atPath: lockURL.path))
    }

    @Test("an unknown identity for a live incumbent cannot reclaim its lease")
    func unknownLiveIncumbentIdentityRetainsLease() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-lock-identity-\(UUID().uuidString)", isDirectory: true)
        let (bridgeDirectory, wrapperDirectory) = try makeRaceDirectories(in: root)
        defer { try? fileManager.removeItem(at: root) }

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let firstEnteredURL = root.appendingPathComponent("first-entered")
        let releaseFirstURL = root.appendingPathComponent("release-first")
        let lookupAttemptedURL = root.appendingPathComponent("lookup-attempted")
        let secondEnteredURL = root.appendingPathComponent("second-entered")
        let first = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(firstEnteredURL.path));"
                    + " "
                    + ShellWait.untilExists(path: releaseFirstURL.path)
            )
        )
        let firstEntered = await Self.waitForFile(firstEnteredURL)
        if !firstEntered {
            try Data().write(to: releaseFirstURL)
            try await first.waitUntilExitEventually()
        }
        try #require(firstEntered)

        try installProcessLookupWrapper(in: wrapperDirectory)
        let second = try Self.startShell(
            AmxBackend.bridgeStateFileLockedRemoteScript(
                stateFilePath: stateURL.path,
                criticalSection: ": > \(Self.shellQuote(secondEnteredURL.path))"
            ),
            environment: [
                "PATH": wrapperDirectory.path + ":/usr/bin:/bin",
                "RACE_INCUMBENT_PID": String(first.processIdentifier),
                "RACE_LOOKUP_ATTEMPTED": lookupAttemptedURL.path,
            ]
        )
        let lookupAttempted = await Self.waitForFile(lookupAttemptedURL)
        let secondEnteredWhileFirstHeldLease = fileManager.fileExists(atPath: secondEnteredURL.path)
        try Data().write(to: releaseFirstURL)
        try await first.waitUntilExitEventually()
        try await second.waitUntilExitEventually()

        #expect(lookupAttempted)
        #expect(!secondEnteredWhileFirstHeldLease)
        #expect(first.terminationStatus == 0)
        #expect(second.terminationStatus == 0)
        #expect(fileManager.fileExists(atPath: secondEnteredURL.path))
    }
}

extension BridgeAttachAssemblyTests {

    private func installRemoveWrapper(in wrapperDirectory: URL) throws {
        let rmWrapper = wrapperDirectory.appendingPathComponent("rm")
        let wrapper = """
            #!/bin/sh
            for argument in "$@"; do
                if [ "$argument" = "$RACE_TARGET" ]; then
                    : > "$RACE_ENTERED"
                    \(ShellWait.untilExists(variable: "RACE_RELEASE")) || exit 97
                    break
                fi
            done
            exec /bin/rm "$@"
            """
        try Data(wrapper.utf8).write(to: rmWrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rmWrapper.path)
    }

    private func installMakeDirectoryWrapper(in wrapperDirectory: URL) throws {
        let mkdirWrapper = wrapperDirectory.appendingPathComponent("mkdir")
        let wrapper = """
            #!/bin/sh
            /bin/mkdir "$@"
            status=$?
            if [ "$status" -eq 0 ]; then
                for argument in "$@"; do
                    if [ "$argument" = "$RACE_LOCK" ]; then
                        : > "$RACE_PARENT_PUBLISHED"
                        \(ShellWait.untilExists(variable: "RACE_RELEASE_PUBLISHER")) || exit 97
                        break
                    fi
                done
            fi
            exit "$status"
            """
        try Data(wrapper.utf8).write(to: mkdirWrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mkdirWrapper.path)
    }

    private func installProcessLookupWrapper(in wrapperDirectory: URL) throws {
        let psWrapper = wrapperDirectory.appendingPathComponent("ps")
        let wrapper = """
            #!/bin/sh
            for argument in "$@"; do
                if [ "$argument" = "$RACE_INCUMBENT_PID" ]; then
                    : > "$RACE_LOOKUP_ATTEMPTED"
                    exit 0
                fi
            done
            exec /bin/ps "$@"
            """
        try Data(wrapper.utf8).write(to: psWrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: psWrapper.path)
    }

    private func makeRaceDirectories(in root: URL) throws -> (URL, URL) {
        let fileManager = FileManager.default
        let bridgeDirectory = root.appendingPathComponent("bridge", isDirectory: true)
        let wrapperDirectory = root.appendingPathComponent("bin", isDirectory: true)
        try fileManager.createDirectory(
            at: bridgeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        return (bridgeDirectory, wrapperDirectory)
    }

    private func seedState(at stateURL: URL) async throws -> (BridgeChannel, BridgeChannel) {
        let oldChannel = BridgeChannel(
            token: "old-token",
            gen: 1,
            localSocketPath: "/tmp/old-local.sock",
            remoteSocketPath: "/tmp/awesomux-bridge-old.sock",
            stateFilePath: stateURL.path,
            session: Self.sessionID
        )
        let successor = BridgeChannel(
            token: "successor-token",
            gen: 2,
            localSocketPath: "/tmp/successor-local.sock",
            remoteSocketPath: "/tmp/awesomux-bridge-successor.sock",
            stateFilePath: stateURL.path,
            session: Self.sessionID
        )
        let oldWrite = try #require(
            AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/ctl/%C", remote: Self.remote, channel: oldChannel
            )
        )
        try await Self.runShell(
            try #require(AmxBackend.bridgeStateFileWriteRemoteScript(channel: oldChannel)),
            stdin: oldWrite.stdinData
        )
        return (oldChannel, successor)
    }
}
