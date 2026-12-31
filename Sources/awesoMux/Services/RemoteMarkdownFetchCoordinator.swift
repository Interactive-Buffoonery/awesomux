import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Foundation
import SecureFileIO

final class RemoteMarkdownFetchCoordinator: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let identity: ResourceIdentity
        let cacheDirectoryPath: String
        var transport: RemoteMarkdownTransport = .managed
    }

    static let shared = RemoteMarkdownFetchCoordinator()
    typealias Admission = @MainActor @Sendable () -> Bool

    // Synchronous registration reserves a prune turn before its caller returns;
    // an actor method could let a later fetch enqueue first while the call is
    // suspended at the actor boundary.
    private let lock = NSLock()
    struct Attempt: Sendable {
        let outcome: RemoteMarkdownFetchOutcome?
        let cohort: Cohort
        let announcementSessionID: UUID?

        var hasFailurePresenter: Bool {
            cohort.hasFailurePresenter(sessionID: announcementSessionID)
        }

        var hasInteractiveConsumer: Bool {
            cohort.hasInteractiveConsumer(sessionID: announcementSessionID)
        }

        var hasCoalescedInteractiveConsumer: Bool {
            cohort.hasCoalescedInteractiveConsumer(sessionID: announcementSessionID)
        }
    }

    struct PreparedAttempt: Sendable {
        let cohort: Cohort
        let announcementSessionID: UUID?
        let ownsAnnouncements: Bool
        let task: Task<RemoteMarkdownFetchOutcome?, Never>
        let isNew: Bool
        let onCoalesced: (@Sendable () async -> Void)?
        let onRegistered: (@Sendable () async -> Void)?

        init(
            cohort: Cohort,
            announcementSessionID: UUID? = nil,
            ownsAnnouncements: Bool,
            task: Task<RemoteMarkdownFetchOutcome?, Never>,
            isNew: Bool,
            onCoalesced: (@Sendable () async -> Void)?,
            onRegistered: (@Sendable () async -> Void)?
        ) {
            self.cohort = cohort
            self.announcementSessionID = announcementSessionID
            self.ownsAnnouncements = ownsAnnouncements
            self.task = task
            self.isNew = isNew
            self.onCoalesced = onCoalesced
            self.onRegistered = onRegistered
        }

        func value() async -> Attempt {
            if isNew {
                await onRegistered?()
            } else {
                await onCoalesced?()
            }
            let outcome = await task.value
            return Attempt(
                outcome: outcome,
                cohort: cohort,
                announcementSessionID: announcementSessionID
            )
        }
    }

    private struct InFlightFetch {
        let id: UUID
        let task: Task<RemoteMarkdownFetchOutcome?, Never>
        let cohort: Cohort
    }

    private var inFlight: [Key: InFlightFetch] = [:]
    private struct DirectoryTail {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct DirectoryRegistration {
        let path: String
        let id: UUID
        let task: Task<Void, Never>
    }

    private var directoryTails: [String: DirectoryTail] = [:]
}

extension RemoteMarkdownFetchCoordinator {
    /// Tail scopes. Fetches serialize per SSH target within a cache directory
    /// so tabs on independent hosts proceed in parallel instead of queueing
    /// behind one another's full SSH timeout. Prune still chains after every
    /// in-flight fetch for its directory, whatever the target.
    private static func fetchScope(cacheDirectoryPath: String, targetKey: String) -> String {
        "fetch\n\(cacheDirectoryPath)\n\(targetKey)"
    }

    private static func fetchScopePrefix(cacheDirectoryPath: String) -> String {
        "fetch\n\(cacheDirectoryPath)\n"
    }

    private static func pruneScope(cacheDirectoryPath: String) -> String {
        "prune\n\(cacheDirectoryPath)"
    }

    private static func targetKey(for key: Key) -> String {
        key.identity.remoteTarget?.sshDestination ?? "local"
    }

    func value(
        for key: Key,
        consumer: Cohort.Consumer = .other,
        announcementSessionID: UUID? = nil,
        onCoalesced: (@Sendable () async -> Void)? = nil,
        onRegistered: (@Sendable () async -> Void)? = nil,
        admission: Admission? = nil,
        operation: @escaping @Sendable () async -> RemoteMarkdownFetchOutcome?
    ) async -> Attempt {
        await prepare(
            for: key,
            consumer: consumer,
            announcementSessionID: announcementSessionID,
            onCoalesced: onCoalesced,
            onRegistered: onRegistered,
            admission: admission,
            operation: operation
        ).value()
    }

    func prepare(
        for key: Key,
        consumer: Cohort.Consumer = .other,
        announcementSessionID: UUID? = nil,
        onCoalesced: (@Sendable () async -> Void)? = nil,
        onRegistered: (@Sendable () async -> Void)? = nil,
        admission: Admission? = nil,
        operation: @escaping @Sendable () async -> RemoteMarkdownFetchOutcome?
    ) -> PreparedAttempt {
        switch registerFetch(
            for: key,
            consumer: consumer,
            announcementSessionID: announcementSessionID,
            admission: admission,
            operation: operation
        ) {
        case .existing(let task, let cohort, let ownsAnnouncements):
            PreparedAttempt(
                cohort: cohort,
                announcementSessionID: announcementSessionID,
                ownsAnnouncements: ownsAnnouncements,
                task: task,
                isNew: false,
                onCoalesced: onCoalesced,
                onRegistered: onRegistered
            )
        case .new(let task, let cohort, let ownsAnnouncements):
            PreparedAttempt(
                cohort: cohort,
                announcementSessionID: announcementSessionID,
                ownsAnnouncements: ownsAnnouncements,
                task: task,
                isNew: true,
                onCoalesced: onCoalesced,
                onRegistered: onRegistered
            )
        }
    }

    private enum FetchRegistration {
        case existing(Task<RemoteMarkdownFetchOutcome?, Never>, Cohort, Bool)
        case new(Task<RemoteMarkdownFetchOutcome?, Never>, Cohort, Bool)
    }

    private func registerFetch(
        for key: Key,
        consumer: Cohort.Consumer,
        announcementSessionID: UUID?,
        admission: Admission?,
        operation: @escaping @Sendable () async -> RemoteMarkdownFetchOutcome?
    ) -> FetchRegistration {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlight[key],
            let ownsAnnouncements = existing.cohort.registerParticipant(
                consumer, sessionID: announcementSessionID, admission: admission
            )
        {
            return .existing(existing.task, existing.cohort, ownsAnnouncements)
        }
        // Chain after the previous fetch for this target and after the latest
        // prune for this directory. Both predecessors are captured under the
        // lock so registration order stays deterministic: a prune registered
        // later captures this fetch as its own predecessor instead.
        let scope = Self.fetchScope(
            cacheDirectoryPath: key.cacheDirectoryPath,
            targetKey: Self.targetKey(for: key)
        )
        let previousFetch = directoryTails[scope]
        let previousPrune = directoryTails[Self.pruneScope(cacheDirectoryPath: key.cacheDirectoryPath)]
        let id = UUID()
        let cohort = Cohort()
        let ownsAnnouncements = cohort.registerParticipant(consumer, sessionID: announcementSessionID, admission: admission) ?? false
        let task = Task<RemoteMarkdownFetchOutcome?, Never> {
            await previousPrune?.task.value
            await previousFetch?.task.value
            let result = await cohort.admit() ? await operation() : nil
            self.finishFetch(
                for: key,
                scope: scope,
                scopeID: id
            )
            return result
        }
        inFlight[key] = InFlightFetch(id: id, task: task, cohort: cohort)
        let tail = Task {
            _ = await task.value
        }
        directoryTails[scope] = DirectoryTail(id: id, task: tail)
        return .new(task, cohort, ownsAnnouncements)
    }

    private func finishFetch(for key: Key, scope: String, scopeID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if inFlight[key]?.id == scopeID { inFlight[key] = nil }
        if directoryTails[scope]?.id == scopeID {
            directoryTails[scope] = nil
        }
    }

    func schedulePrune(
        for cacheDirectoryPath: String,
        operation: @escaping @Sendable () async -> Void
    ) {
        let registration = registerPrune(for: cacheDirectoryPath, operation: operation)
        Task.detached(priority: .utility) {
            await registration.task.value
            self.finishDirectoryOperation(
                for: registration.path,
                id: registration.id
            )
        }
    }

    private func registerPrune(
        for cacheDirectoryPath: String,
        operation: @escaping @Sendable () async -> Void
    ) -> DirectoryRegistration {
        lock.lock()
        defer { lock.unlock() }
        // Wait for every tail in this directory: the prune scope plus all
        // per-target fetch scopes. A fetch registered later chains after this
        // prune instead, so the barrier holds in both directions.
        let scope = Self.pruneScope(cacheDirectoryPath: cacheDirectoryPath)
        let fetchPrefix = Self.fetchScopePrefix(cacheDirectoryPath: cacheDirectoryPath)
        let tails = directoryTails.filter {
            $0.key == scope || $0.key.hasPrefix(fetchPrefix)
        }.map { $0.value.task }
        let id = UUID()
        let task = Task.detached(priority: .utility) {
            for predecessor in tails {
                await predecessor.value
            }
            await operation()
        }
        let tail = Task {
            _ = await task.value
        }
        directoryTails[scope] = DirectoryTail(id: id, task: tail)
        return DirectoryRegistration(
            path: cacheDirectoryPath,
            id: id,
            task: task
        )
    }

    func prune(
        for cacheDirectoryPath: String,
        operation: @escaping @Sendable () async -> Void
    ) async {
        let registration = registerPrune(for: cacheDirectoryPath, operation: operation)
        await registration.task.value
        finishDirectoryOperation(for: registration.path, id: registration.id)
    }

    private func finishDirectoryOperation(for path: String, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        let scope = Self.pruneScope(cacheDirectoryPath: path)
        if directoryTails[scope]?.id == id {
            directoryTails[scope] = nil
        }
    }
}
