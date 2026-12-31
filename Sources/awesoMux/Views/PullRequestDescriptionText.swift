import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct PullRequestDescriptionText: View {
    let source: String
    let trustedHost: String?
    let search: DocumentSearch
    let onTextViewAvailable: ((NSTextView) -> Void)?
    @Binding var isRendered: Bool

    @Environment(\.awTextScale) private var scale
    @Environment(\.awUIFont) private var uiFont
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var parts: [Part] = []
    @State private var currentSource: String?
    @State private var expanded: Set<String> = []

    private struct Part: Sendable {
        let disclosure: String?
        let document: RenderedDocument
    }

    var body: some View {
        PullRequestDescriptionTextView(
            content: content,
            search: search,
            onTextViewAvailable: onTextViewAvailable,
            handleLink: handleLink
        )
        .onChange(of: currentSource == source, initial: true) { _, rendered in
            isRendered = rendered
        }
        .task(id: source) {
            let markdown = source
            let worker = Task.detached(priority: .userInitiated) {
                PullRequestMarkdown.markdownParts(markdown).map {
                    Part(disclosure: $0.disclosure, document: AttributedMarkdownBuilder.build($0.text))
                }
            }
            let value = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            parts = value
            currentSource = source
        }
    }

    private var content: NSAttributedString {
        // Resolve palette and type again when the app's environment changes.
        _ = colorScheme
        _ = contrast
        let color = NSColor(Color.awesoMux.text)
        let result = NSMutableAttributedString(string: "")
        let bodyFont = NSFont.systemFont(ofSize: AwFont.spec(AwFont.Interface.body).baseSize)
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .font: bodyFont]
        if currentSource != source {
            result.append(NSAttributedString(string: source, attributes: attributes))
        } else {
            for (index, part) in parts.enumerated() {
                if result.length > 0 { result.append(NSAttributedString(string: "\n\n", attributes: attributes)) }
                if let title = part.disclosure {
                    let key = disclosureKey(index, title)
                    let isExpanded = expanded.contains(key)
                    let url = URL(string: "awesomux-pr-disclosure:\(index)")!
                    result.append(
                        NSAttributedString(
                            string: "\(isExpanded ? "▾" : "▸") \(title)",
                            attributes: [.font: bodyFont, .link: url]
                        ))
                    if !isExpanded { continue }
                    result.append(NSAttributedString(string: "\n", attributes: attributes))
                }
                let markdown = NSMutableAttributedString(
                    attributedString:
                        MarkdownAttributedStringBuilder.attributedString(
                            for: part.document, textColor: color, allowsDocumentLinks: false
                        ))
                let range = NSRange(location: 0, length: markdown.length)
                markdown.enumerateAttribute(.link, in: range) { value, range, _ in
                    let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
                    if url.map(isSafeLink) != true { markdown.removeAttribute(.link, range: range) }
                }
                markdown.removeAttribute(.markID, range: range)
                result.append(markdown)
            }
        }
        result.enumerateAttribute(.font, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            let base = (value as? NSFont) ?? bodyFont
            let manager = NSFontManager.shared
            let font =
                uiFont.family.flatMap { family in
                    base.isFixedPitch ? nil : manager.convert(base, toFamily: family)
                } ?? base
            let size = min(base.pointSize, AwFont.spec(AwFont.Interface.title).baseSize)
            result.addAttribute(.font, value: manager.convert(font, toSize: size * AwTextScale.clamp(scale)), range: range)
        }
        return result
    }

    private func disclosureKey(_ index: Int, _ title: String) -> String { "\(index):\(title)" }

    private func handleLink(_ url: URL) {
        if url.scheme == "awesomux-pr-disclosure",
            let index = Int(url.absoluteString.dropFirst("awesomux-pr-disclosure:".count)), parts.indices.contains(index),
            let title = parts[index].disclosure
        {
            let key = disclosureKey(index, title)
            if !expanded.insert(key).inserted { expanded.remove(key) }
        } else if isSafeLink(url) {
            openURL(url)
        }
    }

    private func isSafeLink(_ url: URL) -> Bool {
        guard let trustedHost, let expected = URLComponents(string: "https://" + trustedHost),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        return components.scheme?.lowercased() == "https"
            && components.host?.caseInsensitiveCompare(expected.host ?? "") == .orderedSame
            && (components.port ?? 443) == (expected.port ?? 443)
            && components.user == nil && components.password == nil
    }
}

private struct PullRequestDescriptionTextView: NSViewRepresentable {
    let content: NSAttributedString
    let search: DocumentSearch
    let onTextViewAvailable: ((NSTextView) -> Void)?
    let handleLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SelectionAwareTextView {
        let view = SelectionAwareTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 20))
        view.isEditable = false
        view.isSelectable = true
        view.copiesPlainTextOnly = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.delegate = context.coordinator
        view.setAccessibilityRole(.textArea)
        view.setAccessibilityLabel(String(localized: "Pull request description"))
        let overlay = CommentBadgeOverlay(frame: view.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.annotationsInteractive = false
        view.addSubview(overlay)
        search.attach(to: view, overlay: overlay)
        onTextViewAvailable?(view)
        return view
    }

    func updateNSView(_ view: SelectionAwareTextView, context: Context) {
        view.isHidden = !context.environment.isEnabled
        context.coordinator.handleLink = handleLink
        guard let storage = view.textContentStorage?.textStorage, !storage.isEqual(to: content) else { return }
        let old = storage.string as NSString
        let new = content.string as NSString
        let selection = view.selectedRange()
        let restored = Self.selection(selection, from: old, to: new)
        view.textContentStorage?.performEditingTransaction {
            storage.setAttributedString(content)
        }
        view.setSelectedRange(restored)
        view.invalidateIntrinsicContentSize()
        search.documentChanged()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectionAwareTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let manager = nsView.textLayoutManager,
            let container = nsView.textContainer, let range = manager.textContentManager?.documentRange
        else { return nil }
        let size = NSSize(width: width, height: .greatestFiniteMagnitude)
        if container.size != size { container.size = size }
        manager.ensureLayout(for: range)
        return CGSize(width: width, height: max(18, ceil(manager.usageBoundsForTextContainer.maxY)))
    }

    private static func selection(_ range: NSRange, from old: NSString, to new: NSString) -> NSRange {
        guard range.location != NSNotFound, NSMaxRange(range) <= old.length else {
            return NSRange(location: 0, length: 0)
        }
        if NSMaxRange(range) <= new.length,
            old.substring(to: NSMaxRange(range)) == new.substring(to: NSMaxRange(range))
        {
            return range
        }
        let shifted = range.location + new.length - old.length
        if shifted >= 0, shifted <= new.length,
            old.substring(from: range.location) == new.substring(from: shifted)
        {
            return NSRange(location: shifted, length: range.length)
        }
        return NSRange(location: min(range.location, new.length), length: 0)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var handleLink: ((URL) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) {
                handleLink?(url)
            }
            return true
        }
    }
}
