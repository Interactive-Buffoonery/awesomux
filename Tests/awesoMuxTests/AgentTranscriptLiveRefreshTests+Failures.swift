import AwesoMuxBridgeProtocol
import AwesoMuxTestSupport
import Foundation
import SecureFileIO
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension AgentTranscriptLiveRefreshTests {
    // MARK: - Failure mapping

    enum SecurityRefusalStopsFollowingCase: String, CaseIterable {
        case wrongOwnerGivesUp
        case failedDiscoveryGivesUp
        case recoverySecurityRefusalGivesUp
    }

    @Test(arguments: SecurityRefusalStopsFollowingCase.allCases)
    func securityRefusalStopsFollowing(_ scenario: SecurityRefusalStopsFollowingCase) async throws {
        switch scenario {
        case .wrongOwnerGivesUp:
            let discoveries = try await discoveryCount(
                whenRefreshFailsWith: .unavailable(.unreadable(.wrongOwner))
            )
            #expect(discoveries == 0, "a security refusal must not rediscover")
        case .failedDiscoveryGivesUp:
            let renders = RenderRecorder()
            let discoveries = RenderRecorder()
            let loop = AgentTranscriptLiveRefresh(
                gate: AgentTranscriptRenderGate(),
                pinned: nil,
                onPin: { _ in },
                discover: {
                    await discoveries.began()
                    return .failure(.unreadable(.wrongOwner))
                },
                refresh: { _, _ in
                    await renders.began()
                    return .success(renderedCacheURL)
                },
                watch: FakeWatch().operation
            )
            await loop.run()
            #expect(renders.startCount == 0)
            #expect(discoveries.startCount == 1, "a security refusal is not a transient")
        case .recoverySecurityRefusalGivesUp:
            let directory = try TemporaryDirectory(prefix: "awesomux-live-refresh")
            defer { withExtendedLifetime(directory) {} }
            let pinned = try transcript(in: directory)
            let discoveries = RenderRecorder()
            let watch = FakeWatch()
            let loop = AgentTranscriptLiveRefresh(
                gate: AgentTranscriptRenderGate(),
                pinned: pinned,
                onPin: { _ in },
                discover: {
                    await discoveries.began()
                    return .failure(.unreadable(.wrongOwner))
                },
                refresh: { _, _ in .failure(.unavailable(.notFound)) },
                watch: watch.operation
            )

            await loop.run()

            #expect(discoveries.startCount == 1)
            #expect(!watch.isWatching)
            #expect(watch.stopCount == 2)
        }
    }

    @Test("the third event-driven source recovery failure exhausts the bound")
    func sourceRecoveryExhaustsAtTheBound() async throws {
        let directory = try TemporaryDirectory(prefix: "awesomux-live-refresh")
        defer { withExtendedLifetime(directory) {} }
        let pinned = try transcript(in: directory)
        let discoveries = RenderRecorder()
        let watch = FakeWatch()
        let loop = AgentTranscriptLiveRefresh(
            gate: AgentTranscriptRenderGate(),
            pinned: pinned,
            onPin: { _ in },
            discover: {
                await discoveries.began()
                return .failure(.notFound)
            },
            refresh: { _, _ in .failure(.unavailable(.notFound)) },
            watch: watch.operation
        )
        let task = Task { await loop.run() }

        #expect(await waitUntil { discoveries.startCount == 1 })
        watch.tick()
        #expect(await waitUntil { discoveries.startCount == 2 })
        watch.tick()
        await task.value

        #expect(!watch.isWatching)
    }

    // MARK: - Cancellation during discovery

    /// `Task.detached` does not inherit cancellation, so discovery runs to
    /// completion after the enclosing `.task(id:)` has gone away. Everything
    /// downstream of it — pinning, the `@State` write through `onPin`, arming a
    /// watcher — would belong to a generation that no longer exists.
    @Test("a task cancelled during discovery pins nothing and arms no watcher")
    func cancellationDuringDiscoveryStopsBeforePinning() async throws {
        let directory = try TemporaryDirectory(prefix: "awesomux-live-refresh")
        defer { withExtendedLifetime(directory) {} }
        let discovered = try transcript(in: directory)
        let scheduler = TestScheduler()
        let pins = RenderRecorder()
        let renders = RenderRecorder()
        let watch = FakeWatch()

        let loop = AgentTranscriptLiveRefresh(
            gate: AgentTranscriptRenderGate(),
            pinned: nil,
            onPin: { _ in pins.count() },
            discover: {
                await scheduler.wait(for: .zero)
                return .success(discovered)
            },
            refresh: { _, _ in
                await renders.began()
                return .success(renderedCacheURL)
            },
            watch: watch.operation
        )
        let task = Task { await loop.run() }
        #expect(await waitUntil { scheduler.sleeperCount == 1 })

        task.cancel()
        scheduler.advanceOneCycle()
        await task.value

        #expect(pins.startCount == 0, "a cancelled task must not write the view's pinned state")
        #expect(watch.watchedURLs.isEmpty, "a cancelled task must not arm a watcher")
        #expect(renders.startCount == 0)
    }

    // MARK: - Budget

    /// Runs a pinned loop whose refresh always fails with `failure` and reports
    /// how many full discoveries it attempted before stopping. The loop
    /// terminates on its own — no cancellation.
    private func discoveryCount(
        whenRefreshFailsWith failure: AgentTranscriptOpenFailure
    ) async throws -> Int {
        let directory = try TemporaryDirectory(prefix: "awesomux-live-refresh")
        defer { withExtendedLifetime(directory) {} }
        let discovered = try transcript(in: directory)
        let discoveries = RenderRecorder()
        let pins = RenderRecorder()

        let loop = AgentTranscriptLiveRefresh(
            gate: AgentTranscriptRenderGate(),
            pinned: discovered,
            onPin: { _ in pins.count() },
            discover: {
                await discoveries.began()
                return .success(discovered)
            },
            refresh: { _, _ in .failure(failure) },
            watch: FakeWatch().operation
        )
        await loop.run()
        #expect(pins.startCount == discoveries.startCount, "every discovery re-pins the transcript")
        return discoveries.startCount
    }
}
