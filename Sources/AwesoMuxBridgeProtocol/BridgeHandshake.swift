import Foundation

/// Handshakes use a separate schema because they negotiate the protocol
/// before any versioned envelope can be sent. There is no `v` field, and
/// `hello-nack` needs neither token nor session: the app rejects unsupported
/// protocols before validating either.
public enum BridgeHandshake: Sendable, Equatable {
    /// Helper → app, must be the first frame on any connection.
    case hello(proto: String, token: String, session: String, timestamp: Double, helper: String)
    /// App → helper, sent once `hello` passes validation.
    case helloAck(session: String, proto: String, timestamp: Double)
    /// App → helper, sent when `hello.proto` names an unsupported version.
    case helloNack(supported: [String])
    /// App → helper, sent when the single browser-helper slot is occupied.
    case helloBusy(proto: String)

    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    // MARK: - Decoding

    public static func parse(line: String) -> BridgeHandshake? {
        guard let data = line.data(using: .utf8) else {
            return nil
        }
        return parse(data: data)
    }

    public static func parse(data: Data) -> BridgeHandshake? {
        guard let wire = try? decoder.decode(BridgeHandshakeWire.self, from: data) else {
            return nil
        }

        // Unknown `type` is dropped, never coerced into one of the three
        // known shapes — same discipline as the envelope's unknown-type
        // handling.
        switch wire.type {
        case "hello":
            guard let proto = wire.proto, let token = wire.token, let session = wire.session,
                let timestamp = wire.timestamp, let helper = wire.helper
            else { return nil }
            return .hello(proto: proto, token: token, session: session, timestamp: timestamp, helper: helper)

        case "hello-ack":
            guard let session = wire.session, let proto = wire.proto, let timestamp = wire.timestamp else {
                return nil
            }
            return .helloAck(session: session, proto: proto, timestamp: timestamp)

        case "hello-nack":
            guard let supported = wire.supported else {
                return nil
            }
            return .helloNack(supported: supported)

        case "hello-busy":
            guard let proto = wire.proto else { return nil }
            return .helloBusy(proto: proto)

        default:
            return nil
        }
    }

    // MARK: - Encoding

    /// See `BridgeEnvelope.encodedLine()`'s doc comment: re-decoding and
    /// asserting equality with `self` guarantees this never emits a line
    /// `parse` would then drop, without duplicating validation a second
    /// time on the encode path.
    public func encodedLine() throws -> String {
        let data = try Self.encoder.encode(BridgeHandshakeWire(handshake: self))
        guard let line = String(data: data, encoding: .utf8), Self.parse(line: line) == self else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(codingPath: [], debugDescription: "BridgeHandshake failed its own round-trip validation")
            )
        }
        return line
    }
}

private struct BridgeHandshakeWire: Codable {
    var type: String
    var proto: String?
    var token: String?
    var session: String?
    var timestamp: Double?
    var helper: String?
    var supported: [String]?

    enum CodingKeys: String, CodingKey {
        case type, proto, token, session, helper, supported
        case timestamp = "ts"
    }

    init(handshake: BridgeHandshake) {
        switch handshake {
        case .hello(let proto, let token, let session, let timestamp, let helper):
            type = "hello"
            self.proto = proto
            self.token = token
            self.session = session
            self.timestamp = timestamp
            self.helper = helper
        case .helloAck(let session, let proto, let timestamp):
            type = "hello-ack"
            self.session = session
            self.proto = proto
            self.timestamp = timestamp
        case .helloNack(let supported):
            type = "hello-nack"
            self.supported = supported
        case .helloBusy(let proto):
            type = "hello-busy"
            self.proto = proto
        }
    }
}
