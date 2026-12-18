import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Per-attach identity for `awesomux-bridge-v1`. The local path comes
/// from binding the listener in `BridgeConnectionActor`.
struct BridgeChannel: Sendable, Equatable {
    let token: String
    let gen: Int
    let localSocketPath: String
    let remoteSocketPath: String
    let stateFilePath: String
    let session: TerminalSessionID

    /// Keep remote socket names within the same macOS `sockaddr_un.sun_path`
    /// budget as the ControlMaster socket.
    static let sockaddrUnPathLimit = AmxBackend.sockaddrUnPathLimit

    /// Mint a fresh random token and unpredictable remote socket path.
    /// The caller captures `$HOME` over the exec channel and supplies the
    /// local socket path once the listener has bound with this token.
    ///
    /// `previousGeneration` has no default on purpose: `gen`'s whole job is
    /// same-epoch concurrent-write detection, and a defaulted `0` would let
    /// a careless second call site silently re-mint gen 1 forever. The
    /// serialized attach owner threads the last published value; `0` is
    /// only ever passed explicitly, for a genuinely fresh epoch.
    ///
    /// Helpers never expand `~`, so the captured home must be absolute. The
    /// scalar-safety fence matches the one `BridgeStateFile.parse` applies
    /// to its `socket` field: `remoteHome` is host-supplied text (a live
    /// `$HOME` capture), and an embedded bidi/zero-width scalar would make
    /// the path this process displays differ from the one it uses.
    static func mint(
        session: TerminalSessionID,
        previousGeneration: Int,
        localSocketPath: String,
        remoteHome: String
    ) -> BridgeChannel? {
        guard remoteHome.hasPrefix("/"),
              !remoteHome.contains("\0"),
              !MarkdownLinkIntercept.containsUnsafePathScalars(remoteHome)
        else {
            return nil
        }
        // Trailing-slash normalization so `/home/ed/` (or `/` itself, the
        // root-home edge) can't bake a `//` into the state file path — the
        // shell would still resolve it, but this exact string is what gets
        // injected as AWESOMUX_BRIDGE_STATE and compared byte-for-byte.
        var home = remoteHome
        while home.hasSuffix("/") {
            home.removeLast()
        }

        // 16 bytes = two random UInt64 values → 32 hex chars, mirroring
        // `AmxBackend.makeStatusChannel`'s forgery token exactly.
        var rng = SystemRandomNumberGenerator()
        let tokenHi = UInt64.random(in: .min ... .max, using: &rng)
        let tokenLo = UInt64.random(in: .min ... .max, using: &rng)
        let token = String(format: "%016llx%016llx", tokenHi, tokenLo)

        let socketSuffix = String(format: "%016llx", UInt64.random(in: .min ... .max, using: &rng))
        let remoteSocketPath = "/tmp/awesomux-bridge-\(socketSuffix).sock"
        assert(
            remoteSocketPath.utf8.count < sockaddrUnPathLimit,
            "bridge remote socket path exceeds the sockaddr_un budget"
        )

        let stateFilePath = home + "/.awesomux/bridge/\(session.rawValue).json"

        return BridgeChannel(
            token: token,
            gen: previousGeneration + 1,
            localSocketPath: localSocketPath,
            remoteSocketPath: remoteSocketPath,
            stateFilePath: stateFilePath,
            session: session
        )
    }
}
