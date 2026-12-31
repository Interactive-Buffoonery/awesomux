import AwesoMuxConfig
import AwesoMuxLocalAPI
import CryptoKit
import CoreFoundation
import Darwin
import Foundation
import Observation
import SecureFileIO

@MainActor
@Observable
public final class LocalAPIAccessStore {
    public private(set) var state: LocalAPIAccessState
    public private(set) var loadFailure: LocalAPIAccessFailure?
    public private(set) var persistenceFailureMessage: String?
    public private(set) var ownsAuthority = false
    public let runtimeAuthority: LocalAPIRuntimeAuthority

    @ObservationIgnored private var pendingGrantChanges: Set<UUID> = []
    @ObservationIgnored private let agentsDirectory: URL
    @ObservationIgnored private let directoryURL: URL
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var authorityLockFD: Int32 = -1
    @ObservationIgnored private var configureOutsideAppAccess: (Bool) throws -> Void = { _ in }
    @ObservationIgnored private var invalidateRequests: @Sendable (UUID?) -> Void = { _ in }

    public init(
        profile: String,
        supportDirectoryURL: URL,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        agentsDirectory = supportDirectoryURL.appending(path: "agents", directoryHint: .isDirectory)
        directoryURL = supportDirectoryURL.appending(path: "LocalAPI", directoryHint: .isDirectory)
        fileURL = directoryURL.appending(path: "access.json")
        let empty = LocalAPIAccessState(profile: profile)

        guard LocalAPIProfile.isValid(profile),
            let directory = fileManager.validatedOwnerOnlyDirectory(at: directoryURL, createIfMissing: true),
            let lockFD = Self.acquireAuthorityLock(in: directory)
        else {
            state = empty
            loadFailure = .authorityUnavailable
            runtimeAuthority = LocalAPIRuntimeAuthority(state: empty)
            return
        }

        authorityLockFD = lockFD
        ownsAuthority = true
        let loadedState: LocalAPIAccessState
        var needsMigration = false
        do {
            loadedState =
                try Self.loadState(at: fileURL, expectedProfile: profile, fileManager: fileManager, needsMigration: &needsMigration)
                ?? empty
        } catch {
            loadedState = empty
            loadFailure = .preservedInvalidState
        }
        state = loadedState
        runtimeAuthority = LocalAPIRuntimeAuthority(state: loadedState)
        if needsMigration {
            do {
                try retryPersistence()
            } catch {
                persistenceFailureMessage = String(
                    localized: "Access is disabled for this run, but the change could not be saved. Retry before restarting awesoMux.",
                    comment: "Warning when the app disables agent access but cannot save that change to disk."
                )
            }
        }
    }

    deinit {
        if authorityLockFD >= 0 { close(authorityLockFD) }
    }

    public func setGlobalAccessHandler(_ handler: @escaping (Bool) throws -> Void) {
        configureOutsideAppAccess = handler
    }

    public func setInvalidationHandler(_ handler: @escaping @Sendable (UUID?) -> Void) {
        invalidateRequests = handler
    }

    public func relinquishAuthority() {
        guard ownsAuthority else { return }
        ownsAuthority = false
        var denied = state
        denied.globallyEnabled = false
        denied.globalRevision = UUID()
        runtimeAuthority.replace(with: denied)
        invalidateRequests(nil)
        try? configureOutsideAppAccess(false)
        if authorityLockFD >= 0 {
            close(authorityLockFD)
            authorityLockFD = -1
        }
        loadFailure = .authorityUnavailable
    }

    @discardableResult
    public func registerAgent(
        name: String, level: LocalAPIAccessLevel = .observe, scope: LocalAPITargetScope
    ) throws -> LocalAPIConnectionGrant {
        try requireWritableAuthority()
        guard LocalAPIAgentToken.isValidName(name) else { throw LocalAPIAccessFailure.invalidLabel }
        guard
            !state.connections.contains(where: {
                $0.label.caseInsensitiveCompare(name) == .orderedSame
            })
        else { throw LocalAPIAccessFailure.duplicateName }
        guard fileManager.validatedOwnerOnlyDirectory(at: agentsDirectory, createIfMissing: true) != nil else {
            throw LocalAPIAccessFailure.persistenceFailed
        }

        let token = LocalAPIAgentToken(connectionID: UUID(), credential: try LocalAPIAgentToken.generate())
        let connection = LocalAPIConnectionGrant(
            id: token.connectionID,
            label: name,
            createdAt: Date(),
            credentialVerifier: LocalAPIRuntimeAuthority.verifier(
                credential: token.credential, profile: state.profile,
                installationID: state.installationID, connectionID: token.connectionID
            ),
            revision: UUID(),
            statusScope: scope,
            level: level
        )
        var candidate = state
        candidate.connections.append(connection)
        let tokenURL = LocalAPIAgentToken.url(in: agentsDirectory, name: name)
        let directorySynced: Bool
        do {
            try fileManager.writeOwnerOnlyFile(at: tokenURL, contents: JSONEncoder().encode(token))
            do {
                directorySynced = try persist(candidate)
            } catch {
                try? fileManager.removeItem(at: tokenURL)
                throw error
            }
        } catch {
            throw LocalAPIAccessFailure.persistenceFailed
        }
        publish(candidate)
        recordDurabilityWarningIfNeeded(directorySynced)
        return connection
    }

    public func setGloballyEnabled(_ enabled: Bool) throws {
        try requireWritableAuthority()
        guard state.globallyEnabled != enabled else { return }
        var candidate = state
        candidate.globallyEnabled = enabled
        candidate.globalRevision = UUID()
        if enabled {
            try configureOutsideAppAccess(true)
            do {
                let directorySynced = try persist(candidate)
                publish(candidate)
                recordDurabilityWarningIfNeeded(directorySynced)
            } catch {
                try? configureOutsideAppAccess(false)
                throw error
            }
        } else {
            state = candidate
            persistenceFailureMessage = nil
            replaceRuntime(with: candidate, invalidating: .all)
            try configureOutsideAppAccess(false)
            do {
                let directorySynced = try persist(candidate)
                runtimeAuthority.replace(with: candidate)
                recordDurabilityWarningIfNeeded(directorySynced)
            } catch {
                persistenceFailureMessage =
                    String(
                        localized: "Access is disabled for this run, but the change could not be saved. Retry before restarting awesoMux.",
                        comment: "Warning when the app disables agent access but cannot save that change to disk."
                    )
                throw error
            }
        }
    }

    public func updateAgentGrant(
        connectionID: UUID, level: LocalAPIAccessLevel, scope: LocalAPITargetScope
    ) throws {
        try updateConnection(connectionID: connectionID) {
            $0.level = level
            $0.statusScope = scope
        }
    }

    private func updateConnection(
        connectionID: UUID,
        change: (inout LocalAPIConnectionGrant) -> Void
    ) throws {
        try requireWritableAuthority()
        guard let index = state.connections.firstIndex(where: { $0.id == connectionID }) else {
            throw LocalAPIAccessFailure.connectionNotFound
        }
        var candidate = state
        change(&candidate.connections[index])
        guard candidate.connections[index] != state.connections[index] || persistenceFailureMessage != nil else { return }
        candidate.connections[index].revision = UUID()

        pendingGrantChanges.insert(connectionID)
        state = candidate
        persistenceFailureMessage = nil
        replaceRuntime(with: candidate, invalidating: .connection(connectionID))
        do {
            let directorySynced = try persist(candidate)
            runtimeAuthority.replace(with: candidate)
            recordDurabilityWarningIfNeeded(directorySynced)
        } catch {
            persistenceFailureMessage =
                String(
                    localized:
                        "This connection is denied for this run, but the permission change could not be saved. Retry before restarting awesoMux."
                )
            throw error
        }
    }

    public func revoke(connectionID: UUID) throws {
        try requireWritableAuthority()
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else {
            throw LocalAPIAccessFailure.connectionNotFound
        }
        var candidate = state
        candidate.connections.removeAll { $0.id == connectionID }
        state = candidate
        persistenceFailureMessage = nil
        replaceRuntime(with: candidate, invalidating: .connection(connectionID))
        let url = LocalAPIAgentToken.url(in: agentsDirectory, name: connection.label)
        try? fileManager.removeItem(at: url)
        do {
            let directorySynced = try persist(candidate)
            runtimeAuthority.replace(with: candidate)
            recordDurabilityWarningIfNeeded(directorySynced)
        } catch {
            persistenceFailureMessage =
                String(
                    localized:
                        "This connection is denied for this run, but revocation could not be saved. Retry before restarting awesoMux."
                )
            throw error
        }
    }

    public func retryPersistence() throws {
        try requireWritableAuthority()
        let directorySynced = try persist(state)
        runtimeAuthority.replace(with: state)
        persistenceFailureMessage = nil
        recordDurabilityWarningIfNeeded(directorySynced)
    }

}

extension LocalAPIAccessStore {
    private enum Invalidation {
        case all
        case connection(UUID)
    }

    private func publish(_ candidate: LocalAPIAccessState) {
        state = candidate
        persistenceFailureMessage = nil
        runtimeAuthority.replace(with: candidate)
    }

    private func replaceRuntime(with candidate: LocalAPIAccessState, invalidating: Invalidation) {
        var authorized = candidate
        authorized.connections.removeAll { pendingGrantChanges.contains($0.id) }
        runtimeAuthority.replace(with: authorized)
        switch invalidating {
        case .all:
            invalidateRequests(nil)
        case .connection(let connectionID):
            invalidateRequests(connectionID)
        }
    }

    private func requireWritableAuthority() throws {
        guard ownsAuthority else { throw LocalAPIAccessFailure.authorityUnavailable }
        guard loadFailure == nil else { throw LocalAPIAccessFailure.preservedInvalidState }
    }

    private func recordDurabilityWarningIfNeeded(_ directorySynced: Bool) {
        guard !directorySynced else { return }
        persistenceFailureMessage =
            String(
                localized:
                    "Access changes are active and saved, but awesoMux could not confirm directory durability. Retry Save before restarting."
            )
    }

    private func persist(_ candidate: LocalAPIAccessState) throws -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(candidate)
            guard data.count <= Self.maximumStateBytes else { throw LocalAPIAccessFailure.persistenceFailed }
            let directoryFD = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directoryFD >= 0 else { throw LocalAPIAccessFailure.persistenceFailed }
            defer { close(directoryFD) }
            try fileManager.writeOwnerOnlyFile(at: fileURL, contents: data)
            pendingGrantChanges.removeAll()
            return fsync(directoryFD) == 0
        } catch let error as LocalAPIAccessFailure {
            throw error
        } catch {
            throw LocalAPIAccessFailure.persistenceFailed
        }
    }
}
