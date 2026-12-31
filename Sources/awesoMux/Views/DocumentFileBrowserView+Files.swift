import AwesoMuxCore
import DesignSystem
import SwiftUI

extension DocumentFileBrowserView {
    /// `onOpen` replaces the document tab in place, destroying the current
    /// file's association and scroll context before the pane discovers it
    /// can't render the new one. Anything that would be rejected must be
    /// reported *instead of* opening, not after.
    @MainActor
    func open(_ entry: MarkdownFileEntry) {
        guard let message = Self.refusalMessage(forOpening: entry.url) else {
            refusal = nil
            onOpen(entry.url)
            return
        }
        refusal = message
        // The notice is a visual change with no focus move, so VoiceOver would
        // otherwise report nothing at all for a click that did nothing.
        TerminalAccessibilityAnnouncer.announce(message, priority: .high)
    }

    /// Re-stats `url` at click time and returns the reason it can't be opened.
    ///
    /// The enumerated size is a snapshot: agent-written documents grow between
    /// the listing and the click, which is exactly the race the cap makes
    /// routine. Only size is checked — the enumerator already filters by
    /// extension and yields local file URLs.
    static func refusalMessage(forOpening url: URL) -> String? {
        // `FileManager`, not `url.resourceValues(forKeys:)`: a URL caches the
        // resource values it has already been asked for, so re-reading through
        // it can hand back the enumeration-time size — the exact staleness this
        // check exists to defeat.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue
        guard DocumentURLValidator.reject(url, fileSize: size) == .tooLarge else { return nil }
        let quoted = "\u{201C}\(url.lastPathComponent)\u{201D}"
        // Deliberately the same sentence the document pane uses for the same
        // rejection, so the two surfaces share one catalog entry and one
        // wording.
        return String(
            localized: "Can't open \(quoted): file exceeds the \(DocumentURLValidator.maxFileSizeMegabytes) MB size limit.",
            comment: "Document pane error; first placeholder is the quoted file name, second is the cap in whole megabytes")
    }

    /// Built here rather than in the row so the size state a sighted user reads
    /// off the marker is provably the same state VoiceOver speaks.
    static func fileRowAccessibilityLabel(entry: MarkdownFileEntry, isCurrent: Bool) -> String {
        if entry.exceedsSizeCap {
            let size = formattedSize(entry.fileSizeBytes)
            let cap = DocumentURLValidator.maxFileSizeMegabytes
            return String(
                localized: "Too large to open, \(size), over the \(cap) MB limit, \(entry.relativePath)",
                comment:
                    "VoiceOver label for a Markdown file the viewer can't open; placeholders are the file size, the cap in whole megabytes, and the path"
            )
        }
        if isCurrent {
            return "Current document, \(entry.relativePath)"
        }
        return "Open \(entry.relativePath)"
    }

    static func formattedSize(_ bytes: Int?) -> String {
        guard let bytes else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func rootURL(
        in session: TerminalSession,
        associatedWith terminalPaneID: TerminalPane.ID?
    ) -> URL? {
        let targetPane = sourcePane(in: session, associatedWith: terminalPaneID)
        guard
            let targetPane,
            ExecutionContext(plan: targetPane.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed
        else {
            return nil
        }
        if let directory = WorkingDirectoryValidator.firstValidatedReportedDirectory(from: [
            targetPane.workingDirectory
        ]) {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        guard
            let activePane = session.layout.pane(id: session.activePaneID),
            ExecutionContext(plan: activePane.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed,
            let directory = WorkingDirectoryValidator.firstValidatedReportedDirectory(from: [session.workingDirectory])
        else {
            return nil
        }
        return URL(fileURLWithPath: directory, isDirectory: true)
    }

    static func sourcePane(
        in session: TerminalSession,
        associatedWith terminalPaneID: TerminalPane.ID?
    ) -> TerminalPane? {
        terminalPaneID.flatMap { session.layout.pane(id: $0) }
            ?? session.layout.pane(id: session.activePaneID)
    }

    @MainActor
    func reloadFiles(rootURL: URL?) async {
        let loadID = UUID()
        activeLoadID = loadID
        refusal = nil

        guard let rootURL else {
            files = []
            currentDirectory = ""
            isLoading = false
            activeLoadID = nil
            return
        }

        isLoading = true
        currentDirectory = ""
        let loadedFiles = await Task.detached(priority: .userInitiated) {
            MarkdownFileEnumerator.enumerate(root: rootURL)
        }.value

        guard activeLoadID == loadID else { return }
        defer {
            if activeLoadID == loadID {
                isLoading = false
                activeLoadID = nil
            }
        }
        guard !Task.isCancelled else { return }
        files = loadedFiles
    }
}

struct DocumentFileBrowserDirectoryRow: View {
    let directory: MarkdownDirectoryEntry
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.awAccent) private var accentResolver

    private var accentColor: Color { Color.awesoMux.accent(accentResolver.accent) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(accentColor)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(directory.name)
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                        .lineLimit(1)
                    Text(directory.relativePath)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.awesoMux.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovering ? Color.awesoMux.surface.hover : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Open folder \(directory.relativePath)")
    }
}

struct DocumentFileBrowserFileRow: View {
    let entry: MarkdownFileEntry
    let isCurrent: Bool
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.awAccent) private var accentResolver

    private var accentColor: Color { Color.awesoMux.accent(accentResolver.accent) }
    private var accentSoftColor: Color { Color.awesoMux.accentSoft(accentResolver.accent) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: isCurrent ? "doc.text.fill" : "doc.text")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isCurrent ? accentColor : Color.awesoMux.text3)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.fileName)
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                        .lineLimit(1)
                    Text(entry.relativePath)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                // Shown rather than filtered out: a user who can't find their
                // file has no error to read, which is worse than a clear one.
                if entry.exceedsSizeCap {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(DocumentFileBrowserView.formattedSize(entry.fileSizeBytes))
                            .awFont(AwFont.Mono.meta)
                    }
                    .foregroundStyle(Color.awesoMux.status.needs)
                    .accessibilityHidden(true)
                }

                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
    }

    private var rowBackground: Color {
        if isCurrent {
            return accentSoftColor.opacity(isHovering ? 0.85 : 0.58)
        }
        return isHovering ? Color.awesoMux.surface.hover : Color.clear
    }

    var accessibilityLabel: String {
        DocumentFileBrowserView.fileRowAccessibilityLabel(entry: entry, isCurrent: isCurrent)
    }
}

struct DocumentFileBrowserEmptyState: View {
    let systemImage: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Color.awesoMux.text3)
            Text(title)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
            if !detail.isEmpty {
                Text(detail)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
