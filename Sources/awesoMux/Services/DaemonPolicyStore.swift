import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Foundation

/// Pins for the session manager: the user "forever" backstop that exempts a
/// daemon from idle/age reaping. Persisted as app-support JSON — NOT config.toml,
/// because pins are keyed by ephemeral, machine-local daemon UUIDs that mean
/// nothing in a portable human-edited config (see design spec §8).
final class DaemonPolicyStore {
    private struct Payload: Codable { let pins: [TerminalSessionID] }

    private let fileURL: URL

    /// Default location: the current profile's Application Support directory.
    convenience init(supportDirectoryURL: URL = SessionPersistence.supportDirectoryURL) {
        let base = supportDirectoryURL
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.init(fileURL: base.appendingPathComponent("daemon-pins.json"))
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Only a missing file means no pins. Never overwrite unreadable pins
    /// or treat them as permission to end a session.
    var pinnedIDs: Set<TerminalSessionID>? {
        do {
            let data = try Data(contentsOf: fileURL)
            return Set(try JSONDecoder().decode(Payload.self, from: data).pins)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    func setPinned(_ pinned: Bool, for id: TerminalSessionID) -> Bool {
        guard var pins = pinnedIDs else { return false }
        if pinned { pins.insert(id) } else { pins.remove(id) }
        return persist(pins)
    }

    /// Even a well-formed list can omit a socket when amx cannot stat it.
    /// Only prune after independently confirming the socket is gone.
    func prunePins(keepingOnly liveIDs: Set<TerminalSessionID>) -> Set<TerminalSessionID>? {
        guard let pins = pinnedIDs else { return nil }
        let kept = pins.filter { id in
            if liveIDs.contains(id) { return true }
            var info = stat()
            let path = AmxBackend.sessionSocketDirectory() + "/" + id.rawValue
            return lstat(path, &info) == 0 || errno != ENOENT
        }
        if kept != pins, !persist(kept) { return pins }
        return kept
    }

    private func persist(_ pins: Set<TerminalSessionID>) -> Bool {
        let payload = Payload(pins: pins.sorted { $0.rawValue < $1.rawValue })
        do {
            try JSONEncoder().encode(payload).write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
