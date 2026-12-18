import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Pinned daemons are exempt from idle and age limits. Their machine-local
/// UUIDs belong in Application Support, outside portable `config.toml`.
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
        let kept = pins.filter { liveIDs.contains($0) || !AmxBackend.sessionSocketIsMissing($0) }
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
