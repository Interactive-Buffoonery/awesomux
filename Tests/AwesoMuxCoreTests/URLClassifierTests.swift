import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("URLClassifier")
struct URLClassifierTests {

    @Test(arguments: [
        "https://example.com/path?q=1",
        "http://example.com",
        "mailto:foo@example.com",
        "mailto:foo@example.com?subject=",
        "https://\u{044F}\u{043D}\u{0434}\u{0435}\u{043A}\u{0441}.\u{0440}\u{0444}/",
        "https://\u{65E5}\u{672C}\u{8A9E}.jp/",
        "https://\u{044F}\u{043D}\u{0434}\u{0435}\u{043A}\u{0441}-2.\u{0440}\u{0444}/",
        "https://\u{044F}\u{043D}\u{0434}\u{0435}\u{043A}\u{0441}.com/",
        "https://xn--80adxhks.com/",
        "https://\u{043E}\u{0441}\u{044C}.com/",
        "https://\u{044F}.com/",
        "https://\u{043C}\u{043E}\u{0441}\u{043A}\u{0432}\u{0430}.com/",
        "mailto:foo@example.com?in-reply-to=abc",
        "HTTPS://example.com",
        "https://example.com/caf%C3%A9/menu.pdf",
        "http://localhost:3000/",
        "http://192.0.2.1/admin",
        "http://[::1]/admin",
    ])
    func opensDirect(rawURL: String) throws {
        #expect(URLClassifier.classify(try #require(URL(string: rawURL))) == .openDirect)
    }

    @Test(arguments: Self.blockedURLs)
    private func blocks(scenario: BlockedURL) throws {
        let rawURL = scenario.rawURL
        let expected = scenario.expected
        let delimiter = scenario.delimiter
        let decision = URLClassifier.classify(try #require(URL(string: rawURL)))
        guard case let .blockConfirm(reason, displayHost, punycodeHost) = decision else {
            Issue.record("expected confirmation for \(rawURL)"); return
        }
        #expect(reason == expected)
        if let delimiter { #expect(displayHost?.contains(delimiter) == true) }
        if expected == .mailtoWithParameters || expected == .disallowedScheme {
            #expect(displayHost == nil)
            #expect(punycodeHost == nil)
        }
    }

    private struct BlockedURL {
        let rawURL: String
        let expected: URLClassifier.BlockReason
        let delimiter: String?
    }

    private static let blockedURLs: [BlockedURL] = [
        BlockedURL(rawURL: "https://p\u{0430}ypal.com/login", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{A7CA}\u{0430}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://xn--a.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://good.xn--a.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0430}\u{0440}\u{0440}\u{04CF}\u{0435}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(
            rawURL: "https://\u{0430}\u{0440}\u{0440}\u{04CF}\u{0435}.\u{043C}\u{043E}\u{0441}\u{043A}\u{0432}\u{0430}/",
            expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0475}\u{0456}\u{0455}\u{0430}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://xn--80a7ec7j.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0430}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0441}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0501}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0435}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{04BB}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0456}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0458}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{04CF}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{043E}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0440}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{051B}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0455}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0475}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{051D}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0445}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0443}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0441}\u{043E}\u{0441}\u{043E}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0430}\u{0440}\u{0435}-2.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://\u{0410}\u{0420}\u{0420}\u{04C0}\u{0415}.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "mailto:victim@example.com?body=Please%20click%20here", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "mailto:foo@example.com?subject=Urgent", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "mailto:foo@example.com?cc=spy@evil.example", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "mailto:foo@example.com?bcc=spy@evil.example", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "file:///etc/passwd", expected: .disallowedScheme, delimiter: nil),
        BlockedURL(rawURL: "javascript:alert(1)", expected: .disallowedScheme, delimiter: nil),
        BlockedURL(rawURL: "vscode://settings/sync", expected: .disallowedScheme, delimiter: nil),
        BlockedURL(rawURL: "https://user:pass@example.com/", expected: .embeddedUserInfo, delimiter: nil),
        BlockedURL(rawURL: "https:///path", expected: .missingHost, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/path/\u{202E}gnp.exe", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/login\u{200B}suffix", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "mailto:?to=victim@example.com", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "mailto:foo@example.com?SUBJECT=Urgent", expected: .mailtoWithParameters, delimiter: nil),
        BlockedURL(rawURL: "https://:secret@evil.example/", expected: .embeddedUserInfo, delimiter: nil),
        BlockedURL(rawURL: "https://exa%0Ample.com/", expected: .nonAsciiHost, delimiter: nil),
        BlockedURL(rawURL: "https://paypal.com%40evil.example/", expected: .nonAsciiHost, delimiter: "@"),
        BlockedURL(rawURL: "https://exa%2Fmple.com/", expected: .nonAsciiHost, delimiter: "/"),
        BlockedURL(rawURL: "https://exa%3Fmple.com/", expected: .nonAsciiHost, delimiter: "?"),
        BlockedURL(rawURL: "https://exa%23mple.com/", expected: .nonAsciiHost, delimiter: "#"),
        BlockedURL(rawURL: "https://exa%5Bmple.com/", expected: .nonAsciiHost, delimiter: "["),
        BlockedURL(rawURL: "https://exa%5Dmple.com/", expected: .nonAsciiHost, delimiter: "]"),
        BlockedURL(rawURL: "https://example.com/path%0Aspoof", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/a\u{2028}b", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/a\u{2029}b", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/search?q=value\u{202E}", expected: .pathHasUnsafeCodepoints, delimiter: nil),
        BlockedURL(rawURL: "https://example.com/page#section\u{200B}", expected: .pathHasUnsafeCodepoints, delimiter: nil),
    ]

    @Test(arguments: [
        ("https://\u{0440}aypal.com/login", nil),
        ("https://xn--aypal-58d.com/login", "xn--aypal-58d.com"),
        ("https://xn--80ak6aa92e.com/", nil),
    ])
    func confirmationHostForms(rawURL: String, expectedPunycode: String?) throws {
        let decision = URLClassifier.classify(try #require(URL(string: rawURL)))
        guard case let .blockConfirm(reason, displayHost, punycodeHost) = decision else { Issue.record("expected confirmation"); return }
        #expect(reason == .nonAsciiHost)
        #expect(displayHost?.unicodeScalars.contains(where: { $0.value > 0x7F }) == true)
        #expect(punycodeHost?.contains("xn--") == true)
        #expect(punycodeHost != displayHost)
        if let expectedPunycode { #expect(punycodeHost == expectedPunycode) }
    }

    @Test("HTTPS with userinfo blocks (classic user@host phishing)")
    func userinfoPhishingBlocks() throws {
        // The classic disguise: visible prefix says paypal, real host is evil.
        let url = try #require(URL(string: "https://www.paypal.com@evil.example/login"))
        let decision = URLClassifier.classify(url)
        guard case let .blockConfirm(reason, displayHost, _) = decision else {
            Issue.record("Expected blockConfirm, got \(decision)")
            return
        }
        #expect(reason == .embeddedUserInfo)
        #expect(displayHost == "evil.example")
    }

}
