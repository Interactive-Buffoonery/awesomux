import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing
@testable import awesoMux

extension CommandBridgeEnactorTests {
    enum LegacyErrorAnnouncementsCase: String, CaseIterable {
        case legacyNonzeroExitAnnouncesError
        case legacyMissingSessionAnnouncesError
    }

    @Test(arguments: LegacyErrorAnnouncementsCase.allCases)
    func legacyErrorAnnouncements(_ scenario: LegacyErrorAnnouncementsCase) async throws {
        let missingSession = scenario == .legacyMissingSessionAnnouncesError
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        var announcements: [Announcement] = []
        enactor.announceErrorEntered = { announcements.append(.errorEntered) }
        if missingSession { enactor.sessionExistsProvider = { _ in false } }
        enactor.sessionID = fixture.sessionID
        enactor.beginExitSupervision(exitCode: missingSession ? 0 : 1)
        if missingSession { await waitForLegacyProbeToSettle(enactor) }
        #expect(enactor.errorLatched)
        #expect(announcements == [.errorEntered])
    }

    enum BudgetRefillCancellationCase: String, CaseIterable {
        case sessionRepointCancelsBudgetRefill
        case surfaceTeardownCancelsBudgetRefill
        case newIncarnationReplacesBudgetRefill
        case sessionEndCancelsBudgetRefill
    }

    @Test(arguments: BudgetRefillCancellationCase.allCases)
    func budgetRefillCancellation(_ scenario: BudgetRefillCancellationCase) throws {
        switch scenario {
        case .sessionRepointCancelsBudgetRefill:
            try checkSessionRepointCancelsBudgetRefill()
        case .surfaceTeardownCancelsBudgetRefill:
            try checkSurfaceTeardownCancelsBudgetRefill()
        case .newIncarnationReplacesBudgetRefill:
            try checkNewIncarnationReplacesBudgetRefill()
        case .sessionEndCancelsBudgetRefill:
            try checkSessionEndCancelsBudgetRefill()
        }
    }

    private func checkSessionRepointCancelsBudgetRefill() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        enactor.respawnLedger.recordRespawnAttempt()
        let recoveryRecord = try #require(enactor.recoveryRecord)
        enactor.handleStatusEvents([try attachedEvent(pid: 100, createdAt: 1_700_000_000, sessionID: fixture.sessionID)])
        let pendingRefill = try #require(enactor.budgetRefillWorkItem)

        enactor.handleSessionRepoint()
        enactor.handleSessionRepoint()
        pendingRefill.perform()

        #expect(pendingRefill.isCancelled)
        #expect(enactor.budgetRefillWorkItem == nil)
        #expect(recoveryRecord.respawnLedger.respawnAttempts == 1)
    }

    private func checkSurfaceTeardownCancelsBudgetRefill() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        enactor.handleStatusEvents([try attachedEvent(pid: 100, createdAt: 1_700_000_000, sessionID: fixture.sessionID)])
        enactor.respawnLedger.recordRespawnAttempt()
        let recoveryRecord = try #require(enactor.recoveryRecord)
        let pendingRefill = try #require(enactor.budgetRefillWorkItem)

        enactor.notifyNativeSurfaceDisposed()
        enactor.notifyNativeSurfaceDisposed()
        pendingRefill.perform()

        #expect(pendingRefill.isCancelled)
        #expect(enactor.budgetRefillWorkItem == nil)
        #expect(recoveryRecord.respawnLedger.respawnAttempts == 1)
    }

    private func checkNewIncarnationReplacesBudgetRefill() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        enactor.handleStatusEvents([try attachedEvent(pid: 100, createdAt: 1_700_000_000, sessionID: fixture.sessionID)])
        let staleRefill = try #require(enactor.budgetRefillWorkItem)
        enactor.respawnLedger.recordRespawnAttempt()
        let recoveryRecord = try #require(enactor.recoveryRecord)

        enactor.handleStatusEvents([try attachedEvent(pid: 200, createdAt: 1_700_000_100, sessionID: fixture.sessionID)])
        let currentRefill = try #require(enactor.budgetRefillWorkItem)
        staleRefill.perform()

        #expect(staleRefill.isCancelled)
        #expect(staleRefill !== currentRefill)
        #expect(recoveryRecord.respawnLedger.respawnAttempts == 1)

        currentRefill.perform()
        #expect(recoveryRecord.respawnLedger.respawnAttempts == 0)
        #expect(enactor.budgetRefillWorkItem == nil)
    }

    private func checkSessionEndCancelsBudgetRefill() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        enactor.handleStatusEvents([try attachedEvent(pid: 100, createdAt: 1_700_000_000, sessionID: fixture.sessionID)])
        let pendingRefill = try #require(enactor.budgetRefillWorkItem)
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }
        enactor.beginStatusWatch(channel: channel)
        let event = try #require(
            Self.sessionEndEvent(
                token: channel.token,
                terminalSessionID: fixture.sessionID,
                reason: .detached
            ))

        enactor.handleStatusEvents([event])

        #expect(pendingRefill.isCancelled)
        #expect(enactor.budgetRefillWorkItem == nil)
    }

    @Test("stale legacy probe cannot win after same-identity repoint")
    func staleLegacyProbeCannotClearNewProbe() async throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        let sessionID = fixture.sessionID
        var resumeOldProbe: (() -> Void)?
        var resumeNewProbe: (() -> Void)?
        var oldProbeReturned = false
        var probeCount = 0
        enactor.sessionExistsProvider = { sessionID in
            #expect(sessionID == fixture.sessionID)
            probeCount += 1
            await awaitSignal { continuation in
                let resume = { continuation.resume() }
                if probeCount == 1 {
                    resumeOldProbe = resume
                } else {
                    resumeNewProbe = resume
                }
            }
            if probeCount == 2, resumeOldProbe != nil {
                oldProbeReturned = true
            }
            return false
        }

        enactor.sessionID = sessionID
        enactor.beginExitSupervision(exitCode: 0)
        for _ in 0..<1_000 where resumeOldProbe == nil {
            await Task.yield()
        }
        #expect(resumeOldProbe != nil)

        enactor.handleSessionRepoint()
        enactor.sessionID = sessionID
        enactor.beginExitSupervision(exitCode: 0)
        for _ in 0..<1_000 where resumeNewProbe == nil {
            await Task.yield()
        }
        #expect(resumeNewProbe != nil)
        #expect(enactor.exitProbeInFlight)

        resumeOldProbe?()
        for _ in 0..<1_000 where !oldProbeReturned {
            await Task.yield()
        }
        await Task.yield()

        #expect(oldProbeReturned)
        #expect(enactor.exitProbeInFlight)

        resumeNewProbe?()
        await waitForLegacyProbeToSettle(enactor)
    }
}
