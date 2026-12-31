import AwesoMuxCore
import DesignSystem
import SwiftUI

struct DocumentFileBrowserView: View {
    let rootURL: URL?
    let currentFileURL: URL?
    let onOpen: (URL) -> Void
    let onCancel: () -> Void
    let cancelLabel: String
    let noDirectoryDetail: String
    let focusRequestID: UUID?

    init(
        rootURL: URL?,
        currentFileURL: URL?,
        onOpen: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void,
        focusRequestID: UUID? = nil,
        cancelLabel: String = String(
            localized: "Back to document",
            comment: "Accessible label for returning from the Markdown file browser to its document"
        ),
        noDirectoryDetail: String = String(
            localized: "This document's terminal has not reported a local directory.",
            comment: "Empty-state detail shown when a document's associated terminal has no local directory"
        )
    ) {
        self.rootURL = rootURL
        self.currentFileURL = currentFileURL
        self.onOpen = onOpen
        self.onCancel = onCancel
        self.focusRequestID = focusRequestID
        self.cancelLabel = cancelLabel
        self.noDirectoryDetail = noDirectoryDetail
    }

    @State private var query = ""
    @State var files: [MarkdownFileEntry] = []
    @State var currentDirectory = ""
    @State var refusal: String?
    @State var isLoading = false
    @State private var refreshGeneration = 0
    @State var activeLoadID: UUID?
    @FocusState private var isSearchFocused: Bool
    @Environment(\.awAccent) private var accentResolver

    private var accentColor: Color { Color.awesoMux.accent(accentResolver.accent) }

    private var rootTaskID: String {
        "\(rootURL?.standardizedFileURL.path ?? "missing-root")#\(refreshGeneration)"
    }

    private var visibleHits: [MarkdownFileSearchHit] {
        MarkdownFileSearch.hits(in: files, query: query)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var directoryContents: MarkdownDirectoryContents {
        MarkdownDirectoryBrowser.contents(in: files, at: currentDirectory)
    }

    private var rootDisplayName: String {
        guard let rootURL else { return "Folder" }
        return rootURL.lastPathComponent.isEmpty ? rootURL.path : rootURL.lastPathComponent
    }

    private var refreshHelp: String {
        guard let rootURL else {
            return "Refresh Markdown files"
        }
        return "Refresh Markdown files in \(rootURL.path)"
    }

    var body: some View {
        let contents = rootURL != nil && !isSearching ? directoryContents : nil
        VStack(spacing: 0) {
            browserToolbar
            Rectangle()
                .fill(Color.awesoMux.border2.opacity(0.7))
                .frame(height: 0.5)
            if let refusal {
                refusalNotice(refusal)
                Rectangle()
                    .fill(Color.awesoMux.border2.opacity(0.45))
                    .frame(height: 0.5)
            }
            if contents != nil {
                directoryBar
                Rectangle()
                    .fill(Color.awesoMux.border2.opacity(0.45))
                    .frame(height: 0.5)
            }
            browserContent(contents: contents)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.awesoMux.surface.terminal)
        .task(id: rootTaskID) {
            await reloadFiles(rootURL: rootURL)
        }
        // A refusal names one file in one place; carrying it into a different
        // folder or a different search would attach it to whatever the user is
        // looking at now.
        .onChange(of: currentDirectory) { refusal = nil }
        .onChange(of: query) { refusal = nil }
        .onAppear { focusSearch(for: focusRequestID) }
        .onChange(of: focusRequestID) { _, requestID in
            focusSearch(for: requestID)
        }
        .accessibilityElement(children: .contain)
    }

    private func refusalNotice(_ message: String) -> some View {
        // The composited (opaque) tint keeps the notice legible under Reduce
        // Transparency, and its foreground is contrast-checked against that
        // exact composite rather than against the bare status color.
        let base = Color.awesoMux.surface.terminal
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.awesoMux.status.needs)
                .accessibilityHidden(true)
            Text(message)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.status.tintForeground(for: .needs, over: base))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.awesoMux.status.tintBackground(for: .needs, over: base))
        .accessibilityElement(children: .combine)
    }

    private var browserToolbar: some View {
        let parent = MarkdownDirectoryBrowser.parentRelativePath(for: currentDirectory)
        let navigationLabel =
            parent == nil
            ? cancelLabel : String(localized: "Parent folder", comment: "Navigate to the parent folder in the Markdown browser")
        return HStack(spacing: 8) {
            Button {
                if let parent {
                    query = ""
                    currentDirectory = parent
                } else {
                    onCancel()
                }
            } label: {
                Image(systemName: parent == nil ? "xmark" : "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.awesoMux.text2)
            .background(Color.awesoMux.surface.chrome2.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.awesoMux.border2.opacity(0.8), lineWidth: 0.5)
            }
            .help(navigationLabel)
            .accessibilityLabel(navigationLabel)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.awesoMux.text3)
                TextField("Search Markdown", text: $query)
                    .textFieldStyle(.plain)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text)
                    .accessibilityLabel("Search Markdown files")
                    .focused($isSearchFocused)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(Color.awesoMux.surface.chrome.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.awesoMux.border2.opacity(0.8), lineWidth: 0.5)
            }

            refreshButton

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Markdown files")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(DocumentPaneChrome.barBackground(edge: .bottom))
    }

    private var refreshButton: some View {
        Button {
            refreshGeneration += 1
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.awesoMux.text2)
        .background(Color.awesoMux.surface.chrome2.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.awesoMux.border2.opacity(0.8), lineWidth: 0.5)
        }
        .help(refreshHelp)
        .accessibilityLabel("Refresh Markdown files")
        .disabled(rootURL == nil || isLoading)
        .opacity(rootURL == nil ? 0.45 : 1)
    }
}

extension DocumentFileBrowserView {
    private func focusSearch(for requestID: UUID?) {
        guard let requestID else { return }
        isSearchFocused = false
        DispatchQueue.main.async {
            guard self.focusRequestID == requestID else { return }
            isSearchFocused = true
        }
    }

    private var directoryBar: some View {
        HStack(spacing: 6) {
            Button {
                currentDirectory = ""
            } label: {
                Label(rootDisplayName, systemImage: "folder")
                    .labelStyle(.titleAndIcon)
                    .awFont(AwFont.Mono.meta)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(currentDirectory.isEmpty ? accentColor : Color.awesoMux.text2)
            .help(rootURL?.path ?? rootDisplayName)
            .accessibilityLabel("Root folder \(rootDisplayName)")

            ForEach(MarkdownDirectoryBrowser.breadcrumbs(for: currentDirectory)) { crumb in
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.awesoMux.text3)
                    .accessibilityHidden(true)
                Button {
                    currentDirectory = crumb.relativePath
                } label: {
                    Text(crumb.name)
                        .awFont(AwFont.Mono.meta)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .foregroundStyle(crumb.relativePath == currentDirectory ? accentColor : Color.awesoMux.text2)
                .accessibilityLabel("Folder \(crumb.name)")
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.awesoMux.surface.chrome.opacity(0.42))
    }

    @ViewBuilder
    private func browserContent(contents: MarkdownDirectoryContents?) -> some View {
        if rootURL == nil {
            DocumentFileBrowserEmptyState(
                systemImage: "folder.badge.questionmark",
                title: "No directory",
                detail: noDirectoryDetail
            )
        } else if !isLoading && files.isEmpty {
            DocumentFileBrowserEmptyState(
                systemImage: "doc.text.magnifyingglass",
                title: "No Markdown files",
                detail: rootURL?.path ?? ""
            )
        } else if isSearching {
            searchResults
        } else if let contents {
            if contents.directories.isEmpty && contents.files.isEmpty {
                DocumentFileBrowserEmptyState(
                    systemImage: "folder",
                    title: "Empty folder",
                    detail: currentDirectory.isEmpty ? rootDisplayName : currentDirectory
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(contents.directories) { directory in
                            DocumentFileBrowserDirectoryRow(
                                directory: directory,
                                action: {
                                    currentDirectory = directory.relativePath
                                }
                            )
                        }
                        ForEach(contents.files, id: \.id) { entry in
                            DocumentFileBrowserFileRow(
                                entry: entry,
                                isCurrent: entry.url.standardizedFileURL
                                    == currentFileURL?.standardizedFileURL,
                                action: {
                                    open(entry)
                                }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder private var searchResults: some View {
        let hits = visibleHits
        if !isLoading && hits.isEmpty {
            DocumentFileBrowserEmptyState(
                systemImage: "magnifyingglass",
                title: "No matching files",
                detail: query
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(hits, id: \.entry.id) { hit in
                        DocumentFileBrowserFileRow(
                            entry: hit.entry,
                            isCurrent: hit.entry.url.standardizedFileURL
                                == currentFileURL?.standardizedFileURL,
                            action: {
                                open(hit.entry)
                            }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}
