import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct LocalBranchChangesView<Legacy: View>: View {
    let pane: DocumentPane
    let session: TerminalSession
    let onFocusableView: (UnifiedPatchFindResponder) -> Void
    var isVisible = true
    @ViewBuilder let legacy: () -> Legacy

    @Environment(\.branchChangesRefresh) private var refreshAction
    @Environment(BranchChangesCoordinator.self) private var coordinator: BranchChangesCoordinator?
    @State private var result: LocalBranchChangesSnapshot.ReadResult?
    @State private var snapshot: LocalBranchChangesSnapshot?
    @State private var trackedPaths: TrackedPaths?
    @State private var refreshToken = 0
    @State private var automaticRefreshEnabled = false
    @State private var watchTask: Task<Void, Never>?
    @State private var requested = false
    @State private var debouncedBranchRecheck = false
    @State private var pendingAutomaticRefreshMayRecheck: Bool?
    @State private var automaticComparisonChanged = false
    @State private var failure: BranchChangesFailure?
    @State private var lastRead: Date?
    @State private var showUntracked = false

    private var comparison: BranchChangesComparison {
        pane.branchChangesIdentity?.baseRef == "HEAD" ? .workingTree : .branchAndEdits
    }

    private var target: TerminalPane? {
        guard case let .available(target) = session.layout.documentNudgeTarget(for: pane.id) else { return nil }
        return session.layout.pane(id: target.id)
    }

    private var busy: Bool {
        requested || target.map { coordinator?.refreshingPaneIDs.contains($0.id) == true } == true
    }

    private var worktreeWatch: WorktreeWatch? {
        guard isVisible, automaticRefreshEnabled, let target else { return nil }
        return WorktreeWatch(id: target.id, directory: target.workingDirectory)
    }

    private var trackedWatch: TrackedWatch? {
        guard let worktreeWatch, let trackedPaths, trackedPaths.cacheURL == pane.fileURL,
            let identity = pane.branchChangesIdentity, !trackedPaths.paths.isEmpty
        else { return nil }
        return TrackedWatch(worktree: worktreeWatch, identity: identity, files: trackedPaths)
    }

    var body: some View {
        Group {
            if let snapshot {
                UnifiedPatchView(
                    patch: snapshot.patch,
                    onFocusableView: onFocusableView,
                    toolbarLeading: AnyView(comparisonControls),
                    toolbarTrailing: AnyView(
                        HStack(spacing: 8) {
                            untrackedButton
                            refreshButton
                        }),
                    footerStatus: lastRead
                )
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let failure {
                        status(BranchChangesOpener.failureDescription(for: failure))
                    } else if case .unavailable = result {
                        status(String(localized: "The cached diff is unavailable. Showing the last comparison."))
                    }
                }
            } else {
                switch result {
                case .legacy:
                    legacy()
                case .unavailable:
                    VStack(spacing: 10) {
                        Text("This cached comparison is unavailable.")
                        refreshButton
                    }
                    .awFont(AwFont.UI.body)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .native, nil:
                    ProgressView()
                        .accessibilityLabel("Loading changes")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: CacheRead(url: pane.fileURL, token: refreshToken)) {
            let url = pane.fileURL
            let read = Task.detached(priority: .userInitiated) {
                let result = LocalBranchChangesSnapshot.load(url)
                let trackedPaths: TrackedPaths?
                if case let .native(snapshot) = result {
                    trackedPaths = TrackedPaths(cacheURL: url, patch: snapshot.patch)
                } else {
                    trackedPaths = nil
                }
                return (result, trackedPaths)
            }
            let (result, trackedPaths) = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled else { return }
            self.result = result
            self.trackedPaths = trackedPaths
            if case let .native(loaded) = result {
                snapshot = loaded
                lastRead = lastRead ?? Date()
            }
        }
        .task(id: pane.fileURL) {
            await watch([pane.fileURL]) { _ in refreshToken += 1 }
        }
        .task(id: worktreeWatch) {
            guard worktreeWatch != nil, automaticRefreshEnabled, NSApp.isActive, let target else { return }
            let session = session
            let model = await Task.detached(priority: .utility) {
                TerminalPathBarModel.make(pane: target, session: session)
            }.value
            guard !Task.isCancelled, automaticRefreshEnabled, NSApp.isActive,
                model.validatedRepoRootPath != nil, let head = model.gitHeadURL
            else { return }
            let index = head.deletingLastPathComponent().appendingPathComponent("index")
            await watch([head, index]) { url in scheduleRefresh(mayRecheck: url == head) }
        }
        .task(id: trackedWatch) {
            guard let trackedWatch, automaticRefreshEnabled, NSApp.isActive,
                let target, case .local = target.executionPlan
            else { return }
            let session = session
            let urls = await Task.detached(priority: .utility) {
                trackedWatch.urls(target: target, session: session)
            }.value
            guard !Task.isCancelled, automaticRefreshEnabled, NSApp.isActive, !urls.isEmpty else { return }
            await watch(urls, requiresRegularFileWithoutSymlinks: true) { _ in scheduleRefresh() }
        }
        .onChange(of: target?.workingDirectory) { _, _ in scheduleRefresh(mayRecheck: true) }
        .onChange(of: target?.shellActivity) { _, activity in
            if activity == .idle { scheduleRefresh() }
        }
        .onAppear { updateAutomaticRefresh(isVisible, refreshOnEnable: false) }
        .onChange(of: isVisible) { _, visible in
            updateAutomaticRefresh(visible)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateAutomaticRefresh(isVisible)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            updateAutomaticRefresh(false)
        }
        .onChange(of: busy) { _, isBusy in
            if !isBusy, let mayRecheck = pendingAutomaticRefreshMayRecheck {
                pendingAutomaticRefreshMayRecheck = nil
                scheduleRefresh(mayRecheck: mayRecheck)
            }
        }
        .onDisappear {
            updateAutomaticRefresh(false)
        }
    }

    private var comparisonControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                localBadge
                comparisonMenu
                baseLabel
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    localBadge
                    baseLabel
                }
                comparisonMenu
            }
        }
    }

    private var localBadge: some View {
        Text("Local")
            .awFont(AwFont.UI.label)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(Color.aw.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: AwRadius.chip))
    }

    private var comparisonMenu: some View {
        Menu(comparison.title) {
            Button(BranchChangesComparison.branchAndEdits.title) {
                refresh(.branchAndEdits, automatically: false)
            }
            Button(BranchChangesComparison.workingTree.title) {
                refresh(.workingTree, automatically: false)
            }
        }
        .awFont(AwFont.UI.label)
        .fixedSize()
        .disabled(busy || refreshAction == nil || target == nil)
    }

    @ViewBuilder
    private var baseLabel: some View {
        if let base = pane.branchChangesIdentity?.displayBaseRef {
            Text("vs \(base)")
                .awFont(AwFont.Mono.meta)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(-1)
                .help("vs \(base)")
        }
    }

    private var untrackedButton: some View {
        Button {
            showUntracked.toggle()
        } label: {
            Label("Untracked Files", systemImage: "doc.badge.plus")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help("Untracked Files")
        .disabled(target == nil)
        .popover(isPresented: $showUntracked) {
            if let target {
                LocalUntrackedChangesView(pane: target, session: session, cacheURL: pane.fileURL)
                    .id(WorktreeWatch(id: target.id, directory: target.workingDirectory))
            }
        }
    }

    private var refreshButton: some View {
        Button {
            refresh(comparison, automatically: false)
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .disabled(busy || refreshAction == nil || target == nil)
        .help(target == nil ? String(localized: "Refresh needs the original local terminal") : String(localized: "Refresh"))
    }
}

extension LocalBranchChangesView {

    private func status(_ text: String) -> some View {
        Text(text)
            .awFont(AwFont.UI.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.aw.surface.chrome)
    }

    private func updateAutomaticRefresh(_ visible: Bool, refreshOnEnable: Bool = true) {
        let enabled = visible && NSApp.isActive
        guard automaticRefreshEnabled != enabled else { return }
        automaticRefreshEnabled = enabled
        if enabled {
            if refreshOnEnable { scheduleRefresh(mayRecheck: true) }
        } else {
            watchTask?.cancel()
            watchTask = nil
            debouncedBranchRecheck = false
            pendingAutomaticRefreshMayRecheck = nil
        }
    }

    private func scheduleRefresh(mayRecheck: Bool = false) {
        guard automaticRefreshEnabled, isVisible, snapshot != nil, target != nil, NSApp.isActive,
            !automaticComparisonChanged || mayRecheck
        else { return }
        // A file event can extend the debounce but must not erase a HEAD change.
        debouncedBranchRecheck = debouncedBranchRecheck || mayRecheck
        watchTask?.cancel()
        watchTask = Task {
            do {
                try await ContinuousClock().sleep(for: .milliseconds(500))
            } catch { return }
            guard !Task.isCancelled else { return }
            let recheck = debouncedBranchRecheck
            debouncedBranchRecheck = false
            guard automaticRefreshEnabled, NSApp.isActive, !automaticComparisonChanged || recheck else { return }
            if busy {
                pendingAutomaticRefreshMayRecheck = recheck || pendingAutomaticRefreshMayRecheck == true
            } else {
                refresh(comparison, automatically: true)
            }
        }
    }

    private func refresh(_ comparison: BranchChangesComparison, automatically: Bool) {
        guard !busy, let target, let refreshAction else { return }
        requested = true
        if !automaticComparisonChanged { failure = nil }
        refreshAction.runComparison(
            target.id, pane.id, comparison, automatically ? pane.fileURL : nil,
            { error in
                failure = error
                if error == .automaticComparisonChanged {
                    automaticComparisonChanged = true
                }
            }
        ) { didApply in
            requested = false
            if didApply {
                automaticComparisonChanged = false
                failure = nil
                lastRead = Date()
            }
        }
    }

    private func watch(
        _ urls: [URL],
        requiresRegularFileWithoutSymlinks: Bool = false,
        changed: @escaping @MainActor (URL) -> Void
    ) async {
        let events = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(urls.count))
        let watchers = urls.map { url in
            DocumentFileWatcher(url: url, requiresRegularFileWithoutSymlinks: requiresRegularFileWithoutSymlinks) {
                events.continuation.yield(url)
            }
        }
        for watcher in watchers { watcher.start() }
        defer {
            for watcher in watchers { watcher.stop() }
            events.continuation.finish()
        }
        await withTaskCancellationHandler {
            for await url in events.stream {
                guard !Task.isCancelled else { return }
                changed(url)
            }
        } onCancel: {
            events.continuation.finish()
        }
    }

    private struct CacheRead: Equatable {
        let url: URL
        let token: Int
    }
}

private struct TrackedPaths: Hashable, Sendable {
    let cacheURL: URL
    let paths: [Data]

    init(cacheURL: URL, patch: UnifiedPatch) {
        self.cacheURL = cacheURL
        var found = Set<Data>()
        paths = patch.files.prefix(12).compactMap { file in
            // Keep hidden paths, including repository admin directories, out of this watch.
            guard let path = file.newPath, !path.contains("\0"), !path.contains("\u{FFFD}"),
                path.utf8.count < 1024,
                path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") })
            else { return nil }
            let bytes = Data(path.utf8)
            return found.insert(bytes).inserted ? bytes : nil
        }
    }
}

private struct TrackedWatch: Hashable, Sendable {
    let worktree: WorktreeWatch
    let identity: BranchChangesIdentity
    let files: TrackedPaths

    func urls(target: TerminalPane, session: TerminalSession) -> [URL] {
        let model = TerminalPathBarModel.make(pane: target, session: session)
        guard let path = model.validatedRepoRootPath, model.gitBranch == identity.gitBranch else { return [] }
        let key = BranchChangesOpener.cacheIdentityKey(
            validatedRepoRootPath: path, gitBranch: model.gitBranch, baseRef: identity.baseRef
        )
        let cache = GeneratedDocumentCache(
            cacheDirectoryURL: GeneratedDocumentCache.supportDirectoryURL(named: BranchChangesOpener.cacheDirectoryName),
            fileNameSuffix: BranchChangesOpener.fileNameSuffix
        )
        guard cache.fileURL(cacheIdentityKey: key).standardizedFileURL == files.cacheURL.standardizedFileURL else {
            return []
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        return files.paths.map { root.appending(path: String(decoding: $0, as: UTF8.self), directoryHint: .notDirectory) }
    }
}

private struct WorktreeWatch: Hashable, Sendable {
    let id: TerminalPane.ID
    let directory: String
}

private struct LocalUntrackedChangesView: View {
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
                    .awFont(AwFont.UI.title)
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
                        .awFont(AwFont.UI.body)
                } else {
                    ProgressView().accessibilityLabel("Loading preview")
                }
            } else if let files {
                if files.paths.isEmpty {
                    Text("No untracked files").awFont(AwFont.UI.body)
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
                    Text("Some untracked files are omitted.").awFont(AwFont.UI.meta)
                }
            } else if loaded {
                Text("Untracked files are unavailable for this comparison.").awFont(AwFont.UI.body)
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
