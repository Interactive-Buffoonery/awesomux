import AwesoMuxCompanionProtocol
import AwesoMuxConfig
import AwesoMuxLocalAPI
import CryptoKit
import CoreFoundation
import Darwin
import Foundation
import Observation
import SecureFileIO
import UnicodeHygiene

public enum LocalAPIConnectionKind: String, Codable, Sendable {
    case outsideApp
    case companion
}

public enum LocalAPICompanionTransport: String, Codable, CaseIterable, Sendable {
    case lan
    case tailscale
}

public struct LocalAPICompanionMetadata: Codable, Equatable, Sendable {
    public let certificateFingerprint: Data
    public let transport: LocalAPICompanionTransport
    public let pairedAt: Date
    public let port: UInt16
    public var paneRenameScope: LocalAPITargetScope?
    public var decisionsAllowed: Bool
    public let pairingVersion: Int?
    public var alertPreferences: CompanionAlertPreferences?

    public func allows(_ transport: LocalAPICompanionTransport) -> Bool {
        pairingVersion == 2 || self.transport == transport
    }
    public var terminalPreviewAllowed: Bool

    public init(
        certificateFingerprint: Data,
        transport: LocalAPICompanionTransport,
        pairedAt: Date,
        port: UInt16,
        paneRenameScope: LocalAPITargetScope? = nil,
        pairingVersion: Int? = nil,
        terminalPreviewAllowed: Bool = false,
        alertPreferences: CompanionAlertPreferences? = nil,
        decisionsAllowed: Bool = false
    ) {
        self.certificateFingerprint = certificateFingerprint
        self.transport = transport
        self.pairedAt = pairedAt
        self.port = port
        self.paneRenameScope = paneRenameScope
        self.decisionsAllowed = decisionsAllowed
        self.pairingVersion = pairingVersion
        self.terminalPreviewAllowed = terminalPreviewAllowed
        self.alertPreferences = alertPreferences
    }

    private enum CodingKeys: String, CodingKey {
        case certificateFingerprint, transport, pairedAt, port, paneRenameScope, pairingVersion, terminalPreviewAllowed, alertPreferences,
            decisionsAllowed
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case decideWorkspaceIDs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        certificateFingerprint = try values.decode(Data.self, forKey: .certificateFingerprint)
        transport = try values.decode(LocalAPICompanionTransport.self, forKey: .transport)
        pairedAt = try values.decode(Date.self, forKey: .pairedAt)
        port = try values.decode(UInt16.self, forKey: .port)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let decideWorkspaceIDs = try legacy.decodeIfPresent([UUID].self, forKey: .decideWorkspaceIDs)
        decisionsAllowed = try values.decodeIfPresent(Bool.self, forKey: .decisionsAllowed) ?? !(decideWorkspaceIDs ?? []).isEmpty
        paneRenameScope = try values.decodeIfPresent(LocalAPITargetScope.self, forKey: .paneRenameScope)
        pairingVersion = try values.decodeIfPresent(Int.self, forKey: .pairingVersion)
        terminalPreviewAllowed = try values.decodeIfPresent(Bool.self, forKey: .terminalPreviewAllowed) ?? false
        alertPreferences = try values.decodeIfPresent(CompanionAlertPreferences.self, forKey: .alertPreferences)
    }
}

public struct LocalAPIConnectionGrant: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var label: String
    public let createdAt: Date
    public var credentialVerifier: Data
    public var revision: UUID
    public var statusScope: LocalAPITargetScope
    public var level: LocalAPIAccessLevel
    public var kind: LocalAPIConnectionKind
    public var companion: LocalAPICompanionMetadata?

    public init(
        id: UUID,
        label: String,
        createdAt: Date,
        credentialVerifier: Data,
        revision: UUID,
        statusScope: LocalAPITargetScope,
        level: LocalAPIAccessLevel = .observe,
        kind: LocalAPIConnectionKind = .outsideApp,
        companion: LocalAPICompanionMetadata? = nil
    ) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.credentialVerifier = credentialVerifier
        self.revision = revision
        self.statusScope = statusScope
        self.level = level
        self.kind = kind
        self.companion = companion
    }
}

public struct LocalAPIAccessState: Codable, Equatable, Sendable {
    public static let schemaVersion = 2

    public let schemaVersion: Int
    public let profile: String
    public let installationID: UUID
    public var globallyEnabled: Bool
    public var globalRevision: UUID
    public var connections: [LocalAPIConnectionGrant]

    public init(profile: String) {
        schemaVersion = Self.schemaVersion
        self.profile = profile
        installationID = UUID()
        globallyEnabled = false
        globalRevision = UUID()
        connections = []
    }
}

public enum LocalAPIAccessFailure: Error, Equatable, Sendable {
    case authorityUnavailable
    case preservedInvalidState
    case invalidLabel
    case duplicateName
    case invalidScope
    case connectionNotFound
    case persistenceFailed
    case credentialGenerationFailed
}

public final class LocalAPIRuntimeAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var state: LocalAPIAccessState

    public init(state: LocalAPIAccessState) {
        self.state = state
    }

    public var provider: LocalAPIAuthorizationProvider {
        LocalAPIAuthorizationProvider(
            authorize: { [weak self] request, expected in
                guard let self else { return .failure(.accessDisabled) }
                return self.lock.withLock { self.authorize(request, matching: expected) }
            },
            commit: { [weak self] request, lease, body in
                guard let self else { throw LocalAPIError.accessDisabled }
                return try self.lock.withLock {
                    guard self.state.globallyEnabled else { throw LocalAPIError.accessDisabled }
                    guard request.profile == self.state.profile,
                        request.connectionID == lease.connectionID,
                        self.state.globalRevision == lease.globalRevision,
                        let connection = self.state.connections.first(where: { $0.id == lease.connectionID }),
                        connection.kind == .outsideApp,
                        connection.revision == lease.connectionRevision,
                        connection.statusScope == lease.statusScope,
                        connection.level == lease.level
                    else { throw LocalAPIError.permissionDenied }
                    // The server retains this lease from credential authorization.
                    // Every policy change invalidates its revisions before another write.
                    return try body()
                }
            }
        )
    }

    public func replace(with state: LocalAPIAccessState) {
        lock.withLock { self.state = state }
    }

    public func authorizeCompanion(
        connectionID: UUID,
        certificateFingerprint: Data,
        operation: LocalAPIOperation,
        watchingTerminal: Bool = false,
        matching expected: LocalAPIAuthorizationLease? = nil
    ) -> Result<LocalAPIAuthorizationLease, LocalAPIError> {
        lock.withLock {
            guard !watchingTerminal || state.globallyEnabled else { return .failure(.accessDisabled) }
            guard operation == .connectionStatus || operation == .listAgents || operation == .attentionEvents,
                let connection = state.connections.first(where: { $0.id == connectionID }),
                connection.kind == .companion,
                let metadata = connection.companion,
                constantTimeEqual(certificateFingerprint, metadata.certificateFingerprint)
            else { return .failure(.permissionDenied) }
            let lease = LocalAPIAuthorizationLease(
                connectionID: connection.id,
                globalRevision: watchingTerminal ? state.globalRevision : connection.revision,
                connectionRevision: connection.revision,
                statusScope: connection.statusScope,
                level: connection.level,
                paneRenameScope: metadata.paneRenameScope,
                terminalPreviewAllowed: metadata.terminalPreviewAllowed,
                companionAlertPreferences: metadata.alertPreferences ?? CompanionAlertPreferences(),
                decisionsAllowed: metadata.decisionsAllowed
            )
            guard expected == nil || expected == lease else { return .failure(.permissionDenied) }
            return .success(lease)
        }
    }

    public func commitCompanion(
        connectionID: UUID,
        certificateFingerprint: Data,
        lease: LocalAPIAuthorizationLease,
        body: @Sendable () throws -> Int
    ) throws -> Int {
        try lock.withLock {
            guard connectionID == lease.connectionID,
                let connection = state.connections.first(where: { $0.id == connectionID }),
                connection.kind == .companion,
                connection.revision == lease.connectionRevision,
                connection.statusScope == lease.statusScope,
                let metadata = connection.companion,
                metadata.decisionsAllowed == lease.decisionsAllowed,
                metadata.paneRenameScope == lease.paneRenameScope,
                metadata.terminalPreviewAllowed == lease.terminalPreviewAllowed,
                connection.level == lease.level,
                (metadata.alertPreferences ?? CompanionAlertPreferences()) == lease.companionAlertPreferences,
                constantTimeEqual(certificateFingerprint, metadata.certificateFingerprint)
            else { throw LocalAPIError.permissionDenied }
            return try body()
        }
    }

    /// Hold the authority lock across the synchronous native mutation so a
    /// concurrent policy replacement cannot race the final lease check.
    public func performCompanionPaneRename(
        certificateFingerprint: Data,
        lease: LocalAPIAuthorizationLease,
        body: () throws -> Void
    ) throws {
        try lock.withLock {
            guard let connection = state.connections.first(where: { $0.id == lease.connectionID }),
                connection.kind == .companion,
                connection.revision == lease.connectionRevision,
                lease.globalRevision == connection.revision,
                connection.statusScope == lease.statusScope,
                let metadata = connection.companion,
                metadata.paneRenameScope == .allWorkspaces,
                metadata.paneRenameScope == lease.paneRenameScope,
                constantTimeEqual(certificateFingerprint, metadata.certificateFingerprint)
            else { throw LocalAPIError.permissionDenied }
            try body()
        }
    }

    /// A new workspace requires an all-workspaces Control grant.
    public func performCompanionTerminalOperation<Result>(
        workspaceID: UUID?, requiresInput: Bool,
        certificateFingerprint: Data, lease: LocalAPIAuthorizationLease,
        body: () throws -> Result
    ) throws -> Result {
        try lock.withLock {
            guard let connection = state.connections.first(where: { $0.id == lease.connectionID }),
                connection.kind == .companion, connection.revision == lease.connectionRevision,
                requiresInput
                    ? lease.globalRevision == connection.revision
                    : state.globallyEnabled && lease.globalRevision == state.globalRevision,
                connection.statusScope == lease.statusScope, connection.level == lease.level,
                lease.statusScope.allows(workspaceID: workspaceID),
                !requiresInput || lease.level == .control,
                let metadata = connection.companion,
                constantTimeEqual(certificateFingerprint, metadata.certificateFingerprint)
            else { throw LocalAPIError.permissionDenied }
            return try body()
        }
    }

    /// Hold the revisioned device authority across the core commit and each
    /// actual hook write. Phone requests cannot change this Mac-owned grant.
    public func performCompanionDecision(
        certificateFingerprint: Data, lease: LocalAPIAuthorizationLease,
        body: () throws -> Void
    ) throws {
        try lock.withLock {
            guard let connection = state.connections.first(where: { $0.id == lease.connectionID }),
                connection.kind == .companion, connection.revision == lease.connectionRevision,
                lease.globalRevision == connection.revision,
                connection.statusScope == lease.statusScope,
                let metadata = connection.companion,
                metadata.decisionsAllowed, lease.decisionsAllowed,
                constantTimeEqual(certificateFingerprint, metadata.certificateFingerprint)
            else { throw LocalAPIError.permissionDenied }
            try body()
        }
    }

    public static func verifier(
        credential: Data,
        profile: String,
        installationID: UUID,
        connectionID: UUID
    ) -> Data {
        var input = Data("awesomux-local-api-credential-v1\u{0}".utf8)
        input.append(Data(profile.utf8))
        input.append(0)
        input.append(Data(installationID.uuidString.lowercased().utf8))
        input.append(0)
        input.append(Data(connectionID.uuidString.lowercased().utf8))
        input.append(0)
        input.append(credential)
        return Data(SHA256.hash(data: input))
    }

    private func authorize(
        _ request: LocalAPIRequest,
        matching expected: LocalAPIAuthorizationLease?
    ) -> Result<LocalAPIAuthorizationLease, LocalAPIError> {
        guard state.globallyEnabled else { return .failure(.accessDisabled) }
        guard request.profile == state.profile,
            let connectionID = request.connectionID,
            let encodedCredential = request.credential,
            let credential = LocalAPICredential.decode(encodedCredential),
            let connection = state.connections.first(where: { $0.id == connectionID }),
            connection.kind == .outsideApp
        else { return .failure(.permissionDenied) }

        let candidate = Self.verifier(
            credential: credential,
            profile: state.profile,
            installationID: state.installationID,
            connectionID: connectionID
        )
        guard constantTimeEqual(candidate, connection.credentialVerifier) else {
            return .failure(.permissionDenied)
        }

        let lease = LocalAPIAuthorizationLease(
            connectionID: connectionID,
            globalRevision: state.globalRevision,
            connectionRevision: connection.revision,
            statusScope: connection.statusScope,
            level: connection.level
        )
        guard expected == nil || expected == lease else { return .failure(.permissionDenied) }
        return .success(lease)
    }

    private func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

@MainActor
@Observable
public final class LocalAPIAccessStore {
    public private(set) var state: LocalAPIAccessState
    public private(set) var loadFailure: LocalAPIAccessFailure?
    public private(set) var persistenceFailureMessage: String?
    public private(set) var ownsAuthority = false
    public let runtimeAuthority: LocalAPIRuntimeAuthority

    @ObservationIgnored private var pendingGrantChanges: Set<UUID> = []
    @ObservationIgnored private var migrationPending = false
    @ObservationIgnored private let agentsDirectory: URL
    @ObservationIgnored private let directoryURL: URL
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var authorityLockFD: Int32 = -1
    @ObservationIgnored private var configureOutsideAppAccess: (Bool) throws -> Void = { _ in }
    @ObservationIgnored private var invalidateRequests: @Sendable (UUID?) -> Void = { _ in }
    @ObservationIgnored private var invalidateCompanionRequests: @Sendable (UUID?) -> Void = { _ in }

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
        runtimeAuthority = LocalAPIRuntimeAuthority(state: empty)
        do {
            if needsMigration {
                let directorySynced = try persist(loadedState)
                recordDurabilityWarningIfNeeded(directorySynced)
            }
            runtimeAuthority.replace(with: loadedState)
        } catch {
            migrationPending = true
            replaceRuntime(with: loadedState, invalidating: .none)
            persistenceFailureMessage = String(
                localized: "Companion access is paused because updated permissions could not be saved. Retry Save to restore access.",
                comment: "Recoverable warning when device-wide companion permission migration could not be saved.")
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

    public func setCompanionInvalidationHandler(_ handler: @escaping @Sendable (UUID?) -> Void) {
        invalidateCompanionRequests = handler
    }

    public func relinquishAuthority() {
        guard ownsAuthority else { return }
        ownsAuthority = false
        var denied = state
        denied.globallyEnabled = false
        denied.globalRevision = UUID()
        denied.connections.removeAll { $0.kind == .companion }
        runtimeAuthority.replace(with: denied)
        invalidateRequests(nil)
        try? configureOutsideAppAccess(false)
        invalidateCompanionRequests(nil)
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
                $0.kind == .outsideApp && $0.label.caseInsensitiveCompare(name) == .orderedSame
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

    @discardableResult
    public func registerCompanion(
        phoneName rawPhoneName: String,
        certificateFingerprint: Data,
        transport: LocalAPICompanionTransport,
        port: UInt16,
        pairingVersion: Int? = nil,
        pairedAt: Date = Date(),
        terminalPreviewAllowed: Bool = false
    ) throws -> LocalAPIConnectionGrant {
        try requireWritableAuthority()
        let phoneName = UnicodeHygiene.sanitize(rawPhoneName, maxLength: 80, stripInvisibleRoutingScalars: true)
        guard !phoneName.isEmpty else { throw LocalAPIAccessFailure.invalidLabel }
        guard port != 0, pairingVersion == nil || pairingVersion == 2 else { throw LocalAPIAccessFailure.persistenceFailed }
        guard state.connections.filter({ $0.kind == .companion }).allSatisfy({ $0.companion?.port == port }) else {
            throw LocalAPIAccessFailure.persistenceFailed
        }
        guard certificateFingerprint.count == SHA256.byteCount else { throw LocalAPIAccessFailure.persistenceFailed }
        let connection = LocalAPIConnectionGrant(
            id: UUID(),
            label: phoneName,
            createdAt: pairedAt,
            credentialVerifier: Data(),
            revision: UUID(),
            statusScope: .allWorkspaces,
            kind: .companion,
            companion: LocalAPICompanionMetadata(
                certificateFingerprint: certificateFingerprint,
                transport: transport,
                pairedAt: pairedAt,
                port: port,
                pairingVersion: pairingVersion,
                terminalPreviewAllowed: terminalPreviewAllowed
            )
        )
        var candidate = state
        let replaced = candidate.connections.first { $0.companion?.certificateFingerprint == certificateFingerprint }
        candidate.connections.removeAll { $0.companion?.certificateFingerprint == certificateFingerprint }
        candidate.connections.append(connection)
        candidate.connections.sort { $0.createdAt < $1.createdAt }
        let directorySynced = try persist(candidate)
        publish(candidate, invalidating: replaced.map { .connection($0.id) } ?? .none)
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
                        localized: "Access is disabled for this run, but the change could not be saved. Retry before restarting awesoMux."
                    )
                throw error
            }
        }
    }

    public func updateCompanionDecisionsAllowed(connectionID: UUID, allowed: Bool) throws {
        try updateCompanionPermission(connectionID: connectionID, keyPath: \.decisionsAllowed, value: allowed)
    }

    public func updateCompanionPaneRenameScope(connectionID: UUID, scope: LocalAPITargetScope?) throws {
        guard scope == nil || scope == .allWorkspaces else { throw LocalAPIAccessFailure.invalidScope }
        try updateCompanionPermission(connectionID: connectionID, keyPath: \.paneRenameScope, value: scope)
    }

    public func updateCompanionTerminalPreviewAllowed(connectionID: UUID, allowed: Bool) throws {
        try updateCompanionPermission(connectionID: connectionID, keyPath: \.terminalPreviewAllowed, value: allowed)
    }

    private func updateCompanionPermission<Value: Equatable>(
        connectionID: UUID, keyPath: WritableKeyPath<LocalAPICompanionMetadata, Value>, value: Value
    ) throws {
        try requireWritableAuthority()
        guard let connection = state.connections.first(where: { $0.id == connectionID }),
            connection.kind == .companion, let metadata = connection.companion
        else { throw LocalAPIAccessFailure.connectionNotFound }
        guard metadata[keyPath: keyPath] != value || persistenceFailureMessage != nil else { return }
        try updateConnection(connectionID: connectionID, kind: .companion) {
            $0.companion?[keyPath: keyPath] = value
        }
    }

    public func setCompanionTerminalPreviewAllowed(
        connectionID: UUID, allowed: Bool, certificateFingerprint: Data,
        expectedLease: LocalAPIAuthorizationLease
    ) throws -> LocalAPIAuthorizationLease {
        _ = try runtimeAuthority.authorizeCompanion(
            connectionID: connectionID, certificateFingerprint: certificateFingerprint,
            operation: .connectionStatus, matching: expectedLease
        ).get()
        try updateCompanionTerminalPreviewAllowed(connectionID: connectionID, allowed: allowed)
        return try runtimeAuthority.authorizeCompanion(
            connectionID: connectionID, certificateFingerprint: certificateFingerprint,
            operation: .connectionStatus
        ).get()
    }

    public func updateCompanionAlertPreferences(connectionID: UUID, preferences: CompanionAlertPreferences) throws {
        try requireWritableAuthority()
        guard let index = state.connections.firstIndex(where: { $0.id == connectionID }),
            state.connections[index].kind == .companion,
            let metadata = state.connections[index].companion
        else { throw LocalAPIAccessFailure.connectionNotFound }
        guard (metadata.alertPreferences ?? CompanionAlertPreferences()) != preferences else { return }
        var candidate = state
        candidate.connections[index].companion?.alertPreferences = preferences
        candidate.connections[index].revision = UUID()
        let directorySynced = try persist(candidate)
        publish(candidate, invalidating: .connection(connectionID))
        recordDurabilityWarningIfNeeded(directorySynced)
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
        kind: LocalAPIConnectionKind = .outsideApp,
        change: (inout LocalAPIConnectionGrant) -> Void
    ) throws {
        try requireWritableAuthority()
        guard let index = state.connections.firstIndex(where: { $0.id == connectionID }) else {
            throw LocalAPIAccessFailure.connectionNotFound
        }
        guard state.connections[index].kind == kind else {
            throw LocalAPIAccessFailure.invalidScope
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
        if connection.kind == .outsideApp {
            let url = LocalAPIAgentToken.url(in: agentsDirectory, name: connection.label)
            try? fileManager.removeItem(at: url)
        }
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

    private enum Invalidation {
        case none
        case all
        case connection(UUID)
    }

    private func publish(_ candidate: LocalAPIAccessState, invalidating: Invalidation = .none) {
        state = candidate
        persistenceFailureMessage = nil
        replaceRuntime(with: candidate, invalidating: invalidating)
    }

    private func replaceRuntime(with candidate: LocalAPIAccessState, invalidating: Invalidation) {
        var authorized = candidate
        authorized.connections.removeAll { pendingGrantChanges.contains($0.id) || (migrationPending && $0.kind == .companion) }
        runtimeAuthority.replace(with: authorized)
        switch invalidating {
        case .none:
            break
        case .all:
            invalidateRequests(nil)
            for connection in candidate.connections where connection.kind == .companion {
                invalidateCompanionRequests(connection.id)
            }
        case .connection(let connectionID):
            invalidateRequests(connectionID)
            invalidateCompanionRequests(connectionID)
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
            if migrationPending {
                migrationPending = false
                runtimeAuthority.replace(with: candidate)
            }
            return fsync(directoryFD) == 0
        } catch let error as LocalAPIAccessFailure {
            throw error
        } catch {
            throw LocalAPIAccessFailure.persistenceFailed
        }
    }

    private static let maximumStateBytes = 256 * 1024

    private static func loadState(
        at url: URL,
        expectedProfile: String,
        fileManager: FileManager,
        needsMigration: inout Bool
    ) throws -> LocalAPIAccessState? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let contents = try SecureFileReader.read(
            at: url,
            maximumBytes: maximumStateBytes,
            symlinkPolicy: .rejectFinalComponent
        )
        guard let mode = (try fileManager.attributesOfItem(atPath: url.path))[.posixPermissions] as? NSNumber,
            mode.intValue & 0o777 == 0o600,
            let object = try JSONSerialization.jsonObject(with: contents.data) as? [String: Any],
            object["profile"] as? String == expectedProfile
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        if let version = object["schemaVersion"] as? NSNumber,
            CFGetTypeID(version) != CFBooleanGetTypeID(), version == NSNumber(value: 1)
        {
            needsMigration = true
            return nil
        }
        guard strictShapeIsValid(object) else { throw LocalAPIAccessFailure.preservedInvalidState }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(LocalAPIAccessState.self, from: contents.data)
        guard decoded.schemaVersion == LocalAPIAccessState.schemaVersion,
            decoded.profile == expectedProfile,
            Set(decoded.connections.map(\.id)).count == decoded.connections.count,
            Set(decoded.connections.filter { $0.kind == .outsideApp }.map { $0.label.lowercased() }).count
                == decoded.connections.count(where: { $0.kind == .outsideApp }),
            decoded.connections.allSatisfy({ connection in
                ((connection.kind == .outsideApp
                    && connection.credentialVerifier.count == SHA256.byteCount
                    && connection.companion == nil
                    && LocalAPIAgentToken.isValidName(connection.label))
                    || (connection.kind == .companion
                        && connection.credentialVerifier.isEmpty
                        && connection.companion?.certificateFingerprint.count == SHA256.byteCount
                        && connection.companion?.port != 0))
                    && UnicodeHygiene.sanitize(
                        connection.label,
                        maxLength: 80,
                        stripInvisibleRoutingScalars: true
                    ) == connection.label
            })
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        let connections = object["connections"] as? [[String: Any]] ?? []
        needsMigration = connections.contains {
            guard let metadata = $0["companion"] as? [String: Any] else { return false }
            return metadata["decideWorkspaceIDs"] != nil || metadata["decisionsAllowed"] == nil
        }
        return decoded
    }

    private static func strictShapeIsValid(_ root: [String: Any]) -> Bool {
        guard Set(root.keys) == Set(["schemaVersion", "profile", "installationID", "globallyEnabled", "globalRevision", "connections"]),
            let connections = root["connections"] as? [[String: Any]],
            connections.allSatisfy({
                Set($0.keys).isSubset(
                    of: ["id", "label", "createdAt", "credentialVerifier", "revision", "statusScope", "level", "kind", "companion"]
                )
                    && scopeShapeIsValid($0["statusScope"])
                    && companionShapeIsValid($0["companion"])
            })
        else { return false }
        return true
    }

    private static func companionShapeIsValid(_ value: Any?) -> Bool {
        guard let value else { return true }
        guard let metadata = value as? [String: Any] else { return false }
        var keys = Set(metadata.keys)
        if let workspaces = metadata["decideWorkspaceIDs"] {
            guard let ids = workspaces as? [String],
                ids.allSatisfy({ UUID(uuidString: $0) != nil }), Set(ids.compactMap(UUID.init(uuidString:))).count == ids.count
            else { return false }
            keys.remove("decideWorkspaceIDs")
        }
        if let scope = metadata["paneRenameScope"] {
            guard scopeShapeIsValid(scope) else { return false }
            keys.remove("paneRenameScope")
        }
        for key in ["terminalPreviewAllowed", "decisionsAllowed"] {
            if let allowed = metadata[key] {
                guard let number = allowed as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
                keys.remove(key)
            }
        }
        if let preferences = metadata["alertPreferences"] {
            guard let object = preferences as? [String: Any], Set(object.keys) == ["categories"],
                let categories = object["categories"] as? [String],
                categories.allSatisfy({ CompanionAlertCategory(rawValue: $0) != nil })
            else { return false }
            keys.remove("alertPreferences")
        }
        let legacy: Set<String> = ["certificateFingerprint", "transport", "pairedAt", "port"]
        if keys == legacy { return true }
        return keys == legacy.union(["pairingVersion"]) && (metadata["pairingVersion"] as? Int) == 2
    }

    private static func scopeShapeIsValid(_ value: Any?) -> Bool {
        guard let scope = value as? [String: Any], scope.count == 1,
            let kind = scope.keys.first,
            let payload = scope[kind] as? [String: Any]
        else { return false }
        switch kind {
        case "allWorkspaces":
            return payload.isEmpty
        case "workspace":
            return Set(payload.keys) == ["_0"] && (payload["_0"] as? String).flatMap(UUID.init(uuidString:)) != nil
        default:
            return false
        }
    }

    private static func acquireAuthorityLock(in directoryURL: URL) -> Int32? {
        let lockURL = directoryURL.appending(path: "authority.lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var status = stat()
        guard fstat(fd, &status) == 0,
            status.st_uid == geteuid(),
            status.st_mode & S_IFMT == S_IFREG,
            status.st_mode & 0o777 == 0o600,
            status.st_nlink == 1,
            flock(fd, LOCK_EX | LOCK_NB) == 0
        else {
            close(fd)
            return nil
        }
        return fd
    }
}
