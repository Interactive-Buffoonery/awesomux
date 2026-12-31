import AppKit
import AwesoMuxConfig
import Darwin
import DesignSystem
import GhosttyKit
import UnicodeHygiene
import os

// Long enough that paths handed to a long-running agent thread (Claude Code,
// etc.) are still readable when the user comes back to the same session.
private let imagePasteMaxAge: TimeInterval = 24 * 60 * 60

@MainActor
enum TerminalPasteboardString {
    private static let log = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "clipboard-paste"
    )

    // File-URL gesture wins (explicit "copy file in Finder"). After that prefer
    // plain text — a "rich link" pasteboard carries both .string and .png, and
    // the user almost always meant the text. Image-materialization fires only
    // when there is no usable text, which is the screenshot / image-only case.
    // Non-file URLs are the final fallback.
    enum Content {
        case fileURLs([URL])
        case text(String)
        case png(Data)
        case tiff(Data)
        case urls([URL])
    }

    static func content(from pasteboard: NSPasteboard) -> Content? {
        let allURLs = urls(from: pasteboard)
        let fileURLs = allURLs.filter(\.isFileURL)
        if !fileURLs.isEmpty {
            return .fileURLs(fileURLs)
        }

        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return .text(text)
        }

        if let data = pasteboard.data(forType: .png) {
            return .png(data)
        }
        if let data = pasteboard.data(forType: .tiff) {
            return .tiff(data)
        }

        if !allURLs.isEmpty {
            return .urls(allURLs)
        }

        return nil
    }

    /// The types `content(from:)` above actually consumes. `.fileURL` and
    /// `.URL` are `NSURL`'s readable types, which is what the `urls(from:)`
    /// `readObjects(forClasses:)` call resolves. Keep this list physically
    /// next to the ladder so the two cannot drift.
    private static let supportedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .URL, .string, .png, .tiff,
    ]

    /// Metadata-only "is there anything here we could paste?", for menu-item
    /// validation. Deliberately never reads contents: on macOS 15 that counts
    /// as a paste and raises the permission alert, and validation runs every
    /// time a menu opens.
    ///
    /// A pasteboard that declares `.string` but holds an empty one still
    /// enables Paste — `content(from:)` rejects empty text, so the action is a
    /// benign no-op. Metadata cannot see emptiness, and looking would cost the
    /// exact alert this helper exists to avoid.
    static func declaresSupportedContent(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: supportedTypes) != nil
    }

    static func string(from content: Content) -> String? {
        switch content {
        case .fileURLs(let urls):
            urls.map { TerminalInsertionEscaping.escape($0.path) }.joined(separator: " ")
        case .text(let text):
            text
        case .png(let data):
            materializedImagePath(fromPNGData: data).map(TerminalInsertionEscaping.escape)
        case .tiff(let data):
            pngData(fromTIFFData: data)
                .flatMap(materializedImagePath(fromPNGData:))
                .map(TerminalInsertionEscaping.escape)
        case .urls(let urls):
            urls.map { TerminalInsertionEscaping.escape($0.absoluteString) }.joined(separator: " ")
        }
    }

    static func remoteHandoffCandidate(from content: Content) -> RemoteHandoff.Candidate? {
        switch content {
        case .fileURLs(let urls):
            guard urls.count == 1,
                ["md", "markdown"].contains(urls[0].pathExtension.lowercased()),
                !isDirectory(urls[0])
            else {
                return nil
            }
            return .markdown(urls[0])
        case .png(let data):
            return .png(data)
        case .tiff(let data):
            return .tiff(data)
        case .text, .urls:
            return nil
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFDIR
    }

    private static func urls(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
    }

    private static func materializedImagePath(fromPNGData pngData: Data) -> String? {
        do {
            return try PastedImageFile.materialize(pngData).path
        } catch {
            log.error(
                "paste: failed to materialize clipboard image at \(PastedImageFile.directoryURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private static func pngData(fromTIFFData data: Data) -> Data? {
        NSBitmapImageRep(data: data)?.representation(
            using: .png,
            properties: [:]
        )
    }

    nonisolated static func cleanupOldImages() {
        let cutoff = Date().addingTimeInterval(-imagePasteMaxAge)
        PastedImageFile.cleanup(olderThan: cutoff)
    }
}

enum ClipboardPasteImageStore {
    // Run once at app launch on a background queue. Replaces the previous
    // per-paste cleanup walk that scanned the directory on the main thread on
    // every image paste.
    static func scheduleCleanup() {
        Task.detached(priority: .background) {
            TerminalPasteboardString.cleanupOldImages()
        }
    }
}
