import AwesoMuxConfig
import AwesoMuxLocalAPI
import CryptoKit
import CoreFoundation
import Darwin
import Foundation
import Observation
import SecureFileIO

public struct LocalAPIConnectionGrant: Codable, Equatable, Identifiable, Sendable {
    private enum Kind: String, Codable, Sendable {
        case outsideApp
    }

    private var kind = Kind.outsideApp
    public let id: UUID
    public var label: String
    public let createdAt: Date
    public var credentialVerifier: Data
    public var revision: UUID
    public var statusScope: LocalAPITargetScope
    public var level: LocalAPIAccessLevel

    public init(
        id: UUID,
        label: String,
        createdAt: Date,
        credentialVerifier: Data,
        revision: UUID,
        statusScope: LocalAPITargetScope,
        level: LocalAPIAccessLevel = .observe
    ) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.credentialVerifier = credentialVerifier
        self.revision = revision
        self.statusScope = statusScope
        self.level = level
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
            let connection = state.connections.first(where: { $0.id == connectionID })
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
