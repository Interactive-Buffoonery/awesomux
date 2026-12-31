import AwesoMuxCore
import Foundation
import Observation

struct WorktreeManagerRow: Identifiable, Equatable, Sendable {
    var record: GitWorktreeRecord
    var liveMatch: WorktreeWorkspaceMatch?

    var id: URL { record.canonicalPath }

    var workspaceTitle: String {
        record.isDetached ? record.canonicalPath.lastPathComponent : record.displayBranch
    }
}

enum WorktreeManagerState: Equatable, Sendable {
    case loading
    case loaded([WorktreeManagerRow])
    case error(lastGoodRows: [WorktreeManagerRow], message: String)

    var rows: [WorktreeManagerRow] {
        switch self {
        case .loading: []
        case .loaded(let rows): rows
        case .error(let rows, _): rows
        }
    }
}

enum WorktreeOpenDestination: CaseIterable, Sendable {
    case newWorkspace
    case splitRight
    case splitDown

    var title: String {
        switch self {
        case .newWorkspace: String(localized: "New Workspace", comment: "Open worktree destination.")
        case .splitRight: String(localized: "Split Right", comment: "Open worktree in a right split.")
        case .splitDown: String(localized: "Split Down", comment: "Open worktree in a downward split.")
        }
    }

    var orientation: TerminalSplitOrientation? {
        switch self {
        case .newWorkspace: nil
        case .splitRight: .vertical
        case .splitDown: .horizontal
        }
    }
}

enum WorktreeManagerOpenOutcome: Equatable, Sendable {
    case focused(WorktreeWorkspaceMatch)
    case created(TerminalSession.ID)
    case split(WorktreeWorkspaceMatch)
    case failed(String)
}

enum WorktreeManagerCreateResult: Equatable, Sendable {
    case opened(WorktreeManagerOpenOutcome)
    case worktreeCreatedWorkspaceOpenFailed(String)
    case branchCreatedWithoutWorktree(String)
    case failed(String)
}

enum WorktreeManagerCreateSubmissionState: Equatable, Sendable {
    case idle
    case submitting
    case result(WorktreeManagerCreateResult)

    var isSubmitting: Bool { self == .submitting }
}
