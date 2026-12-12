import AwesoMuxLocalAPI
import Foundation
import SecureFileIO
import Security

package struct LocalAPIAgentToken: Codable {
    let connectionID: UUID
    let credential: Data

    package static func generate() throws -> Data {
        var bytes = Data(count: LocalAPICredential.byteCount)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else { throw LocalAPIAccessFailure.credentialGenerationFailed }
        return bytes
    }

    package static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 80, name == name.trimmingCharacters(in: .whitespaces),
            !name.hasPrefix(".")
        else { return false }
        return name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [32, 45, 46, 95].contains($0)
        }
    }

    static func url(in directory: URL, name: String) -> URL {
        directory.appending(path: name + ".token")
    }

    package static func load(name: String, supportDirectory: URL) throws -> (connectionID: UUID, credential: String) {
        guard isValidName(name) else { throw LocalAPIError.invalidRequest }
        let url = Self.url(in: supportDirectory.appending(path: "agents", directoryHint: .isDirectory), name: name)
        let handle = try SecureFileReader.open(at: url, symlinkPolicy: .rejectFinalComponent)
        guard handle.permissions == 0o600 else { throw LocalAPIError.credentialUnavailable }
        let token = try JSONDecoder().decode(Self.self, from: handle.read(maximumBytes: 256))
        guard let credential = LocalAPICredential.encode(token.credential) else { throw LocalAPIError.credentialUnavailable }
        return (token.connectionID, credential)
    }
}
