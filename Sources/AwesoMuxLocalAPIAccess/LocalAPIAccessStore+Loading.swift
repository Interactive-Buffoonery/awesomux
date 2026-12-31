import AwesoMuxConfig
import AwesoMuxLocalAPI
import CryptoKit
import CoreFoundation
import Darwin
import Foundation
import Observation
import SecureFileIO

extension LocalAPIAccessStore {
    static let maximumStateBytes = 256 * 1024

    static func loadState(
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
            var object = try JSONSerialization.jsonObject(with: contents.data) as? [String: Any],
            object["profile"] as? String == expectedProfile
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        if let version = object["schemaVersion"] as? NSNumber,
            CFGetTypeID(version) != CFBooleanGetTypeID(), version == NSNumber(value: 1)
        {
            needsMigration = true
            return nil
        }
        guard Set(object.keys) == Set(["schemaVersion", "profile", "installationID", "globallyEnabled", "globalRevision", "connections"]),
            let connections = object["connections"] as? [[String: Any]]
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        // Schema 2 stored iPhone pairings alongside agent grants. Discard the
        // retired rows before decoding and validate every remaining grant.
        let agents = connections.filter { ($0["kind"] as? String) != "companion" }
        guard
            agents.allSatisfy({
                Set($0.keys).isSubset(of: ["id", "label", "createdAt", "credentialVerifier", "revision", "statusScope", "level", "kind"])
                    && scopeShapeIsValid($0["statusScope"])
            })
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        object["connections"] = agents
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(LocalAPIAccessState.self, from: JSONSerialization.data(withJSONObject: object))
        guard decoded.schemaVersion == LocalAPIAccessState.schemaVersion,
            decoded.profile == expectedProfile,
            Set(decoded.connections.map(\.id)).count == decoded.connections.count,
            Set(decoded.connections.map { $0.label.lowercased() }).count == decoded.connections.count,
            decoded.connections.allSatisfy({ connection in
                connection.credentialVerifier.count == SHA256.byteCount && LocalAPIAgentToken.isValidName(connection.label)
            })
        else { throw LocalAPIAccessFailure.preservedInvalidState }
        return decoded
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

    static func acquireAuthorityLock(in directoryURL: URL) -> Int32? {
        let lockURL = directoryURL.appending(path: "authority.lock")
        let fileDescriptor = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileDescriptor >= 0 else { return nil }
        var status = stat()
        guard fstat(fileDescriptor, &status) == 0,
            status.st_uid == geteuid(),
            status.st_mode & S_IFMT == S_IFREG,
            status.st_mode & 0o777 == 0o600,
            status.st_nlink == 1,
            flock(fileDescriptor, LOCK_EX | LOCK_NB) == 0
        else {
            close(fileDescriptor)
            return nil
        }
        return fileDescriptor
    }
}
