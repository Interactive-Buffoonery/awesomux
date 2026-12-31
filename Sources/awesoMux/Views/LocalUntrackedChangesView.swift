import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct LocalUntrackedChangesView: View {
    let pane: TerminalPane
    let session: TerminalSession
    let cacheURL: URL

    @State private var loaded = false
    @State private var files: BranchChangesOpener.UntrackedFiles?
    @State private var selectedPath: String?
    @State private var preview: String?
    @State private var previewLoaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if selectedPath != nil {
                    Button("Back") { selectedPath = nil }
                }
                Text(selectedPath.map { UnifiedPatch.displayText($0) } ?? String(localized: "Untracked Files"))
                    .awFont(AwFont.Interface.title)
                    .accessibilityAddTraits(.isHeader)
            }

            if selectedPath != nil {
                if let preview {
                    ScrollView {
                        Text(preview)
                            .awFont(AwFont.Mono.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                } else if previewLoaded {
                    Text("Preview unavailable. This file may be binary, too large, or no longer untracked.")
                        .awFont(AwFont.Interface.body)
                } else {
                    ProgressView().accessibilityLabel("Loading preview")
                }
            } else if let files {
                if files.paths.isEmpty {
                    Text("No untracked files").awFont(AwFont.Interface.body)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(files.paths.enumerated()), id: \.offset) { _, path in
                                Button(UnifiedPatch.displayText(path)) { selectedPath = path }
                                    .awFont(AwFont.Mono.meta)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
                if files.isTruncated {
                    Text("Some untracked files are omitted.").awFont(AwFont.Interface.meta)
                }
            } else if loaded {
                Text("Untracked files are unavailable for this comparison.").awFont(AwFont.Interface.body)
            } else {
                ProgressView().accessibilityLabel("Loading untracked files")
            }
        }
        .padding()
        .frame(width: 340, alignment: .leading)
        .task(id: cacheURL) {
            files = await BranchChangesOpener().untrackedFiles(session: session, pane: pane, cacheURL: cacheURL)
            if !Task.isCancelled { loaded = true }
        }
        .task(id: selectedPath) {
            preview = nil
            previewLoaded = false
            guard let path = selectedPath else { return }
            let text = await BranchChangesOpener().untrackedPreview(
                path: path, session: session, pane: pane, cacheURL: cacheURL
            )
            guard !Task.isCancelled, selectedPath == path else { return }
            preview = text
            previewLoaded = true
        }
    }
}
