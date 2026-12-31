import UnicodeHygiene
import AwesoMuxCore
import Foundation

struct SSHSessionInventory: Sendable {
    static let marker = "awesomux-sessions:"

    struct Session: Identifiable, Equatable, Sendable {
        let name: RemoteSessionName
        let pid: Int
        let created: Int
        let clients: Int
        let cwd: String?

        var id: RemoteSessionName { name }

        func matches(_ other: Self) -> Bool {
            name == other.name && pid == other.pid && created == other.created
        }
    }

    let sessions: [Session]
    let skipped: Int
    private let prefix: String
    private let unavailable: Set<RemoteSessionName>

    private static func columns(in row: Substring) -> (fields: [Substring: Substring], keys: [Substring]) {
        var fields: [Substring: Substring] = [:]
        var keys: [Substring] = []
        for field in row.split(separator: "\t", omittingEmptySubsequences: false) {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            keys.append(pair[0])
            guard pair.count == 2 else { continue }
            // User labels come last and may reuse a core key.
            if fields[pair[0]] == nil { fields[pair[0]] = pair[1] }
        }
        return (fields, keys)
    }
    static func parse(_ data: Data) -> Self? {
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard lines.last?.isEmpty == true,
            let markerIndex = lines.lastIndex(where: { $0.starts(with: marker.utf8) }),
            let prefix = String(bytes: lines[markerIndex].dropFirst(marker.utf8.count), encoding: .utf8)
        else { return nil }
        guard !prefix.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }

        var sessions: [Session] = []
        var seen: Set<RemoteSessionName> = []
        var unavailable: Set<RemoteSessionName> = []
        var skipped = 0
        for (index, bytes) in lines.dropFirst(markerIndex + 1).dropLast().enumerated() {
            guard let line = String(bytes: bytes, encoding: .utf8) else { return nil }
            let row = line.hasPrefix("→ ") || line.hasPrefix("  ") ? line.dropFirst(2) : line[...]
            // Stock zmx prints folders and commands as is, so they can add tabs and lines.
            if index > 0, !row.hasPrefix("name=") { continue }
            let (fields, keys) = columns(in: row)
            guard row.hasPrefix("name="), let wireName = fields["name"] else { return nil }
            // Any other column order means the name itself contains a tab.
            let isUnavailable = keys.starts(with: ["name", "err", "status"])
            guard isUnavailable || keys.starts(with: ["name", "pid", "clients", "created"]),
                wireName.utf8.starts(with: prefix.utf8),
                let name = RemoteSessionName(rawValue: UnicodeHygiene.repairedUTF8(wireName.utf8.dropFirst(prefix.utf8.count)))
            else {
                skipped += 1
                continue
            }
            guard seen.insert(name).inserted else { return nil }
            if isUnavailable {
                skipped += 1
                unavailable.insert(name)
                continue
            }
            guard let pid = fields["pid"].flatMap({ Int($0) }), pid > 0,
                let clients = fields["clients"].flatMap({ Int($0) }), clients >= 0,
                let created = fields["created"].flatMap({ Int($0) }), created >= 0
            else { return nil }
            let cwd = fields["cwd_b64"]
                .flatMap { Data(base64Encoded: String($0)) }
                .flatMap { String(data: $0, encoding: .utf8) }
                .flatMap(RemoteWorkingDirectoryValidator.validatedReportedDirectory)
            sessions.append(Session(name: name, pid: pid, created: created, clients: clients, cwd: cwd))
        }
        return Self(sessions: sessions, skipped: skipped, prefix: prefix, unavailable: unavailable)
    }

    func canCompare(_ session: Session, with other: Self) -> Bool {
        prefix.utf8.elementsEqual(other.prefix.utf8) && !unavailable.contains(session.name)
    }
}

enum SSHSessionLookupError: Error {
    case backendMissing
    case connection
    case timedOut
    case lookupFailed

    var message: String {
        switch self {
        case .backendMissing: String(localized: "No amx or zmx was found on this host.")
        case .connection:
            String(localized: "The host may be offline or need a password or host-key approval. Connect in a terminal first.")
        case .timedOut: String(localized: "The host didn’t respond in time.")
        case .lookupFailed: String(localized: "Couldn’t look up sessions.")
        }
    }
}

struct SSHSessionFinder {
    enum EndResult {
        case changed(SSHSessionInventory)
        case ended(SSHSessionInventory)
        case stillPresent(SSHSessionInventory)
        case unconfirmed(SSHSessionInventory?)
    }

    static let live = Self(
        runner: BoundedCommandRunner(
            executableCandidates: ["/usr/bin/ssh"], timeout: .seconds(12), maxOutputBytes: 512 * 1024
        )
    )

    let runner: BoundedCommandRunner

    func list(destination: String) async throws -> SSHSessionInventory {
        let result = try await run(.list, destination: destination)
        switch result {
        case .nonZeroExit(127): throw SSHSessionLookupError.backendMissing
        case .nonZeroExit(255): throw SSHSessionLookupError.connection
        case .timedOut(outputTruncated: false): throw SSHSessionLookupError.timedOut
        default:
            guard let data = result.completeData, let inventory = SSHSessionInventory.parse(data) else {
                throw SSHSessionLookupError.lookupFailed
            }
            return inventory
        }
    }

    func end(
        _ session: SSHSessionInventory.Session, in original: SSHSessionInventory, destination: String
    ) async throws -> EndResult {
        let before = try await list(destination: destination)
        guard before.canCompare(session, with: original), before.sessions.contains(where: session.matches) else {
            return .changed(before)
        }
        let kill = try await run(.kill(session), destination: destination)
        let after: SSHSessionInventory
        do {
            after = try await list(destination: destination)
        } catch is SSHSessionLookupError {
            return .unconfirmed(nil)
        }
        if case .nonZeroExit(AmxBackend.killIdentityChangedExitStatus) = kill { return .changed(after) }
        guard after.canCompare(session, with: before) else { return .unconfirmed(after) }
        if after.sessions.contains(where: session.matches) { return .stillPresent(after) }
        // A missing row can also mean the host switched socket directories, and kill can exit 0 without ending anything.
        guard kill.completeData?.range(of: Data("killed session ".utf8)) != nil else { return .unconfirmed(after) }
        return .ended(after)
    }

    private func run(_ action: AmxBackend.RemoteBackendAction, destination: String) async throws -> BoundedCommandResult {
        try Task.checkCancellation()
        let result = await runner.runDetailed(
            arguments: AmxBackend.sshMultiplexingOptions() + [
                "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "NumberOfPasswordPrompts=0",
                "-o", "ServerAliveInterval=15",
                "--", destination, AmxBackend.remoteBackendDiscoveryCommand(action: action),
            ],
            inDirectory: FileManager.default.currentDirectoryPath
        )
        try Task.checkCancellation()
        return result
    }
}
