import AwesoMuxCompanionProtocol
import Foundation

public enum LocalAPIAttentionChange: String, Codable, Sendable {
    case raised
    case resolved
}

public struct LocalAPIAttentionEvent: Codable, Sendable {
    public let id: UUID
    public let attentionID: UUID
    public let change: LocalAPIAttentionChange
    public let paneID: UUID
    public let workspaceID: UUID
    public let provider: String
    public let providerSessionID: String?
    public let targetVersion: UUID
    public let occurredAt: Date
    public let reason: String
    public let resolvedAt: Date?
    public let exitCode: Int?
    public let durationSeconds: Double?

    public var isCommandEvent: Bool { exitCode != nil }

    public init(
        id: UUID = UUID(), attentionID: UUID, change: LocalAPIAttentionChange,
        paneID: UUID, workspaceID: UUID, provider: String, providerSessionID: String?,
        targetVersion: UUID, occurredAt: Date, reason: String, resolvedAt: Date? = nil,
        exitCode: Int? = nil, durationSeconds: Double? = nil
    ) {
        self.id = id
        self.attentionID = attentionID
        self.change = change
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.provider = provider
        self.providerSessionID = providerSessionID
        self.targetVersion = targetVersion
        self.occurredAt = occurredAt
        self.reason = reason
        self.resolvedAt = resolvedAt
        self.exitCode = exitCode
        self.durationSeconds = durationSeconds
    }
}

public enum LocalAPIAttentionCursorStatus: String, Codable, Sendable {
    case initial
    case current
    case historyGap = "history_gap"
    case appRestarted = "app_restarted"
}

public struct LocalAPIAttentionPage: Codable, Sendable {
    public let events: [LocalAPIAttentionEvent]
    public let nextCursor: String
    public let cursorStatus: LocalAPIAttentionCursorStatus
    public let hasMore: Bool
    public let currentStateRecoveryRequired: Bool

    public init(
        events: [LocalAPIAttentionEvent], nextCursor: String,
        cursorStatus: LocalAPIAttentionCursorStatus, hasMore: Bool
    ) {
        self.events = events
        self.nextCursor = nextCursor
        self.cursorStatus = cursorStatus
        self.hasMore = hasMore
        currentStateRecoveryRequired = cursorStatus != .initial && cursorStatus != .current
    }
}

/// Owned by the main-actor session store; no server-side consumer position.
public struct LocalAPIAttentionJournal {
    private struct Entry {
        let position: UInt64
        let event: LocalAPIAttentionEvent
        let companionSuppressed: Bool
    }

    private struct AwayCheckpoint {
        let position: UInt64
        var hasAuthenticatedActivity = false
    }

    private var awayCheckpoint: AwayCheckpoint?

    public mutating func beginAwayPeriod() {
        guard awayCheckpoint == nil else { return }
        awayCheckpoint = AwayCheckpoint(position: position)
    }

    public mutating func recordAuthenticatedCompanionActivity() {
        awayCheckpoint?.hasAuthenticatedActivity = true
    }

    public mutating func endAwayPeriod() -> LocalAPIWhileAwaySummary? {
        guard let checkpoint = awayCheckpoint else { return nil }
        awayCheckpoint = nil
        guard checkpoint.hasAuthenticatedActivity else { return nil }
        let events = entries.filter { $0.position > checkpoint.position }.map(\.event)
        let gap = checkpoint.position < (entries.first.map { $0.position - 1 } ?? position)
        guard !events.isEmpty || gap else { return nil }
        return LocalAPIWhileAwaySummary(events: events, olderActivityUnavailable: gap)
    }

    private let instanceID: UUID
    private var entries: [Entry] = []
    private var position: UInt64 = 0

    public init(instanceID: UUID) {
        self.instanceID = instanceID
    }

    public mutating func append(_ event: LocalAPIAttentionEvent, companionSuppressed: Bool = false) {
        position += 1
        entries.append(Entry(position: position, event: event, companionSuppressed: companionSuppressed))
        if entries.count > LocalAPIContract.maximumAttentionEvents {
            entries.removeFirst(entries.count - LocalAPIContract.maximumAttentionEvents)
        }
    }

    public func page(
        cursor value: String?, limit: Int, lease: LocalAPIAuthorizationLease,
        includeCommandEvents: Bool = false
    ) throws -> LocalAPIAttentionPage {
        guard limit > 0 else { throw LocalAPIError.invalidRequest }
        var start = entries.first.map { $0.position - 1 } ?? position
        var status: LocalAPIAttentionCursorStatus = .initial
        if let value {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, let cursorInstance = UUID(uuidString: String(parts[0])),
                let cursorPosition = UInt64(parts[1])
            else { throw LocalAPIError.invalidCursor }
            if cursorInstance != instanceID {
                status = .appRestarted
            } else {
                guard cursorPosition <= position else { throw LocalAPIError.invalidCursor }
                start = cursorPosition
                status = start < (entries.first.map { $0.position - 1 } ?? position) ? .historyGap : .current
            }
        }
        if status != .initial && status != .current {
            return LocalAPIAttentionPage(
                events: [], nextCursor: cursor(at: position),
                cursorStatus: status, hasMore: false
            )
        }
        let authorized = entries.filter { entry in
            let event = entry.event
            guard entry.position > start, includeCommandEvents || !event.isCommandEvent,
                lease.statusScope.allows(workspaceID: event.workspaceID)
            else { return false }
            if let preferences = lease.companionAlertPreferences, event.change == .raised {
                guard !entry.companionSuppressed else { return false }
                if let category = Self.category(for: event.reason), !preferences.categories.contains(category) { return false }
            }
            return true
        }
        let selected = Array(authorized.prefix(min(limit, LocalAPIContract.maximumAttentionPageSize)))
        let hasMore = authorized.count > selected.count
        let end = hasMore ? selected.last!.position : position
        return LocalAPIAttentionPage(
            events: selected.map(\.event),
            nextCursor: cursor(at: end),
            cursorStatus: status, hasMore: hasMore
        )
    }

    private static func category(for reason: String) -> CompanionAlertCategory? {
        switch reason {
        case "permissionPrompt": .permission
        case "userInputRequired", "waitingForInput": .waiting
        case "processError", "agentError": .error
        case "commandFailed": .commandFailed
        case "commandFinished": .commandCompleted
        default: nil
        }
    }

    private func cursor(at position: UInt64) -> String {
        "\(instanceID.uuidString.lowercased()).\(position)"
    }
}

/// A bounded presentation derived from the shared journal, never a second log.
public struct LocalAPIWhileAwaySummary: Sendable {
    public let events: [LocalAPIAttentionEvent]
    public let olderActivityUnavailable: Bool

    public init(events: [LocalAPIAttentionEvent], olderActivityUnavailable: Bool) {
        self.events = Array(events.suffix(LocalAPIContract.maximumAttentionEvents))
        self.olderActivityUnavailable = olderActivityUnavailable || events.count > LocalAPIContract.maximumAttentionEvents
    }

    public func merging(_ other: Self) -> Self {
        var identities = Set<UUID>()
        let combined = (events + other.events).filter { identities.insert($0.id).inserted }
        return Self(events: combined, olderActivityUnavailable: olderActivityUnavailable || other.olderActivityUnavailable)
    }
}
