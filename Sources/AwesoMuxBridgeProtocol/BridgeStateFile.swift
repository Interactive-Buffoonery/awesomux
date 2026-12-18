import Foundation
import UnicodeHygiene

/// The `{proto, gen, socket, token}` bridge state file model:
///
/// ```json
/// {"proto":"awesomux-bridge-v1","gen":3,"socket":"/tmp/awesomux-bridge-9f3a1c…d2.sock","token":"4f3c…a19b"}
/// ```
///
/// The app atomically replaces the file on each attach. The helper keeps
/// no durable epoch cache, so each invocation must read and validate the
/// file again through `BridgeStateFileCustody` (INT-698).
public struct BridgeStateFile: Sendable, Equatable, Codable {
    /// Preserve unknown versions here. The helper checks protocol support
    /// separately, and the app validates the version offered in `hello`.
    public let proto: String
    public let gen: Int
    public let socket: String
    public let token: String

    public init(proto: String, gen: Int, socket: String, token: String) {
        self.proto = proto
        self.gen = gen
        self.socket = socket
        self.token = token
    }

    /// Enforce the custody read cap again on decode, including for bytes
    /// obtained without going through `BridgeStateFileCustody`.
    public static let maximumByteCount = 4096

    private static let decoder = JSONDecoder()

    /// Reject malformed or oversized data and require an absolute socket
    /// path. Helpers never expand `~` or assume a working directory.
    /// An embedded NUL would make `connect(2)` see only a prefix of the
    /// validated path, so reject unsafe scalars before trusting it.
    public static func parse(data: Data) -> BridgeStateFile? {
        guard data.count <= maximumByteCount,
            let decoded = try? decoder.decode(BridgeStateFile.self, from: data),
            decoded.socket.hasPrefix("/"),
            !UnicodeHygiene.containsUnsafePathScalars(decoded.socket)
        else {
            return nil
        }
        return decoded
    }
}
