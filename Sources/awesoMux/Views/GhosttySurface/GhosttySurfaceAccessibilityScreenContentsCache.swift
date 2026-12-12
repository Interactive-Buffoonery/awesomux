import Foundation
import GhosttyKit

/// AX offsets refer to this exact text, including unwrapped rows and composed characters.
struct TerminalAccessibilitySnapshot {
    let text: String
    let selection: NSRange

    static let empty = Self(text: "", selection: NSRange())

    @MainActor
    static func read(_ surface: ghostty_surface_t) -> Self {
        // Retry a dense Unicode page once, keeping the native work limits intact.
        read(surface, capacity: 256 * 1024) ?? read(surface, capacity: 2 * 1024 * 1024) ?? .empty
    }

    @MainActor
    private static func read(_ surface: ghostty_surface_t, capacity: Int) -> Self? {
        var bytes = [UInt8](repeating: 0, count: capacity)
        var written = 0
        var location = 0
        var length = 0
        let success = bytes.withUnsafeMutableBufferPointer { buffer in
            awesomux_surface_read_accessibility_viewport(
                surface, buffer.baseAddress, buffer.count, &written, &location, &length
            )
        }
        guard success, (0...bytes.count).contains(written) else { return nil }
        return Self(
            text: String(decoding: bytes.prefix(written), as: UTF8.self),
            selection: NSRange(location: location, length: length)
        )
    }
}

/// One navigation step can ask for the value, line, substring, and selection.
/// Share the same renderer-locked read until the viewport or selection changes.
@MainActor
struct GhosttySurfaceAccessibilityScreenContentsCache {
    private var value: TerminalAccessibilitySnapshot?
    private var expiresAt: ContinuousClock.Instant?

    mutating func get(surface: ghostty_surface_t) -> TerminalAccessibilitySnapshot {
        if let value, let expiresAt, ContinuousClock.now < expiresAt { return value }
        let result = TerminalAccessibilitySnapshot.read(surface)
        value = result
        expiresAt = .now + .milliseconds(500)
        return result
    }

    mutating func invalidate() {
        value = nil
        expiresAt = nil
    }
}
