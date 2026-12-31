import AppKit
import AwesoMuxConfig
import AwesoMuxTestSupport
import GhosttyKit
import Testing
@testable import awesoMux

/// Pure decoding tests for the borrowed confirm payload → dialog preview and
/// deliverable text. No shared state, so no serialization needed.
@Suite("Ghostty clipboard confirm payload decoding")
struct GhosttyClipboardConfirmPreviewTests {
    struct Representation: Sendable {
        let mime: String
        let bytes: [UInt8]?
        let len: Int?
    }

    /// Builds a `ghostty_clipboard_confirm_s` over C memory that stays valid
    /// for the duration of `body`, mirroring how libghostty owns the payload
    /// only for its callback duration. Empty data still has a nonnull pointer,
    /// matching the public header contract.
    private func withConfirm(
        _ representations: [Representation],
        _ body: (ghostty_clipboard_confirm_s) -> Void
    ) {
        var contents: [ghostty_clipboard_content_s] = []
        var mimeCopies: [UnsafeMutablePointer<CChar>] = []
        var dataBuffers: [UnsafeMutableRawPointer] = []
        defer {
            mimeCopies.forEach { free($0) }
            dataBuffers.forEach { $0.deallocate() }
        }

        for representation in representations {
            guard let mime = strdup(representation.mime) else {
                Issue.record("strdup failed")
                continue
            }
            mimeCopies.append(mime)
            let bytes = representation.bytes
            var dataPointer: UnsafePointer<CChar>
            do {
                let bytes = bytes ?? []
                let buffer = UnsafeMutableRawPointer.allocate(
                    byteCount: max(bytes.count, 1),
                    alignment: 1
                )
                dataBuffers.append(buffer)
                bytes.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress {
                        buffer.copyMemory(from: base, byteCount: source.count)
                    }
                }
                dataPointer = UnsafePointer(buffer.assumingMemoryBound(to: CChar.self))
            }
            contents.append(
                ghostty_clipboard_content_s(
                    mime: mime,
                    data: dataPointer,
                    len: representation.len ?? bytes?.count ?? 0
                )
            )
        }

        contents.withUnsafeBufferPointer { contentsBuffer in
            let confirm = ghostty_clipboard_confirm_s(
                contents: contentsBuffer.baseAddress,
                contents_len: contentsBuffer.count,
                available: nil,
                available_len: 0,
                name: nil,
                can_remember: false
            )
            body(confirm)
        }
    }

    struct PayloadCase: Sendable {
        let representations: [Representation]
        let preview: String
        let deliverable: String?
    }
    @Test(arguments: [
        PayloadCase(
            representations: [.init(mime: "text/plain", bytes: Array("rm -rf /".utf8), len: nil)], preview: "rm -rf /",
            deliverable: "rm -rf /"),
        PayloadCase(
            representations: [
                .init(mime: "image/png", bytes: [0x89, 0x50], len: nil), .init(mime: "text/plain", bytes: Array("hello".utf8), len: nil),
            ], preview: "hello",
            deliverable: "hello"),
        PayloadCase(
            representations: [
                .init(mime: "image/png", bytes: [0x89, 0x50, 0x4E], len: nil),
                .init(mime: "application/octet-stream", bytes: Array(repeating: 0, count: 12), len: nil),
            ],
            preview: "image/png (3 bytes)\napplication/octet-stream (12 bytes)", deliverable: nil),
        PayloadCase(
            representations: [.init(mime: "text/plain", bytes: [0xFF, 0xFE], len: nil)], preview: "text/plain (2 bytes)", deliverable: nil),
        PayloadCase(representations: [.init(mime: "text/plain", bytes: [], len: nil)], preview: "", deliverable: ""),
        PayloadCase(representations: [], preview: "", deliverable: nil),
    ])
    func payloadDecoding(testCase: PayloadCase) {
        withConfirm(testCase.representations) { confirm in
            let decoded = GhosttyRuntime.decodeClipboardConfirmPayload(from: confirm)
            #expect(decoded.preview == testCase.preview)
            #expect(decoded.deliverableText == testCase.deliverable)
        }
    }

}

/// The pure mime/list routing matrix for clipboard reads. If upstream ever
/// changes the mime strings it requests, these pin which shapes awesoMux
/// serves, lists, or refuses — a silent all-reads failure shows up here.
@Suite("Ghostty clipboard read routing")
struct GhosttyClipboardReadRoutingTests {
    struct ExpectedDelivery: Sendable {
        let deliverable: Bool
        let servesText: Bool
        let listsText: Bool
    }

    @Test(arguments: [
        (["text/plain"], false, "served payload", ExpectedDelivery(deliverable: true, servesText: true, listsText: false)),
        (["text/plain"], true, "served payload", ExpectedDelivery(deliverable: true, servesText: true, listsText: true)),
        (["image/png"], false, "served payload", ExpectedDelivery(deliverable: false, servesText: false, listsText: false)),
        (["image/png"], true, "served payload", ExpectedDelivery(deliverable: true, servesText: false, listsText: true)),
        ([], true, "served payload", ExpectedDelivery(deliverable: true, servesText: false, listsText: true)),
        ([], true, nil, ExpectedDelivery(deliverable: true, servesText: false, listsText: false)),
        (["text/plain"], false, nil, ExpectedDelivery(deliverable: false, servesText: false, listsText: false)),
        (
            ["image/png", "text/plain", "application/x-zsh"], false, "served payload",
            ExpectedDelivery(deliverable: true, servesText: true, listsText: false)
        ),
    ])
    func readRouting(mimes: [String], list: Bool, text: String?, expected: ExpectedDelivery) {
        let deliverable = expected.deliverable
        let servesText = expected.servesText
        let listsText = expected.listsText
        let delivery = GhosttyRuntime.planClipboardRead(requestedMimes: mimes, list: list, servableText: text)
        #expect(delivery.deliverable == deliverable)
        #expect(delivery.contents.map(\.mime) == (servesText ? ["text/plain"] : []))
        #expect(delivery.contents.first?.data == (servesText ? text.map { Data($0.utf8) } : nil))
        #expect(delivery.available == (listsText ? ["text/plain"] : []))
    }

}
