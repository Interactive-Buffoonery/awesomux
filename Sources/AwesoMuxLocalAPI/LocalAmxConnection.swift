import Darwin
import Foundation

// Info and native-endian payload layout from vendor/zmx (MIT).
package enum LocalAmxConnection {
    private static let infoTag: UInt8 = 6
    private static let maximumPayload = 8 * 1024 * 1024

    package static func open(_ path: String, awaitWrite: (Int32) throws -> Void) throws -> Int32 {
        let daemon = socket(AF_UNIX, SOCK_STREAM, 0)
        guard daemon >= 0 else { throw LocalAPIError.unavailable }
        do {
            try LocalAPIIO.configure(daemon)
            try LocalAPIIO.connect(daemon, to: LocalAPIEndpoint.address(path: path)) { try awaitWrite(daemon) }
            try LocalAPIIO.validatePeer(daemon)
            return daemon
        } catch {
            close(daemon)
            if let apiError = error as? LocalAPIError, apiError == .appUnavailable || apiError == .socketAccessDenied {
                throw LocalAPIError.unavailable
            }
            throw error
        }
    }

    package static func managedMode(socketPath: String, pid: pid_t, createdAt: Int) throws -> Bool {
        let transport = LocalAPIIO(deadline: ContinuousClock.now.advanced(by: .seconds(1)), cancelled: { false })
        let daemon = try open(socketPath) { try transport.wait($0, events: Int16(POLLOUT)) }
        defer { close(daemon) }
        return try queryManagedMode(
            daemon, pid: pid, createdAt: createdAt,
            write: { data in
                var offset = 0
                while offset < data.count {
                    try transport.wait(daemon, events: Int16(POLLOUT))
                    offset += try LocalAPIIO.writeNonblockingChunk(daemon, frame: data, offset: offset)
                }
            }, read: { try transport.read(daemon, count: $0) })
    }

    static func queryManagedMode(
        _ daemon: Int32, pid: pid_t, createdAt: Int, write: (Data) throws -> Void, read: (Int) throws -> Data
    ) throws -> Bool {
        try write(Data([infoTag, 0, 0, 0, 0, 0, 0, 0]))
        while true {
            let (tag, length) = try header(read(8))
            if tag == 1 {
                // Legacy versions may broadcast PTY output before the attachment handshake.
                var remaining = length
                while remaining > 0 { remaining -= try read(min(remaining, 16 * 1024)).count }
                continue
            }
            guard tag == infoTag, length == 552 else { throw LocalAPIError.watchUnsupported }
            let info = try read(length)
            let managed = info[545]
            guard managed == 0 || managed == 1 else { throw LocalAPIError.watchUnsupported }
            let infoPID = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 548, as: pid_t.self) }
            let infoCreatedAt = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 528, as: UInt64.self) }
            // zmx creates the listener before forking. Read the peer PID once
            // the accepting process has proved it is serving this connection.
            var peerPID: pid_t = 0
            var peerLength = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(daemon, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &peerLength) == 0,
                peerPID == pid, infoCreatedAt == UInt64(exactly: createdAt),
                infoPID == pid || (managed == 0 && infoPID == 0)
            else { throw LocalAPIError.staleTarget }
            return managed == 1
        }
    }

    static func header(_ bytes: Data) throws -> (tag: UInt8, length: Int) {
        let length = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }.littleEndian)
        guard length <= maximumPayload else { throw LocalAPIError.responseTooLarge }
        return (bytes[0], length)
    }
}
