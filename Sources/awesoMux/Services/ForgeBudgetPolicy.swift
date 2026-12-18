import Foundation

enum ForgeBudgetPauseReason: String, Codable, Sendable {
    case minimumInterval
    case automaticCeiling
    case providerThrottle
    case quotaReserve
    case lowQuota
    case transientFailure
    case offline
}

enum ForgeBudgetError: Error, Sendable {
    case paused(reason: ForgeBudgetPauseReason, until: Date?)
}

enum ForgeBudgetFeedback: Sendable {
    case response(
        status: Int, headers: [String: String], secondaryThrottle: Bool = false,
        graphQLCost: Int? = nil, verifiedAccountID: Int? = nil
    )
    case transportFailure(offline: Bool)
}

struct ForgeBudgetResult<Value: Sendable>: Sendable {
    let result: Result<Value, any Error>
    let feedback: ForgeBudgetFeedback?

    init(result: Result<Value, any Error>, feedback: ForgeBudgetFeedback? = nil) {
        self.result = result
        self.feedback = feedback
    }

    init(value: Value, feedback: ForgeBudgetFeedback? = nil) {
        self.init(result: .success(value), feedback: feedback)
    }
}

struct ForgeBudgetQuota {
    let retry: Date?
    let reset: Date?
    let reportedReset: Date?
    let used: Int?
    let resource: ForgeQuotaResource?
    let remaining: Int?
    let limit: Int?

    var throttleDeadline: Date? { [retry, reset].compactMap { $0 }.max() }

    var fractionRemaining: Double? {
        guard let remaining, let limit, limit > 0 else { return nil }
        return Double(remaining) / Double(limit)
    }

    init(headers: [String: String], now: Date) {
        let fields = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        remaining = fields["x-ratelimit-remaining"].flatMap(Int.init)
        limit = fields["x-ratelimit-limit"].flatMap(Int.init)
        used = fields["x-ratelimit-used"].flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil }
        resource = fields["x-ratelimit-resource"].map { ForgeQuotaResource(rawValue: $0.lowercased()) ?? .other }
        reportedReset = fields["x-ratelimit-reset"]
            .flatMap(Double.init)
            .flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        reset = reportedReset.flatMap { $0 > now ? $0 : nil }
        if let value = fields["retry-after"], let seconds = Double(value), seconds.isFinite, seconds >= 0 {
            retry = now.addingTimeInterval(seconds)
        } else if let value = fields["retry-after"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            retry = formatter.date(from: value)
        } else {
            retry = nil
        }
    }
}

enum ForgeQuotaResource: String, Sendable {
    case core
    case graphql
    case search
    case codeSearch = "code_search"
    case integrationManifest = "integration_manifest"
    case scim
    case auditLog = "audit_log"
    case dependencySnapshots = "dependency_snapshots"
    case dependencySBOM = "dependency_sbom"
    case codeScanning = "code_scanning_upload"
    case other
}
