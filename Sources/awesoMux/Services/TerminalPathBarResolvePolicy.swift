import AwesoMuxCore
import Foundation

/// Debounces title-only changes because `TerminalPathBarModel.make()` performs
/// an uncached filesystem walk and git HEAD read. Agent title spinners can
/// otherwise trigger many walks per second.
///
/// Local HEAD watching detects checkouts independently of title changes. Keep
/// title-driven resolves as a fallback (including recovery after a prolonged
/// missing HEAD) and for display inputs. Substantive cwd, pane, remote, or focus
/// changes resolve immediately; the local watcher does not replace remote inputs.
enum TerminalPathBarResolvePolicy {
    /// The inputs that drive the expensive `make()` output. Deliberately excludes
    /// `paneTitle` / `fallbackProject` (display-only churn) so a title-only change
    /// compares equal here and is classified as debounceable.
    struct ResolveInputs: Equatable {
        var activePaneID: TerminalPane.ID?
        var workingDirectory: String
        var executionPlan: PaneExecutionPlan
        var remoteHost: String?
        var remoteWorkingDirectory: String?
        var remoteConnectionHealth: RemoteConnectionHealth
        var isActive: Bool

        init(
            activePaneID: TerminalPane.ID?,
            workingDirectory: String,
            executionPlan: PaneExecutionPlan,
            remoteHost: String?,
            remoteWorkingDirectory: String?,
            remoteConnectionHealth: RemoteConnectionHealth,
            isActive: Bool
        ) {
            self.activePaneID = activePaneID
            self.workingDirectory = workingDirectory
            self.executionPlan = executionPlan
            self.remoteHost = remoteHost
            self.remoteWorkingDirectory = remoteWorkingDirectory
            self.remoteConnectionHealth = remoteConnectionHealth
            self.isActive = isActive
        }
    }

    enum Refire: Equatable {
        /// First paint, or a substantive change (cwd / pane / remote / focus) — walk now.
        case immediate
        /// Only the title changed — wait for it to settle before walking the repo.
        case debounced
    }

    /// Debounce window for title-only churn. 500ms collapses a multi-Hz "thinking"
    /// spinner to at most one walk once the title settles. Local checkouts also
    /// have independent HEAD watching; this window bounds only the settled-title delay.
    static let titleSettleDelay: Duration = .milliseconds(500)

    /// `.immediate` when there is no prior resolve (first paint) or a make()-affecting
    /// input changed; `.debounced` when the only thing that could have changed is the
    /// excluded title. A title that *settles* slower than `titleSettleDelay` still
    /// resolves once per settle — if a steady ~1Hz-settling title ever shows cost, the
    /// upgrade path is a min-interval throttle on title-only resolves (a clock check
    /// here), not lowering the window.
    static func classify(previous: ResolveInputs?, current: ResolveInputs) -> Refire {
        guard let previous, previous == current else { return .immediate }
        return .debounced
    }
}
