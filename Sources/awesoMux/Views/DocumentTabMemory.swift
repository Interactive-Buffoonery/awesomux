import AwesoMuxCore
import Foundation
import Observation

/// Session-memory for the document tab strip: scroll anchor, copy-mode state,
/// and fold state per open tab, shared by the strip and companion viewers.
///
/// Only the most recently completed render is retained. Remounting that tab
/// can paint immediately while re-reading the file in the background; other
/// tabs rebuild from disk and restore their lightweight navigation state.
/// This bounds retained rendered documents to one per group regardless of
/// how many tabs are open, without estimating attributed-run memory costs.
///
/// Every entry is keyed by tab id AND pinned to the tab's standardized file
/// path: the inline Files browser replaces a tab's file in place (same id, new
/// URL), and serving the old file's render or scroll offset there would show
/// wrong content. Reads validate the path; `prune(keeping:)` drops entries
/// whose tab is gone or whose file changed.
///
/// Also holds each tab's collapsed branch-diff section keys — session-only,
/// never persisted, and pinned to the same path as everything else here.
struct DocumentTabMemory {
    struct Render {
        private enum Seed {
            case rendered(RenderedDocument)
            case rejected(DocumentURLValidator.Rejection)
            case readError(String)
        }

        private let seed: Seed
        let sectionIndex: BranchDiffSectionIndex?

        init(
            loadResult: DocumentLoader.LoadResult,
            renderedDoc: RenderedDocument?,
            sectionIndex: BranchDiffSectionIndex? = nil
        ) {
            switch loadResult {
            case .loaded:
                guard let renderedDoc else {
                    preconditionFailure("A successful document load must have a rendered document")
                }
                seed = .rendered(renderedDoc)
            case let .rejected(reason):
                seed = .rejected(reason)
            case let .readError(message):
                seed = .readError(message)
            }
            self.sectionIndex = sectionIndex
        }

        var loadResult: DocumentLoader.LoadResult {
            switch seed {
            case let .rendered(document):
                // The conflict-safe file snapshot is only meaningful during a
                // live load. The cached document bridges the remount until the
                // background load supplies one again.
                .loaded(source: document.source, snapshot: nil)
            case let .rejected(reason):
                .rejected(reason)
            case let .readError(message):
                .readError(message)
            }
        }

        var renderedDoc: RenderedDocument? {
            guard case let .rendered(document) = seed else { return nil }
            return document
        }
    }

    private struct Entry {
        let sourcePath: String
        var render: Render?
        var scrollAnchor: Int?
        var pullRequestScroll: PullRequestScroll?
        var annotationDraft: DocumentPaneView.AnnotationDraft?
        var collapsedSections: Set<String> = []
        var isCopyMode = false
    }

    private var entries: [DocumentPane.ID: Entry] = [:]

    struct ReaderViewport {
        let offset: CGFloat
        let checksExpanded: Bool
        let discussionExpanded: Bool
    }

    struct PullRequestScroll {
        var reader: ReaderViewport?
        var changes: PublishedChangesView.Viewport?
    }

    func render(for tab: DocumentPane) -> Render? {
        entry(for: tab)?.render
    }

    func scrollAnchor(for tab: DocumentPane) -> Int? {
        entry(for: tab)?.scrollAnchor
    }

    func pullRequestScroll(for tab: DocumentPane) -> PullRequestScroll? {
        entry(for: tab)?.pullRequestScroll
    }

    mutating func storePullRequestScroll(_ scroll: PullRequestScroll, for tab: DocumentPane) {
        guard scroll.reader != nil || scroll.changes != nil else { return }
        var entry = matchingOrFresh(for: tab)
        entry.pullRequestScroll = PullRequestScroll(
            reader: scroll.reader ?? entry.pullRequestScroll?.reader,
            changes: scroll.changes ?? entry.pullRequestScroll?.changes
        )
        entries[tab.id] = entry
    }

    /// An ordinary tab switch reopens a pull request at its section, not at
    /// the offset saved when it last moved in or out of side by side.
    mutating func clearPullRequestScroll(for tab: DocumentPane) {
        entries[tab.id]?.pullRequestScroll = nil
    }

    mutating func storeAnnotationDraft(_ draft: DocumentPaneView.AnnotationDraft, for tab: DocumentPane) {
        var entry = matchingOrFresh(for: tab)
        entry.annotationDraft = draft
        entries[tab.id] = entry
    }

    mutating func takeAnnotationDraft(for tab: DocumentPane) -> DocumentPaneView.AnnotationDraft? {
        guard let draft = entry(for: tab)?.annotationDraft else { return nil }
        entries[tab.id]?.annotationDraft = nil
        return draft
    }

    func collapsedSections(for tab: DocumentPane) -> Set<String> {
        // The struct is torn down or re-pointed on a workspace switch; the
        // registry is what makes twenty folded files still folded on return.
        entry(for: tab)?.collapsedSections
            ?? FoldRegistry.shared.keys(for: tab.id, path: tab.fileURL.standardizedFileURL.path)
    }

    func sectionIndex(for tab: DocumentPane) -> BranchDiffSectionIndex? {
        entry(for: tab)?.render?.sectionIndex
    }

    mutating func setCollapsedSections(_ keys: Set<String>, for tab: DocumentPane) {
        var entry = matchingOrFresh(for: tab)
        entry.collapsedSections = keys
        entries[tab.id] = entry
        FoldRegistry.shared.store(keys, for: tab.id, path: entry.sourcePath)
    }

    mutating func toggleSection(_ key: String, for tab: DocumentPane) {
        var keys = collapsedSections(for: tab)
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        setCollapsedSections(keys, for: tab)
    }

    func isCopyMode(for tab: DocumentPane) -> Bool {
        entry(for: tab)?.isCopyMode ?? false
    }

    /// Keeps renders only for mounted tabs; side by side mounts two.
    mutating func storeRender(_ render: Render, for tab: DocumentPane, mountedTabIDs: Set<DocumentPane.ID>) {
        for id in entries.keys where id != tab.id && !mountedTabIDs.contains(id) {
            entries[id]?.render = nil
        }
        var entry = matchingOrFresh(for: tab)
        entry.render = render
        entries[tab.id] = entry
    }

    /// `nil` clears the anchor — a tab left scrolled to the top should reopen
    /// at the top, not at a stale offset.
    mutating func storeScrollAnchor(_ anchor: Int?, for tab: DocumentPane) {
        var entry = matchingOrFresh(for: tab)
        entry.scrollAnchor = anchor
        entries[tab.id] = entry
    }

    mutating func storeCopyMode(_ isCopyMode: Bool, for tab: DocumentPane) {
        var entry = matchingOrFresh(for: tab)
        entry.isCopyMode = isCopyMode
        entries[tab.id] = entry
    }

    /// Drops entries whose tab id is no longer present or whose tab now shows
    /// a different file (in-place replace).
    mutating func prune(keeping tabs: [DocumentPane]) {
        let paths = Dictionary(
            tabs.map { ($0.id, $0.fileURL.standardizedFileURL.path) },
            uniquingKeysWith: { first, _ in first }
        )
        entries = entries.filter { id, entry in paths[id] == entry.sourcePath }
    }

    private func entry(for tab: DocumentPane) -> Entry? {
        guard let entry = entries[tab.id],
              entry.sourcePath == tab.fileURL.standardizedFileURL.path
        else {
            return nil
        }
        return entry
    }

    private func matchingOrFresh(for tab: DocumentPane) -> Entry {
        if let entry = entry(for: tab) { return entry }
        let path = tab.fileURL.standardizedFileURL.path
        var fresh = Entry(sourcePath: path)
        fresh.collapsedSections = FoldRegistry.shared.keys(for: tab.id, path: path)
        return fresh
    }
}

/// Process-lifetime home for fold state, keyed by tab id and pinned to the
/// tab's path like every `DocumentTabMemory` entry. `DocumentTabMemory` is
/// `@State` on the group view, which SwiftUI tears down or re-points on a
/// workspace switch, and a user who folded twenty files expects them folded
/// when they come back. Renders and scroll anchors deliberately stay with the
/// view (they are large and cheap to rebuild); a set of keys is neither.
///
/// Never pruned. A closed tab's id never comes back, so stale entries
/// retain a few strings for the process lifetime.
final class FoldRegistry: @unchecked Sendable {
    static let shared = FoldRegistry()

    private let lock = NSLock()
    private var folds: [DocumentPane.ID: (path: String, keys: Set<String>)] = [:]

    func keys(for id: DocumentPane.ID, path: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = folds[id], entry.path == path else { return [] }
        return entry.keys
    }

    func store(_ keys: Set<String>, for id: DocumentPane.ID, path: String) {
        lock.lock()
        defer { lock.unlock() }
        folds[id] = (path, keys)
    }
}

@MainActor
@Observable
final class WorkspaceDocumentMemory {
    var tabs = DocumentTabMemory()
    /// The document mounted in each position, keyed by `isCompanion`. A document
    /// behind a selected shell tab stays mounted, so the selection can't stand in.
    @ObservationIgnored var mountedTabIDs: [Bool: DocumentPane.ID] = [:]

    @ObservationIgnored private var issues: [DocumentPane.ID: IssuePresentation] = [:]

    func issue(for tab: DocumentPane, identity: IssueIdentity) -> IssuePresentation {
        if let existing = issues[tab.id], existing.identity == identity { return existing }
        let model = IssuePresentation(identity: identity)
        issues[tab.id] = model
        return model
    }

    func pruneIssues(keeping tabs: [DocumentPane]) {
        let current = Dictionary(uniqueKeysWithValues: tabs.compactMap { tab in tab.issueIdentity.map { (tab.id, $0) } })
        issues = issues.filter { current[$0.key] == $0.value.identity }
    }
}
