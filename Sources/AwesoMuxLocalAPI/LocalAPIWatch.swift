import Darwin
import Foundation

public struct LocalAPIWatchFrame: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case grid, snapshot, output, end
        case snapshotEnd = "snapshot_end"
    }

    public let type: Kind
    public let data: Data?
    public let rows: UInt16?
    public let columns: UInt16?

    init(_ type: Kind, data: Data? = nil, rows: UInt16? = nil, columns: UInt16? = nil) {
        self.type = type
        self.data = data
        self.rows = rows
        self.columns = columns
    }
}

package struct LocalAPIWatchTarget: Sendable {
    let pane: LocalAPIPane
    let socketPath: String
    let daemonPID: pid_t
    let daemonCreatedAt: Int
    let readWatchKey: @Sendable () -> Data?
    let rows: UInt16
    let columns: UInt16
    let setRelayActive: @MainActor @Sendable (Bool) -> Void
    let validate: @MainActor @Sendable () throws -> Void

    package init(
        pane: LocalAPIPane, socketPath: String, daemonPID: pid_t, daemonCreatedAt: Int, rows: UInt16, columns: UInt16,
        readWatchKey: @escaping @Sendable () -> Data?,
        setRelayActive: @escaping @MainActor @Sendable (Bool) -> Void,
        validate: @escaping @MainActor @Sendable () throws -> Void
    ) {
        self.pane = pane
        self.socketPath = socketPath
        self.daemonPID = daemonPID
        self.daemonCreatedAt = daemonCreatedAt
        self.readWatchKey = readWatchKey
        self.rows = rows
        self.columns = columns
        self.setRelayActive = setRelayActive
        self.validate = validate
    }
}

/// One utility worker owns both sockets. It relays one bounded chunk at a time
/// and drops the daemon attachment if the client stops draining.
struct LocalAPIWatchRelay {
    let client: Int32
    let target: LocalAPIWatchTarget
    let checkLease: @Sendable () throws -> Void

    // Typed Watch IPC from vendor/zmx (MIT), as used by its watchSession.
    private enum Tag: UInt8 {
        case output = 1
        case sessionEnd = 14
        case attachRole = 26
        case attachAccepted = 27
        case authority = 28
        case unsupported = 255
    }

    private static let chunkBytes = 16 * 1024

    func relay(
        handshakeDeadline: ContinuousClock.Instant, response: LocalAPIResponse,
        send: (Data, ContinuousClock.Instant) throws -> Void
    ) throws {
        let daemon = try LocalAmxConnection.open(target.socketPath) {
            try wait($0, events: Int16(POLLOUT), deadline: handshakeDeadline)
        }
        defer { close(daemon) }

        try attachToDaemon(daemon, handshakeDeadline: handshakeDeadline)
        var stream = FrameStream(relay: self, daemon: daemon, handshakeDeadline: handshakeDeadline, response: response)
        try stream.receive(send: send)
    }

    private func attachToDaemon(_ daemon: Int32, handshakeDeadline: ContinuousClock.Instant) throws {
        func write(_ frame: Data) throws {
            var offset = 0
            while offset < frame.count {
                try wait(daemon, events: Int16(POLLOUT), deadline: handshakeDeadline)
                try validate()
                offset += try LocalAPIIO.writeNonblockingChunk(daemon, frame: frame, offset: offset)
            }
        }

        let managed = try LocalAmxConnection.queryManagedMode(
            daemon, pid: target.daemonPID, createdAt: target.daemonCreatedAt, write: write,
            read: { count in
                try LocalAPIIO.read(
                    daemon, count: count,
                    awaiting: {
                        try wait(daemon, events: Int16(POLLIN), deadline: handshakeDeadline)
                    })
            }
        )
        try validate()
        var attach = Data([Tag.attachRole.rawValue, managed ? 38 : 6, 0, 0, 0, 0, 0, 0, managed ? 2 : 1, 1])
        for dimension in [target.rows, target.columns] {
            withUnsafeBytes(of: dimension.littleEndian) { attach.append(contentsOf: $0) }
        }
        if managed {
            guard let key = target.readWatchKey(), key.count == 32 else { throw LocalAPIError.watchUnsupported }
            attach.append(key)
        }
        try write(attach)
    }

    private typealias SendFrame = (Data, ContinuousClock.Instant) throws -> Void

    private struct FrameStream {
        let relay: LocalAPIWatchRelay
        let daemon: Int32
        let handshakeDeadline: ContinuousClock.Instant
        let response: LocalAPIResponse
        let unsupportedDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        let encoder = LocalAPIContract.encoder()
        var accepted = false
        var initialGrid: LocalAPIWatchFrame?
        var streaming = false

        mutating func receive(send: SendFrame) throws {
            let acceptDeadline = min(handshakeDeadline, unsupportedDeadline)
            while true {
                let deadline = streaming ? nil : (accepted ? handshakeDeadline : acceptDeadline)
                let (tag, length) = try LocalAmxConnection.header(read(8, by: deadline))
                if try handleFrame(tag, length: length, deadline: deadline, send: send) { return }
            }
        }

        func read(_ count: Int, by deadline: ContinuousClock.Instant?) throws -> Data {
            do {
                return try LocalAPIIO.read(
                    daemon, count: count,
                    awaiting: {
                        try relay.wait(daemon, events: Int16(POLLIN), deadline: deadline)
                    },
                    endOfFile: accepted ? .transportFailure : .watchUnsupported
                )
            } catch LocalAPIError.timeout where !accepted && unsupportedDeadline < handshakeDeadline {
                throw LocalAPIError.watchUnsupported
            }
        }

        func emit(_ frame: LocalAPIWatchFrame, send: SendFrame, by deadline: ContinuousClock.Instant? = nil) throws {
            let writeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            do {
                try send(encoder.encode(frame), deadline.map { min($0, writeDeadline) } ?? writeDeadline)
            } catch LocalAPIError.timeout where deadline.map({ writeDeadline < $0 }) ?? true {
                throw LocalAPIError.slowConsumer
            }
        }

        mutating func forwardOutput(_ length: Int, send: SendFrame) throws {
            if !streaming {
                guard initialGrid != nil else { throw LocalAPIError.watchUnsupported }
                try send(encoder.encode(response), handshakeDeadline)
            }
            let snapshotDeadline = streaming ? nil : ContinuousClock.now.advanced(by: .seconds(5))
            if !streaming, let initialGrid { try emit(initialGrid, send: send, by: snapshotDeadline) }
            var remaining = length
            while remaining > 0 {
                let bytes = try read(min(remaining, LocalAPIWatchRelay.chunkBytes), by: snapshotDeadline)
                try emit(LocalAPIWatchFrame(streaming ? .output : .snapshot, data: bytes), send: send, by: snapshotDeadline)
                remaining -= bytes.count
            }
            if !streaming {
                try emit(LocalAPIWatchFrame(.snapshotEnd), send: send, by: snapshotDeadline)
                streaming = true
            }
        }

        func endSession(length: Int, send: SendFrame) throws {
            guard streaming else { throw LocalAPIError.unavailable }
            guard length == 8 else { throw LocalAPIError.transportFailure }
            let payload = try read(length, by: nil)
            // zmx DetachAll reports reason 2 while the session keeps running.
            guard payload[0] != 2 else { throw LocalAPIError.transportFailure }
            try emit(LocalAPIWatchFrame(.end), send: send)
        }

        mutating func handleFrame(_ tag: UInt8, length: Int, deadline: ContinuousClock.Instant?, send: SendFrame) throws -> Bool {
            switch Tag(rawValue: tag) {
            case .attachAccepted:
                guard !accepted, length == 16 else { throw LocalAPIError.watchUnsupported }
                _ = try read(length, by: deadline)
                try relay.validate()
                accepted = true
            case .authority where accepted:
                guard length == 20 else { throw LocalAPIError.watchUnsupported }
                let payload = try read(length, by: deadline)
                let rows = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt16.self) }.littleEndian
                let columns = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 18, as: UInt16.self) }.littleEndian
                let grid = LocalAPIWatchFrame(.grid, rows: rows, columns: columns)
                if streaming { try emit(grid, send: send) } else { initialGrid = grid }
            case .output where accepted:
                try forwardOutput(length, send: send)
            case .sessionEnd where accepted:
                try endSession(length: length, send: send)
                return true
            case .unsupported where !accepted:
                throw LocalAPIError.watchUnsupported
            default:
                // The daemon may broadcast output to a pending peer before accepting Watch.
                var remaining = length
                while remaining > 0 { remaining -= try read(min(remaining, LocalAPIWatchRelay.chunkBytes), by: deadline).count }
            }
            return false
        }

    }

    func wait(_ fileDescriptor: Int32, events: Int16, deadline: ContinuousClock.Instant?) throws {
        let transport = LocalAPIIO(deadline: deadline, cancelled: { false })
        try transport.wait(fileDescriptor, events: events, peer: client, revalidate: validate)
    }

    private func validate() throws {
        try checkLease()
        try DispatchQueue.main.sync {
            try MainActor.assumeIsolated { try target.validate() }
        }
    }
}
