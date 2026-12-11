import AwesoMuxCompanionProtocol
import Foundation

public enum LocalAPIAccessLevel: String, Codable, CaseIterable, Sendable {
    case observe
    case control
}

public enum LocalAPITargetScope: Codable, Equatable, Hashable, Sendable {
    case allWorkspaces
    case workspace(UUID)

    public func allows(workspaceID: UUID?) -> Bool {
        self == .allWorkspaces || workspaceID.map { self == .workspace($0) } == true
    }
}

public struct LocalAPIAuthorizationLease: Equatable, Sendable {
    public let connectionID: UUID
    public let globalRevision: UUID
    public let connectionRevision: UUID
    public let statusScope: LocalAPITargetScope
    public let level: LocalAPIAccessLevel
    public let companionAlertPreferences: CompanionAlertPreferences?
    public let paneRenameScope: LocalAPITargetScope?
    public let decisionsAllowed: Bool
    public let terminalPreviewAllowed: Bool

    public init(
        connectionID: UUID,
        globalRevision: UUID,
        connectionRevision: UUID,
        statusScope: LocalAPITargetScope,
        level: LocalAPIAccessLevel = .observe,
        paneRenameScope: LocalAPITargetScope? = nil,
        terminalPreviewAllowed: Bool = false,
        companionAlertPreferences: CompanionAlertPreferences? = nil,
        decisionsAllowed: Bool = false
    ) {
        self.connectionID = connectionID
        self.globalRevision = globalRevision
        self.connectionRevision = connectionRevision
        self.statusScope = statusScope
        self.level = level
        self.paneRenameScope = paneRenameScope
        self.terminalPreviewAllowed = terminalPreviewAllowed
        self.companionAlertPreferences = companionAlertPreferences
        self.decisionsAllowed = decisionsAllowed
    }
}

public struct LocalAPIAuthorizationProvider: Sendable {
    public typealias Authorize =
        @Sendable (
            _ request: LocalAPIRequest,
            _ expectedLease: LocalAPIAuthorizationLease?
        ) -> Result<LocalAPIAuthorizationLease, LocalAPIError>
    public typealias Commit =
        @Sendable (
            _ request: LocalAPIRequest,
            _ lease: LocalAPIAuthorizationLease,
            _ body: @Sendable () throws -> Int
        ) throws -> Int

    private let authorizeRequest: Authorize
    private let commitResponse: Commit

    public init(authorize: @escaping Authorize, commit: @escaping Commit) {
        authorizeRequest = authorize
        commitResponse = commit
    }

    public func authorize(
        _ request: LocalAPIRequest,
        matching expectedLease: LocalAPIAuthorizationLease? = nil
    ) -> Result<LocalAPIAuthorizationLease, LocalAPIError> {
        authorizeRequest(request, expectedLease)
    }

    /// Use the lease returned by authorization for this unchanged request.
    /// The write path rechecks policy without repeating credential authentication.
    public func commit(
        _ request: LocalAPIRequest,
        lease: LocalAPIAuthorizationLease,
        body: @Sendable () throws -> Int
    ) throws -> Int {
        try commitResponse(request, lease, body)
    }

    public static let disabled = LocalAPIAuthorizationProvider(
        authorize: { _, _ in .failure(.accessDisabled) },
        commit: { _, _, _ in throw LocalAPIError.accessDisabled }
    )

    public static func unrestricted(scope: LocalAPITargetScope) -> LocalAPIAuthorizationProvider {
        let lease = LocalAPIAuthorizationLease(
            connectionID: UUID(),
            globalRevision: UUID(),
            connectionRevision: UUID(),
            statusScope: scope
        )
        return LocalAPIAuthorizationProvider(
            authorize: { _, expected in
                guard expected == nil || expected == lease else { return .failure(.permissionDenied) }
                return .success(lease)
            },
            commit: { _, expected, body in
                guard expected == lease else { throw LocalAPIError.permissionDenied }
                return try body()
            }
        )
    }
}

public enum LocalAPICredential {
    public static let byteCount = 32

    public static func encode(_ data: Data) -> String? {
        guard data.count == byteCount else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ value: String) -> Data? {
        guard value.utf8.count == 43,
            value.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            })
        else { return nil }
        let base64 =
            value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: base64), encode(data) == value else { return nil }
        return data
    }
}
