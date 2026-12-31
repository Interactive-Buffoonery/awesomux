import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Darwin
import Foundation

final class E2EAgentRoster: @unchecked Sendable {
    private let lock = NSLock()
    private var agents: [LocalAPIAgent]

    init(_ agents: [LocalAPIAgent]) { self.agents = agents }

    var current: [LocalAPIAgent] { lock.withLock { agents } }

    func repeatCurrentAgents(count: Int) {
        lock.withLock {
            let current = agents
            agents = (0..<count).map { current[$0 % current.count] }
        }
    }

    func setAgents(_ agents: [LocalAPIAgent]) {
        lock.withLock { self.agents = agents }
    }
}

final class E2ESlowClient: @unchecked Sendable {
    private let socketDescriptor: Int32
    private var responseHeader = Data()

    init(profile: String, connectionID: UUID, credential: Data) throws {
        let endpoint = try LocalAPIEndpoint(profile: profile)
        socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else { throw E2EFailure(message: "could not create slow client socket") }
        // Admit one writer chunk so the test observes an actual partial response.
        var receiveBuffer: Int32 = 16 * 1024
        guard setsockopt(socketDescriptor, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(socketDescriptor)
            throw E2EFailure(message: "could not constrain slow client receive buffer")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(endpoint.socketPath.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.map { UInt8(bitPattern: $0) })
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(socketDescriptor)
            throw E2EFailure(message: "could not connect slow client")
        }
        let request = LocalAPIRequest(
            profile: profile,
            operation: .listAgents,
            connectionID: connectionID,
            credential: LocalAPICredential.encode(credential)
        )
        let body = try LocalAPIContract.encoder().encode(request)
        let length = UInt32(body.count)
        var frame = Data([
            UInt8((length >> 24) & 255),
            UInt8((length >> 16) & 255),
            UInt8((length >> 8) & 255),
            UInt8(length & 255),
        ])
        frame.append(body)
        let sent = frame.withUnsafeBytes { bytes in
            Darwin.write(socketDescriptor, bytes.baseAddress!, frame.count)
        }
        guard sent == frame.count else {
            close(socketDescriptor)
            throw E2EFailure(message: "could not send slow client request")
        }
    }

    deinit { close(socketDescriptor) }

    func waitForResponseStart() throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while responseHeader.count < 4 {
            try waitForReadable(until: deadline)
            var buffer = [UInt8](repeating: 0, count: 4 - responseHeader.count)
            let count = recv(socketDescriptor, &buffer, buffer.count, MSG_DONTWAIT)
            if count > 0 {
                responseHeader.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                throw E2EFailure(message: "slow response closed before sending its frame header")
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw E2EFailure(message: "slow response header read failed")
            }
        }
        var pending = [UInt8](repeating: 0, count: LocalAPIContract.maximumResponseBytes)
        var queued: Int
        repeat {
            guard ContinuousClock.now < deadline else {
                throw E2EFailure(message: "slow response header observation exceeded deadline")
            }
            queued = recv(socketDescriptor, &pending, pending.count, MSG_PEEK | MSG_DONTWAIT)
        } while queued < 0 && errno == EINTR
        if queued < 0 {
            guard errno == EAGAIN || errno == EWOULDBLOCK else {
                throw E2EFailure(message: "slow response observation failed")
            }
            queued = 0
        } else if queued == 0 {
            throw E2EFailure(message: "slow response closed before revocation")
        }
        let length = responseHeader.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 16 * 1024, queued < Int(length) else {
            throw E2EFailure(message: "slow client did not hold an incomplete large response")
        }
    }

    private func waitForReadable(until deadline: ContinuousClock.Instant) throws {
        while ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000
            var descriptor = pollfd(fd: socketDescriptor, events: Int16(POLLIN), revents: 0)
            let result = poll(&descriptor, 1, Int32(max(1, milliseconds)))
            if result > 0 {
                guard descriptor.revents & Int16(POLLNVAL) == 0 else {
                    throw E2EFailure(message: "slow client socket is invalid")
                }
                return
            }
            if result < 0 && errno != EINTR {
                throw E2EFailure(message: "slow client readiness wait failed")
            }
        }
        throw E2EFailure(message: "slow client did not receive bytes or EOF before deadline")
    }

    func receivedCompleteFrameAfterEOF() throws -> Bool {
        var received = responseHeader
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            try waitForReadable(until: deadline)
            let count = recv(socketDescriptor, &buffer, buffer.count, MSG_DONTWAIT)
            if count == 0 {
                guard received.count >= 4 else { return false }
                let length = received.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                return received.count >= Int(length) + 4
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw E2EFailure(message: "slow client read failed")
            }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count <= 2 * 1024 * 1024 else { throw E2EFailure(message: "slow response exceeded frame bound") }
        }
        throw E2EFailure(message: "slow response did not close after revocation")
    }
}

final class E2ECaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var released = false
    private var entered: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func arm() {
        lock.withLock {
            armed = true; released = false
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if !armed { return true }
                entered = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func enterIfArmed() async {
        await withCheckedContinuation { continuation in
            let entry = lock.withLock { () -> (Bool, CheckedContinuation<Void, Never>?) in
                guard armed else { return (false, nil) }
                armed = false
                let entry = entered
                entered = nil
                if !released { releaseWaiter = continuation }
                return (!released, entry)
            }
            entry.1?.resume()
            if !entry.0 { continuation.resume() }
        }
    }

    func release() {
        let waiter = lock.withLock {
            released = true
            let waiter = releaseWaiter
            releaseWaiter = nil
            return waiter
        }
        waiter?.resume()
    }
}

final class E2EAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private let lease = LocalAPIAuthorizationLease(
        connectionID: UUID(),
        globalRevision: UUID(),
        connectionRevision: UUID(),
        statusScope: .workspace(UUID())
    )
    var provider: LocalAPIAuthorizationProvider {
        LocalAPIAuthorizationProvider(
            authorize: { [weak self] _, expected in
                guard let self else { return .failure(.permissionDenied) }
                return self.lock.withLock {
                    guard self.enabled, expected == nil || expected == self.lease else {
                        return .failure(.permissionDenied)
                    }
                    return .success(self.lease)
                }
            },
            commit: { [weak self] _, expected, body in
                guard let self else { throw LocalAPIError.permissionDenied }
                return try self.lock.withLock {
                    guard self.enabled, expected == self.lease else { throw LocalAPIError.permissionDenied }
                    return try body()
                }
            }
        )
    }
    func revoke() { lock.withLock { enabled = false } }
}

@MainActor
func waitForStoppedEndpoint(profile: String) async throws {
    let endpoint = try LocalAPIEndpoint(profile: profile)
    let lockFD = open(endpoint.directoryPath + "/instance.lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard lockFD >= 0 else { throw E2EFailure(message: "could not observe endpoint ownership") }
    defer { close(lockFD) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline {
        if !FileManager.default.fileExists(atPath: endpoint.socketPath), flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(lockFD, LOCK_UN)
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw E2EFailure(message: "stopped endpoint did not release ownership")
}
