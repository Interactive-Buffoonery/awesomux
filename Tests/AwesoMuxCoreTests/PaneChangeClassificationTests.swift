import Testing

@testable import AwesoMuxCore

/// Issue #311: `SessionStore.updatePane` publishes `groups` for a durable change
/// and routes a chrome-text-only change to the live-title channel instead. That
/// split used to be two hand-maintained field lists — the reducer's early-out and
/// the facade's publish gate, exact complements of each other. A field added to
/// the reducer's list and forgotten in the facade's would have been classified
/// display-only and landed silently, freezing every consumer not on the live-title
/// channel: the precise failure #311 exists to fix.
///
/// `PaneLayoutReducer.paneChangeKind` is now the single list both decisions read.
/// These tests pin the runtime classification of pane mutations.
@Suite("Pane change classification (#311)")
struct PaneChangeClassificationTests {

    private static func basePane() -> TerminalPane {
        TerminalPane(
            title: "pane",
            workingDirectory: "/tmp",
            remoteHost: "build-box",
            remoteSSHTarget: "build",
            pendingRemoteSSHTarget: "queued",
            remoteWorkingDirectory: "/srv",
            liveTerminalTitle: "pane",
            progressReport: TerminalProgressReport(state: .set, progress: 10),
            executionPlan: .local
        )
    }

    /// Every field `updatePane` can move that carries runtime behaviour. Both
    /// operands come from ONE base pane with a single field mutated, so the
    /// verdict can only be that field's doing — building two panes from a factory
    /// would compare fresh `id`s as well and stay green with the field deleted.
    @Test(arguments: Self.classificationCases)
    private func classifiesMutation(scenario: Mutation) {
        let name = scenario.name
        let mutate = scenario.mutate
        let expected = scenario.expected
        let old = Self.basePane()
        var new = old
        mutate(&new)
        #expect(PaneLayoutReducer.paneChangeKind(from: old, to: new) == expected, "\(name)")
    }

    private struct Mutation {
        let name: String
        let mutate: @Sendable (inout TerminalPane) -> Void
        let expected: PaneLayoutReducer.PaneChangeKind
    }

    private static let classificationCases: [Mutation] = [
        Mutation(name: "workingDirectory", mutate: { $0.workingDirectory = "/var" }, expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(name: "remoteHost", mutate: { $0.remoteHost = "other-box" }, expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(name: "remoteSSHTarget", mutate: { $0.remoteSSHTarget = "other" }, expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(
            name: "hasConsumedManagedSSHWorkspaceOffer", mutate: { $0.hasConsumedManagedSSHWorkspaceOffer = true },
            expected: PaneLayoutReducer.PaneChangeKind.durable
        ),
        Mutation(
            name: "pendingRemoteSSHTarget", mutate: { $0.pendingRemoteSSHTarget = nil }, expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(
            name: "hasObservedPendingRemoteSSHProcess", mutate: { $0.hasObservedPendingRemoteSSHProcess = true },
            expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(
            name: "remoteWorkingDirectory", mutate: { $0.remoteWorkingDirectory = "/srv/other" },
            expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(
            name: "remoteConnectionHealth", mutate: { $0.remoteConnectionHealth = .possiblyStale },
            expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(name: "progressReport", mutate: { $0.progressReport = nil }, expected: PaneLayoutReducer.PaneChangeKind.durable),
        Mutation(name: "title", mutate: { $0.title = "cargo build" }, expected: .displayOnly),
        Mutation(name: "liveTerminalTitle", mutate: { $0.liveTerminalTitle = "cargo build" }, expected: .displayOnly),
        Mutation(name: "identical", mutate: { _ in }, expected: .unchanged),
        Mutation(
            name: "durable and title",
            mutate: {
                $0.title = "cargo build"; $0.liveTerminalTitle = "cargo build"; $0.workingDirectory = "/var"
            }, expected: .durable
        ),
    ]

}
