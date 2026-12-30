import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing

@testable import awesoMux

// MARK: - DocumentRevisionMonitorTests

/// Exercises `DocumentRevisionMonitor` (INT-782): background-tab revision
/// detection over real files and watchers, baseline semantics, self-write
/// suppression, reconcile-on-select, and announcement dedup.
///
/// The suite is @MainActor to match the monitor's isolation and the other
/// watcher-driven suites. All polls are bounded.
@MainActor
@Suite("DocumentRevisionMonitor", .serialized)
struct DocumentRevisionMonitorTests {

    private final class AnnouncementLog {
        var messages: [String] = []
    }

    /// Records that the watcher delivered a self-write and `selfWriteContext`
    /// took the suppression branch. Read on the MainActor only (the monitor and
    /// its `selfWriteContext` invocation are `@MainActor`), so a plain flag is
    /// safe. Lets a test gate on the self-write having actually processed —
    /// `process()` advances the baseline synchronously right after the closure
    /// returns — instead of a fixed sleep that can under-wait under contention.
    private final class SelfWriteProbe {
        var suppressed = false
    }

    /// Three lines; edits below append so exact +N counts are predictable.
    private static let baseContent = "line1\nline2\nline3"

    private func makeMonitor(log: AnnouncementLog) -> DocumentRevisionMonitor {
        let monitor = DocumentRevisionMonitor()
        monitor.announce = { log.messages.append($0) }
        monitor.selfWriteContext = { _, _ in nil }
        return monitor
    }

    /// Two-file fixture: tab A (selected) and tab B (background), both with
    /// baselines seeded through `cachedSource` as if the user had viewed them.
    private struct Fixture {
        let directory: TemporaryDirectory
        let tabA: DocumentPane
        let tabB: DocumentPane

        var urlB: URL { tabB.fileURL }
    }

    private func withFixture(
        body: @MainActor (Fixture, DocumentRevisionMonitor, AnnouncementLog) async throws -> Void
    ) async throws {
        let directory = try TemporaryDirectory(prefix: "DocumentRevisionMonitorTests")
        defer { withExtendedLifetime(directory) {} }

        let urlA = directory.url.appendingPathComponent("a.md")
        let urlB = directory.url.appendingPathComponent("b.md")
        try Self.baseContent.write(to: urlA, atomically: false, encoding: .utf8)
        try Self.baseContent.write(to: urlB, atomically: false, encoding: .utf8)

        let fixture = Fixture(
            directory: directory,
            tabA: DocumentPane(fileURL: urlA, title: "a.md"),
            tabB: DocumentPane(fileURL: urlB, title: "b.md")
        )
        let log = AnnouncementLog()
        let monitor = makeMonitor(log: log)
        monitor.sync(
            tabs: [fixture.tabA, fixture.tabB],
            selectedTabID: fixture.tabA.id,
            cachedSource: { _ in Self.baseContent }
        )
        // Give the vnode sources a tick to arm before the first edit.
        try await Task.sleep(nanoseconds: 50_000_000)

        try await body(fixture, monitor, log)
        monitor.stopAll()
    }

    private func exactDiff(
        _ indicator: DocumentRevisionIndicatorState.Indicator?
    ) -> LineDiffCount? {
        guard case let .exact(diff) = indicator?.revision else { return nil }
        return diff
    }
}

extension DocumentRevisionMonitorTests {
    // MARK: - Background detection

    @Test("successive background edits diff from the baseline, not edit-to-edit")
    func successiveEditsAccumulate() async throws {
        try await withFixture { fixture, monitor, log in
            try (Self.baseContent + "\nline4\nline5").write(
                to: fixture.urlB, atomically: true, encoding: .utf8)
            let recorded = await waitUntilEventually(deadline: .seconds(10)) {
                self.exactDiff(monitor.indicator(for: fixture.tabB)) != nil
            }
            #expect(recorded)
            #expect(exactDiff(monitor.indicator(for: fixture.tabB)) == LineDiffCount(added: 2, removed: 0))
            #expect(log.messages.count == 1)
            #expect(log.messages.first?.contains("b.md") == true)

            try (Self.baseContent + "\nline4\nline5\nline6").write(
                to: fixture.urlB, atomically: true, encoding: .utf8)
            let accumulated = await waitUntilEventually(deadline: .seconds(10)) {
                self.exactDiff(monitor.indicator(for: fixture.tabB))?.added == 3
            }
            #expect(accumulated, "second edit should count from the last version the user saw")
            #expect(exactDiff(monitor.indicator(for: fixture.tabB))?.removed == 0)
        }
    }

    @Test("first observation seeds the baseline and never indicates")
    func firstObservationNeverIndicates() async throws {
        let directory = try TemporaryDirectory(prefix: "DocumentRevisionMonitorTests")
        defer { withExtendedLifetime(directory) {} }
        let url = directory.url.appendingPathComponent("fresh.md")
        try Self.baseContent.write(to: url, atomically: false, encoding: .utf8)
        let tab = DocumentPane(fileURL: url, title: "fresh.md")
        let selected = DocumentPane(
            fileURL: directory.url.appendingPathComponent("other.md"), title: "other.md")

        let log = AnnouncementLog()
        let monitor = makeMonitor(log: log)
        // No cached render: the monitor's async seed read becomes the baseline.
        var seeded = false
        monitor.selfWriteContext = { _, _ in
            seeded = true
            return nil
        }
        monitor.sync(tabs: [selected, tab], selectedTabID: selected.id, cachedSource: { _ in nil })
        monitor.reconcile(tab: tab)
        try #require(await waitUntilEventually { seeded })
        #expect(monitor.indicator(for: tab) == nil)

        try (Self.baseContent + "\nline4").write(to: url, atomically: true, encoding: .utf8)
        let recorded = await waitUntilEventually(deadline: .seconds(10)) {
            self.exactDiff(monitor.indicator(for: tab)) == LineDiffCount(added: 1, removed: 0)
        }
        #expect(recorded, "an edit after the seeded first observation should indicate")
        monitor.stopAll()
    }

    // MARK: - Suppression rules

    @Test("self-write is suppressed and advances the baseline")
    func selfWriteSuppressedAndAdvancesBaseline() async throws {
        try await withFixture { fixture, monitor, log in
            let selfWritten = Self.baseContent + "\nannotation"
            let probe = SelfWriteProbe()
            monitor.selfWriteContext = { _, onDisk in
                guard onDisk == selfWritten else { return nil }
                probe.suppressed = true
                return MarkdownSelfWriteContext(source: selfWritten, isSelfWrite: true)
            }
            try selfWritten.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            // Gate on the suppression branch actually running (event delivered and
            // baseline advanced) rather than a fixed sleep that under-waits under
            // contention. This also separates the self-write from the external edit
            // below so the two watcher events cannot debounce-coalesce.
            try #require(await waitUntilEventually { probe.suppressed })
            #expect(monitor.indicator(for: fixture.tabB) == nil)
            #expect(log.messages.isEmpty)

            // A later external edit counts from the self-written source, not
            // the pre-self-write baseline (+1, not +2).
            try (selfWritten + "\nexternal").write(to: fixture.urlB, atomically: true, encoding: .utf8)
            let recorded = await waitUntilEventually(deadline: .seconds(10)) {
                self.exactDiff(monitor.indicator(for: fixture.tabB)) == LineDiffCount(added: 1, removed: 0)
            }
            #expect(recorded)
        }
    }

    @Test("manual dismiss resets announcement dedup after a self-write")
    func manualDismissResetsAnnouncementDedup() async throws {
        try await withFixture { fixture, monitor, log in
            let edited = Self.baseContent + "\nexternal"
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            let firstRecorded = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) != nil
            }
            #expect(firstRecorded)
            #expect(log.messages.count == 1)

            monitor.dismiss(for: fixture.tabB)
            #expect(monitor.indicator(for: fixture.tabB) == nil)

            let selfWritten = Self.baseContent + "\nannotation"
            let probe = SelfWriteProbe()
            monitor.selfWriteContext = { _, onDisk in
                guard onDisk == selfWritten else { return nil }
                probe.suppressed = true
                return MarkdownSelfWriteContext(source: selfWritten, isSelfWrite: true)
            }
            try selfWritten.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            // Gate on the self-write having been delivered and suppressed before
            // the re-edit, so the two watcher events cannot debounce-coalesce and
            // drop the intermediate baseline advance (which would leave the re-edit
            // matching a stale baseline and never re-announcing).
            try #require(await waitUntilEventually { probe.suppressed })
            #expect(monitor.indicator(for: fixture.tabB) == nil)
            #expect(log.messages.count == 1)

            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            let reRecorded = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) != nil && log.messages.count == 2
            }
            #expect(reRecorded)
        }
    }

    // MARK: - Isolation and pruning

    @Test("two background tabs on one file both record but announce once")
    func sameFileTwoTabsAnnounceOnce() async throws {
        let directory = try TemporaryDirectory(prefix: "DocumentRevisionMonitorTests")
        defer { withExtendedLifetime(directory) {} }
        let urlA = directory.url.appendingPathComponent("a.md")
        let shared = directory.url.appendingPathComponent("shared.md")
        try Self.baseContent.write(to: urlA, atomically: false, encoding: .utf8)
        try Self.baseContent.write(to: shared, atomically: false, encoding: .utf8)

        let tabA = DocumentPane(fileURL: urlA, title: "a.md")
        let tabB = DocumentPane(fileURL: shared, title: "shared.md")
        let tabC = DocumentPane(fileURL: shared, title: "shared.md")

        let log = AnnouncementLog()
        let monitor = makeMonitor(log: log)
        monitor.sync(
            tabs: [tabA, tabB, tabC],
            selectedTabID: tabA.id,
            cachedSource: { _ in Self.baseContent }
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        try (Self.baseContent + "\nline4").write(to: shared, atomically: true, encoding: .utf8)
        let bothRecorded = await waitUntilEventually(deadline: .seconds(10)) {
            monitor.indicator(for: tabB) != nil && monitor.indicator(for: tabC) != nil
        }
        #expect(bothRecorded)
        #expect(log.messages.count == 1)
        monitor.stopAll()
    }

    @Test("a re-edit back to previously announced content announces again after a dismiss")
    func reEditAfterRevertAnnouncesAgain() async throws {
        try await withFixture { fixture, monitor, log in
            let edited = Self.baseContent + "\nline4"
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            _ = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) != nil
            }
            #expect(log.messages.count == 1)

            try Self.baseContent.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            _ = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) == nil
            }

            // The same content as the first edit is a genuinely new revision
            // after the dismiss; the announce dedup must not swallow it.
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            let reRecorded = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) != nil && log.messages.count == 2
            }
            #expect(reRecorded)
        }
    }

    @Test("reconcile records missed edits against the captured baseline", arguments: [false, true])
    func reconcileUsesCapturedBaseline(renderWinsRace: Bool) async throws {
        try await withFixture { fixture, monitor, log in
            monitor.stopAll()
            let edited = Self.baseContent + "\nline4\nline5"
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)

            monitor.sync(
                tabs: [fixture.tabA, fixture.tabB],
                selectedTabID: fixture.tabB.id,
                cachedSource: { _ in Self.baseContent }
            )
            monitor.reconcile(tab: fixture.tabB)
            // Simulate the remounting pane's render winning the race: the
            // live baseline advances to the on-disk content before the
            // reconcile read commits. The captured baseline must still win.
            if renderWinsRace { monitor.noteRenderCompleted(source: edited, for: fixture.tabB) }

            let recorded = await waitUntilEventually(deadline: .seconds(10)) {
                self.exactDiff(monitor.indicator(for: fixture.tabB)) == LineDiffCount(added: 2, removed: 0)
            }
            #expect(recorded)
            #expect(log.messages.count == 1)
        }
    }

    @Test("an edit rendered behind another tab is still reported on return")
    func hiddenRenderDoesNotCountAsSeen() async throws {
        try await withFixture { fixture, monitor, _ in
            monitor.stopAll()
            let edited = Self.baseContent + "\nline4"
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            let tabs = [fixture.tabA, fixture.tabB]
            monitor.sync(tabs: tabs, selectedTabID: fixture.tabA.id, cachedSource: { _ in Self.baseContent })
            monitor.noteRenderCompleted(source: edited, for: fixture.tabB)

            monitor.sync(tabs: tabs, selectedTabID: fixture.tabB.id, cachedSource: { _ in nil })
            monitor.reconcile(tab: fixture.tabB)
            let recorded = await waitUntilEventually(deadline: .seconds(10)) {
                self.exactDiff(monitor.indicator(for: fixture.tabB)) == LineDiffCount(added: 1, removed: 0)
            }
            #expect(recorded)
        }
    }

    @Test("moving a visible document beside its tabs keeps its change badge")
    func movedDocumentKeepsBadge() async throws {
        try await withFixture { fixture, monitor, _ in
            var reads = 0
            monitor.selfWriteContext = { _, _ in
                reads += 1
                return nil
            }
            let tabs = [fixture.tabA, fixture.tabB]
            monitor.sync(tabs: tabs, selectedTabID: fixture.tabB.id, cachedSource: { _ in nil })
            monitor.recordSelected(.exact(LineDiffCount(added: 1, removed: 0)), for: fixture.tabB)

            monitor.sync(
                tabs: tabs, selectedTabID: fixture.tabA.id, companionTabID: fixture.tabB.id, cachedSource: { _ in nil })
            // Reads of one file run in order, so the second starting means the first has finished.
            monitor.reconcile(tab: fixture.tabB)
            monitor.reconcile(tab: fixture.tabB)
            #expect(await waitUntilEventually(deadline: .seconds(10)) { reads == 2 })
            #expect(monitor.indicator(for: fixture.tabB) != nil)
        }
    }

    @Test("recordSelected does not re-announce the identical revision a reconcile just recorded")
    func recordSelectedDeduplicatesReconcileAnnouncement() async throws {
        try await withFixture { fixture, monitor, log in
            monitor.stopAll()
            let edited = Self.baseContent + "\nline4"
            try edited.write(to: fixture.urlB, atomically: true, encoding: .utf8)
            monitor.sync(
                tabs: [fixture.tabA, fixture.tabB],
                selectedTabID: fixture.tabB.id,
                cachedSource: { _ in Self.baseContent }
            )
            monitor.reconcile(tab: fixture.tabB)
            _ = await waitUntilEventually(deadline: .seconds(10)) {
                monitor.indicator(for: fixture.tabB) != nil
            }
            #expect(log.messages.count == 1)

            // The mounted pane re-reporting the same diff refreshes the
            // indicator but must not speak a second time.
            monitor.recordSelected(.exact(LineDiffCount(added: 1, removed: 0)), for: fixture.tabB)
            #expect(log.messages.count == 1)

            // A genuinely different revision announces normally.
            monitor.recordSelected(.exact(LineDiffCount(added: 3, removed: 1)), for: fixture.tabB)
            #expect(log.messages.count == 2)
        }
    }

}
