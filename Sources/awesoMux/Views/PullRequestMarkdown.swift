import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Provider content is rendered to native text. The Markdown builder emits
/// only image alt text and cannot load HTML, image data, or link previews.
struct PullRequestMarkdown: View {
    let source: String
    let trustedHost: String?

    @Environment(\.awTextScale) private var textScale
    @Environment(\.awUIFont) private var uiFont
    @Environment(\.openURL) private var openURL
    @State private var rendered: [RenderedPart] = []
    @State private var renderedSource: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if renderedSource == source {
                ForEach(rendered.indices, id: \.self) { index in
                    let part = rendered[index]
                    if let disclosure = part.disclosure {
                        DisclosureGroup(disclosure) { selectableText(part.text).padding(.top, 6) }
                    } else {
                        selectableText(part.text)
                    }
                }
            } else {
                selectableText(AttributedString(source))
            }
        }
        .awFont(AwFont.Interface.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(
            \.openURL,
            SwiftUI.OpenURLAction { url in
                guard safeLink(url) else { return .discarded }
                openURL(url)
                return .handled
            }
        )
        .task(id: RenderKey(source: source, host: trustedHost, scale: textScale, font: uiFont)) {
            let markdown = source
            let worker = Task.detached(priority: .userInitiated) {
                Self.markdownParts(markdown).map {
                    MarkdownRuns(disclosure: $0.disclosure, runs: AttributedMarkdownBuilder.build($0.text).runs)
                }
            }
            let parts = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            rendered = parts.map { RenderedPart(disclosure: $0.disclosure, text: text(from: $0.runs)) }
            renderedSource = source
        }
    }

    private func selectableText(_ content: AttributedString) -> some View {
        Text(content)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct RenderedPart {
        let disclosure: String?
        let text: AttributedString
    }

    private struct MarkdownRuns: Sendable {
        let disclosure: String?
        let runs: [RenderedRun]
    }

    /// Only top-level, attribute-free details with a single line summary are
    /// admitted. Everything else goes through the normal Markdown parser and
    /// never becomes an executable HTML tree.
    nonisolated static func markdownParts(_ source: String) -> [(disclosure: String?, text: String)] {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var parts: [(disclosure: String?, text: String)] = []
        var plainStart = 0
        var opening: Int?
        var summary: String?
        var fence: (marker: Character, count: Int)?
        for (index, line) in lines.enumerated() {
            let trimmed = line.drop(while: { $0 == " " })
            if consumeFence(trimmed, fence: &fence) { continue }
            if trimmed == "<details>", opening == nil {
                opening = index
                summary = nil
            } else if let start = opening, index == start + 1, trimmed.hasPrefix("<summary>"),
                trimmed.hasSuffix("</summary>"), trimmed.count >= 19
            {
                let title = trimmed.dropFirst(9).dropLast(10)
                if !title.contains("<"), !title.contains(">"), !title.isEmpty {
                    summary = String(title)
                }
            } else if trimmed == "</details>", let start = opening {
                if let summary {
                    if plainStart < start { parts.append((nil, lines[plainStart..<start].joined(separator: "\n"))) }
                    parts.append((summary, lines[(start + 2)..<index].joined(separator: "\n")))
                    plainStart = index + 1
                }
                opening = nil
            }
        }
        if plainStart < lines.count || parts.isEmpty {
            parts.append((nil, lines[plainStart...].joined(separator: "\n")))
        }
        return parts
    }

    nonisolated private static func consumeFence(_ trimmed: Substring, fence: inout (marker: Character, count: Int)?) -> Bool {
        if let marker = trimmed.first, marker == "`" || marker == "~" {
            let count = trimmed.prefix(while: { $0 == marker }).count
            if let existing = fence, existing.marker == marker, count >= existing.count,
                trimmed.dropFirst(count).allSatisfy(\.isWhitespace)
            {
                fence = nil
                return true
            }
            if fence == nil, count >= 3 { fence = (marker, count) }
        }
        return fence != nil
    }

    private struct RenderKey: Equatable {
        let source: String
        let host: String?
        let scale: Double
        let font: AwUIFontResolver
    }

    private func text(from runs: [RenderedRun]) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var segment = AttributedString(run.text)
            let spec: AwFont.FontSpec
            switch run.style {
            case .heading(let level):
                spec = AwFont.spec(level == 1 ? AwFont.Interface.sectionHead : .title)
            case .code, .diffLine:
                spec = AwFont.spec(AwFont.Mono.body)
            default:
                spec = run.monospaced ? AwFont.spec(AwFont.Mono.body) : AwFont.spec(AwFont.Interface.body)
            }
            var font = uiFont.face(atSize: spec.baseSize * AwTextScale.clamp(textScale), spec: spec)
            if let weight = spec.weight { font = font.weight(weight) }
            if run.bold { font = font.bold() }
            if run.italic { font = font.italic() }
            segment.font = font
            if run.strikethrough { segment.strikethroughStyle = .single }
            if let link = run.linkDestination.flatMap(URL.init(string:)), safeLink(link) {
                segment.link = link
            }
            result.append(segment)
        }
        return result
    }

    private func safeLink(_ url: URL) -> Bool {
        guard let trustedHost,
            let expected = URLComponents(string: "https://" + trustedHost),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        return components.scheme?.lowercased() == "https"
            && components.host?.caseInsensitiveCompare(expected.host ?? "") == .orderedSame
            && (components.port ?? 443) == (expected.port ?? 443)
            && components.user == nil && components.password == nil
    }
}
