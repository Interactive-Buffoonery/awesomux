import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Foundation
import SecureFileIO

extension RemoteMarkdownFetchCoordinator {
    final class Cohort: @unchecked Sendable {

        let id = UUID()
        private let lock = NSLock()
        private static let unscoped = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        private var consumerCountsByScope: [UUID: [Consumer: Int]] = [:]
        private var announcementOwnerScopes: Set<UUID> = []
        private var outcomeOwnerScopes: Set<UUID> = []

        private var admissionState = AdmissionState.pending
        private var admissionRevision: UInt64 = 0
        private var admissions: [Admission?] = []

        /// A live waiter claims completion independently of loading ownership.
        func claimOutcome(sessionID: UUID?) -> Bool {
            lock.withLock { outcomeOwnerScopes.insert(sessionID ?? Self.unscoped).inserted }
        }

        func registerParticipant(_ consumer: Consumer, sessionID: UUID?, admission: Admission?) -> Bool? {
            lock.withLock {
                guard admissionState != .refused else { return nil }
                admissionRevision &+= 1
                admissions.append(admission)
                let scope = sessionID ?? Self.unscoped
                consumerCountsByScope[scope, default: [:]][consumer, default: 0] += 1
                guard consumer != .restore, announcementOwnerScopes.insert(scope).inserted else { return false }
                return true
            }
        }

        func register(_ consumer: Consumer, sessionID: UUID?) -> Bool {
            registerParticipant(consumer, sessionID: sessionID, admission: nil) ?? false
        }

        /// The admission decision after queued predecessors defines operation start.
        func admit() async -> Bool {
            while true {
                let snapshot = lock.withLock { (admissionState, admissionRevision, admissions) }
                switch snapshot.0 {
                case .admitted: return true
                case .refused: return false
                case .pending: break
                }
                let permitted = await MainActor.run {
                    snapshot.2.contains { predicate in predicate?() ?? true }
                }
                let decision: Bool? = lock.withLock {
                    switch admissionState {
                    case .admitted: return true
                    case .refused: return false
                    case .pending: break
                    }
                    guard admissionRevision == snapshot.1 else { return nil }
                    admissionState = permitted ? .admitted : .refused
                    admissions.removeAll()
                    return permitted
                }
                if let decision { return decision }
            }
        }

        func register(_ consumer: Consumer) -> Bool {
            register(consumer, sessionID: nil)
        }

        func add(_ consumer: Consumer) {
            lock.withLock {
                consumerCountsByScope[Self.unscoped, default: [:]][consumer, default: 0] += 1
            }
        }

        func hasFailurePresenter(sessionID: UUID?) -> Bool {
            lock.withLock {
                let scope = sessionID ?? Self.unscoped
                let counts = consumerCountsByScope[scope, default: [:]]
                return counts[.document, default: 0] > 0
                    || counts[.failurePresenter, default: 0] > 0
            }
        }

        func hasInteractiveConsumer(sessionID: UUID?) -> Bool {
            lock.withLock {
                let counts = consumerCountsByScope[sessionID ?? Self.unscoped, default: [:]]
                return counts[.document, default: 0] > 0 || counts[.refresh, default: 0] > 0
                    || counts[.failurePresenter, default: 0] > 0
                    || counts[.other, default: 0] > 0
            }
        }

        func hasCoalescedInteractiveConsumer(sessionID: UUID?) -> Bool {
            lock.withLock {
                let counts = consumerCountsByScope[sessionID ?? Self.unscoped, default: [:]]
                return counts.reduce(into: 0) { total, entry in
                    if entry.key != .restore {
                        total += entry.value
                    }
                } > 1
            }
        }
    }
}
extension RemoteMarkdownFetchCoordinator.Cohort {
    enum Consumer: Hashable, Sendable {
        case document
        case failurePresenter
        case refresh
        case restore
        case other
    }
    private enum AdmissionState { case pending, admitted, refused }
}
