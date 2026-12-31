import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import Testing
@testable import awesoMux

@MainActor
@Suite("Remote clipboard handoff", .serialized)
struct RemoteHandoffTests {
    @Test("only managed local-owned SSH panes claim remote file pastes")
    func handoffEligibility() throws {
        let remote = try #require(RemoteTarget(parsing: "me@example"))
        let namedSession = try #require(RemoteSessionName(rawValue: "example"))
        #expect(RemoteHandoff.target(for: .local) == nil)
        #expect(RemoteHandoff.target(for: .ssh(SSHExecution(target: remote))) == remote)
        #expect(
            RemoteHandoff.target(for: .ssh(SSHExecution(target: remote, remoteSessionName: namedSession))) == nil
        )
    }

    @Test("clipboard priority and remote classification follow the decision table")
    func clipboardClassification() throws {
        let directory = try TemporaryDirectory(prefix: "handoff-classifier")
        let markdown = directory.url.appendingPathComponent("notes.md")
        let secondMarkdown = directory.url.appendingPathComponent("other.markdown")
        let imageFile = directory.url.appendingPathComponent("image.png")
        let unsupported = directory.url.appendingPathComponent("notes.txt")
        let markdownDirectory = directory.url.appendingPathComponent("archive.md")
        for url in [markdown, secondMarkdown, imageFile, unsupported] {
            try Data("x".utf8).write(to: url)
        }
        try FileManager.default.createDirectory(at: markdownDirectory, withIntermediateDirectories: false)

        let oneMarkdown = pasteboard(urls: [markdown], text: "incidental text")
        let oneContent = try #require(TerminalPasteboardString.content(from: oneMarkdown))
        guard case .markdown(let url) = TerminalPasteboardString.remoteHandoffCandidate(from: oneContent) else {
            Issue.record("one Markdown file should hand off")
            return
        }
        #expect(url == markdown)

        for urls in [[markdown, secondMarkdown], [unsupported], [imageFile], [markdownDirectory]] {
            let pasteboard = pasteboard(urls: urls)
            let content = try #require(TerminalPasteboardString.content(from: pasteboard))
            #expect(TerminalPasteboardString.remoteHandoffCandidate(from: content) == nil)
            #expect(
                TerminalPasteboardString.string(from: content)
                    == urls
                    .map { TerminalInsertionEscaping.escape($0.path) }
                    .joined(separator: " "))
        }

        let textAndImage = NSPasteboard(name: .init("handoff-rich-\(UUID())"))
        textAndImage.clearContents()
        textAndImage.setString("https://example.com", forType: .string)
        textAndImage.setData(Data([1, 2, 3]), forType: .png)
        let richContent = try #require(TerminalPasteboardString.content(from: textAndImage))
        #expect(TerminalPasteboardString.string(from: richContent) == "https://example.com")
        #expect(TerminalPasteboardString.remoteHandoffCandidate(from: richContent) == nil)

        #expect(TerminalPasteboardString.remoteHandoffCandidate(from: .text("hello")) == nil)
        #expect(
            TerminalPasteboardString.remoteHandoffCandidate(
                from: .urls([URL(string: "https://example.com")!])
            ) == nil)
        guard case .png = TerminalPasteboardString.remoteHandoffCandidate(from: .png(Data([1]))) else {
            Issue.record("image-only PNG should hand off")
            return
        }
        guard case .tiff = TerminalPasteboardString.remoteHandoffCandidate(from: .tiff(Data([1]))) else {
            Issue.record("image-only TIFF should hand off")
            return
        }
    }

    @Test("local image-only paste still materializes and inserts a temporary PNG path")
    func localImagePasteIsUnchanged() throws {
        let escaped = try #require(TerminalPasteboardString.string(from: .png(Data([1, 2, 3]))))
        let path = escaped.replacingOccurrences(of: "\\ ", with: " ")
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(path.hasSuffix(".png"))
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("Markdown source validation rejects unsafe types and enforces the 10 MB boundary")
    func sourceValidation() async throws {
        let directory = try TemporaryDirectory(prefix: "handoff-source")
        let exact = directory.url.appendingPathComponent("exact.md")
        FileManager.default.createFile(atPath: exact.path, contents: nil)
        let exactHandle = try FileHandle(forWritingTo: exact)
        try exactHandle.truncate(atOffset: UInt64(RemoteHandoff.maximumByteCount))
        try exactHandle.close()
        let exactSource = try await RemoteHandoff.prepare(.markdown(exact))
        #expect(exactSource.byteCount == RemoteHandoff.maximumByteCount)

        let over = directory.url.appendingPathComponent("over.md")
        FileManager.default.createFile(atPath: over.path, contents: nil)
        let overHandle = try FileHandle(forWritingTo: over)
        try overHandle.truncate(atOffset: UInt64(RemoteHandoff.maximumByteCount + 1))
        try overHandle.close()

        let folder = directory.url.appendingPathComponent("folder.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let fifo = directory.url.appendingPathComponent("pipe.md")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let symlink = directory.url.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: exact)
        let unsupported = directory.url.appendingPathComponent("notes.txt")
        try Data().write(to: unsupported)

        for url in [
            directory.url.appendingPathComponent("missing.md"), folder, fifo, symlink, unsupported, over,
        ] {
            await #expect(throws: RemoteHandoff.Failure.sourceUnavailable) {
                try await RemoteHandoff.prepare(.markdown(url))
            }
        }
        await #expect(throws: RemoteHandoff.Failure.sourceUnavailable) {
            try await RemoteHandoff.prepare(.png(Data(count: RemoteHandoff.maximumByteCount + 1)))
        }
        await #expect(throws: RemoteHandoff.Failure.sourceUnavailable) {
            try await RemoteHandoff.prepare(.tiff(Data(count: RemoteHandoff.maximumByteCount + 1)))
        }
    }

    @Test("source replacement after confirmation is rejected by descriptor identity")
    func changedSourceIsRejected() async throws {
        let directory = try TemporaryDirectory(prefix: "handoff-source")
        let url = directory.url.appendingPathComponent("notes.md")
        try Data("old".utf8).write(to: url)
        let source = try await RemoteHandoff.prepare(.markdown(url))
        try FileManager.default.removeItem(at: url)
        try Data("new".utf8).write(to: url)
        #expect(throws: RemoteHandoff.Failure.sourceUnavailable) {
            try source.openValidated()
        }
    }

    @Test("window-less confirmation aborts without presenting an app-modal alert")
    func windowlessConfirmationAborts() async throws {
        let remote = try #require(RemoteTarget(parsing: "me@example"))
        let confirmed = await RemoteHandoff.confirmationProvider(
            remote,
            "notes.md",
            "~/.awesomux/handoffs/session-1/",
            nil
        )
        #expect(!confirmed)
    }

    @Test("receipt validation rejects malformed, unsafe, and wrong-directory paths")
    func receiptValidation() throws {
        let sessionID = try #require(TerminalSessionID(rawValue: "session-1"))
        let expected = "/home/me/.awesomux/handoffs/session-1/file.md"
        #expect(receipt(path: expected, bytes: 3, sessionID: sessionID) == expected)
        #expect(receipt(path: "/home/me/.awesomux/handoffs/session-1/a/../file.md", bytes: 3, sessionID: sessionID) == expected)

        let rejected = [
            "relative.md",
            "/home/me/.awesomux/handoffs/session-1",
            "/home/me/.awesomux/handoffs/session-10/file.md",
            "/home/me/.awesomux/handoffs/other/file.md",
            "/home/me/.awesomux/handoffs/session-1/evil\u{202e}.md",
            "/home/me/.awesomux/handoffs/session-1/evil\n.md",
        ]
        for path in rejected {
            #expect(receipt(path: path, bytes: 3, sessionID: sessionID) == nil)
        }
        #expect(receipt(path: expected, bytes: 4, sessionID: sessionID) == nil)
        #expect(
            RemoteHandoff.validatedReceiptPath(
                Data(#"{"path":"/home/me/.awesomux/handoffs/session-1/file.md","bytes":3} {}"#.utf8),
                remoteHome: "/home/me", sessionID: sessionID, expectedBytes: 3
            ) == nil)
        #expect(
            RemoteHandoff.validatedReceiptPath(
                Data(repeating: 0x20, count: RemoteHandoff.maximumReceiptByteCount + 1),
                remoteHome: "/home/me", sessionID: sessionID, expectedBytes: 3
            ) == nil)
    }
}
