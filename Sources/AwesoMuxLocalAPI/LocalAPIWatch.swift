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
    let rows: UInt16
    let columns: UInt16
    let setRelayActive: @MainActor @Sendable (Bool) -> Void
    let validate: @MainActor @Sendable () throws -> Void

    package init(
        pane: LocalAPIPane, socketPath: String, daemonPID: pid_t, rows: UInt16, columns: UInt16,
        setRelayActive: @escaping @MainActor @Sendable (Bool) -> Void,
        validate: @escaping @MainActor @Sendable () throws -> Void
    ) {
        self.pane = pane
        self.socketPath = socketPath
        self.daemonPID = daemonPID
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

    private static let maximumPayload = 8 * 1024 * 1024
    private static let chunkBytes = 16 * 1024

    func relay(
        handshakeDeadline: ContinuousClock.Instant, response: LocalAPIResponse,
        send: (Data, ContinuousClock.Instant) throws -> Void
    ) throws {
        let daemon = socket(AF_UNIX, SOCK_STREAM, 0)
        guard daemon >= 0 else { throw LocalAPIError.unavailable }
        defer { close(daemon) }
        try LocalAPIIO.configure(daemon)
        do {
            try LocalAPIIO.connect(daemon, to: LocalAPIEndpoint.address(path: target.socketPath)) {
                try wait(daemon, events: Int16(POLLOUT), deadline: handshakeDeadline)
            }
            try LocalAPIIO.validatePeer(daemon)
        } catch LocalAPIError.appUnavailable {
            throw LocalAPIError.unavailable
        }
        try validate()
        var attach = Data([Tag.attachRole.rawValue, 6, 0, 0, 0, 0, 0, 0, 1, 1])
        for dimension in [target.rows, target.columns] {
            withUnsafeBytes(of: dimension.littleEndian) { attach.append(contentsOf: $0) }
        }
        var offset = 0
        while offset < attach.count {
            try wait(daemon, events: Int16(POLLOUT), deadline: handshakeDeadline)
            try validate()
            offset += try LocalAPIIO.writeNonblockingChunk(daemon, frame: attach, offset: offset)
        }

        let unsupportedDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        let acceptDeadline = min(handshakeDeadline, unsupportedDeadline)
        var accepted = false
        func read(_ count: Int, by deadline: ContinuousClock.Instant?) throws -> Data {
            do {
                return try LocalAPIIO.read(
                    daemon, count: count,
                    awaiting: {
                        try wait(daemon, events: Int16(POLLIN), deadline: deadline)
                    },
                    endOfFile: accepted ? .transportFailure : .watchUnsupported
                )
            } catch LocalAPIError.timeout where !accepted && unsupportedDeadline < handshakeDeadline {
                throw LocalAPIError.watchUnsupported
            }
        }

        let encoder = LocalAPIContract.encoder()
        func emit(_ frame: LocalAPIWatchFrame, by deadline: ContinuousClock.Instant? = nil) throws {
            let writeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            do {
                try send(encoder.encode(frame), deadline.map { min($0, writeDeadline) } ?? writeDeadline)
            } catch LocalAPIError.timeout where deadline.map({ writeDeadline < $0 }) ?? true {
                throw LocalAPIError.slowConsumer
            }
        }

        var initialGrid: LocalAPIWatchFrame?
        var streaming = false
        while true {
            let deadline = streaming ? nil : (accepted ? handshakeDeadline : acceptDeadline)
            let header = try read(8, by: deadline)
            let length = Int(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }.littleEndian)
            guard length <= Self.maximumPayload else { throw LocalAPIError.responseTooLarge }
            switch Tag(rawValue: header[0]) {
            case .attachAccepted:
                guard !accepted, length == 16 else { throw LocalAPIError.watchUnsupported }
                _ = try read(length, by: deadline)
                // zmx creates the listener before forking. The kernel reports
                // the accepting daemon's PID once that daemon accepts.
                var peerPID: pid_t = 0
                var peerLength = socklen_t(MemoryLayout<pid_t>.size)
                guard getsockopt(daemon, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &peerLength) == 0,
                    peerPID == target.daemonPID
                else { throw LocalAPIError.staleTarget }
                try validate()
                accepted = true
            case .authority where accepted:
                guard length == 20 else { throw LocalAPIError.watchUnsupported }
                let payload = try read(length, by: deadline)
                let rows = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt16.self) }.littleEndian
                let columns = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 18, as: UInt16.self) }.littleEndian
                let grid = LocalAPIWatchFrame(.grid, rows: rows, columns: columns)
                if streaming { try emit(grid) } else { initialGrid = grid }
            case .output where accepted:
                if !streaming {
                    guard initialGrid != nil else { throw LocalAPIError.watchUnsupported }
                    try send(encoder.encode(response), handshakeDeadline)
                }
                let snapshotDeadline = streaming ? nil : ContinuousClock.now.advanced(by: .seconds(5))
                if !streaming, let initialGrid { try emit(initialGrid, by: snapshotDeadline) }
                var remaining = length
                while remaining > 0 {
                    let bytes = try read(min(remaining, Self.chunkBytes), by: snapshotDeadline)
                    try emit(LocalAPIWatchFrame(streaming ? .output : .snapshot, data: bytes), by: snapshotDeadline)
                    remaining -= bytes.count
                }
                if !streaming {
                    try emit(LocalAPIWatchFrame(.snapshotEnd), by: snapshotDeadline)
                    streaming = true
                }
            case .sessionEnd where accepted:
                guard streaming else { throw LocalAPIError.unavailable }
                guard length == 8 else { throw LocalAPIError.transportFailure }
                let payload = try read(length, by: nil)
                // zmx DetachAll reports reason 2 while the session keeps running.
                guard payload[0] != 2 else { throw LocalAPIError.transportFailure }
                try emit(LocalAPIWatchFrame(.end))
                return
            case .unsupported where !accepted:
                throw LocalAPIError.watchUnsupported
            default:
                // The daemon may broadcast output to a pending peer before accepting Watch.
                var remaining = length
                while remaining > 0 { remaining -= try read(min(remaining, Self.chunkBytes), by: deadline).count }
            }
        }
    }

    func wait(_ fd: Int32, events: Int16, deadline: ContinuousClock.Instant?) throws {
        let io = LocalAPIIO(deadline: deadline, cancelled: { false })
        try io.wait(fd, events: events, peer: client, revalidate: validate)
    }

    private func validate() throws {
        try checkLease()
        try DispatchQueue.main.sync {
            try MainActor.assumeIsolated { try target.validate() }
        }
    }
}
