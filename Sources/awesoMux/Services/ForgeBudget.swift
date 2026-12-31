import CryptoKit
import Foundation

actor ForgeBudget {
    static let shared = ForgeBudget()
    nonisolated static let quotaDidChange = Notification.Name("ForgeBudget.quotaDidChange")

    struct Observation: Sendable {
        let remaining: Int
        let limit: Int
        let used: Int?
        let reset: Date?
        let resource: ForgeQuotaResource?
    }

    struct QuotaStatus: Sendable {
        struct Gate: Sendable {
            let reason: ForgeBudgetPauseReason
            let until: Date?
        }

        let observation: Observation?
        let gate: Gate?
    }

    struct Counters: Sendable {
        var cliLaunches = 0
        var httpAttempts = 0
        var conditionalHits = 0
        var failedAttempts = 0
        var automaticAttempts = 0
        var reportedGraphQLCost = 0
        var pauses: [ForgeBudgetPauseReason: Int] = [:]
    }

    private struct Lane: Hashable, Sendable {
        let host: String
        let account: String?

        func overlaps(_ other: Self) -> Bool {
            host == other.host && (account == nil || other.account == nil || account == other.account)
        }

        var persistedKey: String { host + "/" + (account ?? "") }
    }

    private struct Request {
        let lane: Lane
        let admissionLane: Lane
        let quotaResource: ForgeQuotaResource?
        let resource: String
        let automatic: Bool
        let optional: Bool
        let action: UUID?
        let countsHTTP: Bool
    }

    private struct Pending {
        let id: UUID
        let request: Request
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Deadline: Codable {
        let reason: ForgeBudgetPauseReason
        let until: Date
    }

    private struct Failure {
        var count = 0
        var until: ContinuousClock.Instant?
        var offline = false
    }

    private struct Launch {
        let launchedAt: ContinuousClock.Instant
        let action: UUID?
    }

    private let clock = ContinuousClock()
    private let persistenceKey = "forgeProviderPauses.v1"
    private var providerPauses: [String: [ForgeBudgetPauseReason: Deadline]] = [:]
    private var quotaObservations: [Lane: Observation] = [:]
    private var connectivityGenerations: [String: UUID] = [:]
    private var failures: [Lane: Failure] = [:]
    private var secondaryFailures: [Lane: Int] = [:]
    private var automaticLedger: [Lane: [ContinuousClock.Instant]] = [:]
    private var automaticReady: [Lane: ContinuousClock.Instant] = [:]
    private var resourceLaunches: [Lane: [String: Launch]] = [:]
    private var running: [UUID: Request] = [:]
    private var pending: [Pending] = []
    private var foregroundStreak: [String: Int] = [:]
    private var wake: Task<Void, Never>?

    private(set) var counters = Counters()

    private let persistsProviderPauses: Bool

    init(persistsProviderPauses: Bool = true) {
        self.persistsProviderPauses = persistsProviderPauses
        if persistsProviderPauses, let data = UserDefaults.standard.data(forKey: persistenceKey),
            let saved = try? JSONDecoder().decode([String: [ForgeBudgetPauseReason: Deadline]].self, from: data)
        {
            providerPauses = saved
        }
    }

    func perform<Value: Sendable>(
        host: String,
        account: String?,
        resource: String,
        automatic: Bool,
        optional: Bool = false,
        action: UUID? = nil,
        countsHTTP: Bool = true,
        quotaResource: ForgeQuotaResource? = nil,
        bootstrapAccount: String? = nil,
        operation: @Sendable () async throws -> ForgeBudgetResult<Value>
    ) async throws -> Value {
        // A cold identity probe still needs an idle host, but only its bound account pays for admission.
        let lane = Lane(host: Self.digest(host.lowercased()), account: account.map(Self.digest))
        let request = Request(
            lane: lane,
            admissionLane: account == nil ? Lane(host: lane.host, account: bootstrapAccount.map(Self.digest)) : lane,
            quotaResource: quotaResource,
            resource: resource,
            automatic: automatic,
            optional: optional,
            action: action,
            countsHTTP: countsHTTP
        )
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending.append(Pending(id: id, request: request, continuation: continuation))
                drain()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }

        defer {
            running[id] = nil
            if !running.values.contains(where: { $0.lane.host == lane.host }) {
                connectivityGenerations[lane.host] = nil
            }
            drain()
        }
        try Task.checkCancellation()
        recordLaunch(request)
        let generation = connectivityGenerations[lane.host] ?? id
        connectivityGenerations[lane.host] = generation
        let result: ForgeBudgetResult<Value>
        do {
            result = try await operation()
        } catch {
            if !Task.isCancelled { counters.failedAttempts += 1 }
            throw error
        }
        if case .failure = result.result { counters.failedAttempts += 1 }
        let pause = result.feedback.flatMap { record($0, for: request, generation: generation) }
        try Task.checkCancellation()
        // Record the cooldown without losing a more specific failure from the request.
        if let pause, case .success = result.result { throw pause }
        return try result.result.get()
    }

    func connectivityRestored() {
        connectivityGenerations.removeAll()
        guard !failures.isEmpty else { return }
        failures.removeAll()
        drain()
        NotificationCenter.default.post(name: Self.quotaDidChange, object: nil)
    }

    func automaticIntervalMultiplier(host: String, account: String?, quotaResource: ForgeQuotaResource = .graphql) -> Int {
        let lane = Lane(host: Self.digest(host.lowercased()), account: account.map(Self.digest))
        return activePauses(for: lane, resource: quotaResource, wall: Date()).contains { $0.reason == .lowQuota } ? 2 : 1
    }

    func quotaStatus(host: String, account: String?) -> QuotaStatus {
        let lane = Lane(host: Self.digest(host.lowercased()), account: account.map(Self.digest))
        let wall = Date()
        let now = clock.now
        let request = Request(
            lane: lane, admissionLane: lane, quotaResource: nil, resource: "", automatic: true, optional: true, action: nil,
            countsHTTP: true)
        let gate: QuotaStatus.Gate?
        if case let .paused(reason, until)? = rejection(for: request, now: now, wall: wall) {
            gate = .init(reason: reason, until: until)
        } else {
            gate = nil
        }
        return QuotaStatus(observation: quotaObservations[lane], gate: gate)
    }
}

extension ForgeBudget {
    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).continuation.resume(throwing: CancellationError())
        drain()
    }

    private func drain() {
        wake?.cancel()
        wake = nil
        let now = clock.now
        let wall = Date()
        automaticLedger = automaticLedger.compactMapValues { attempts in
            let recent = attempts.filter { $0.duration(to: now) < .seconds(3_600) }
            return recent.isEmpty ? nil : recent
        }
        automaticReady = automaticReady.filter { $0.value.advanced(by: .seconds(10)) > now }
        resourceLaunches = resourceLaunches.compactMapValues { launches in
            let recent = launches.filter { $0.value.launchedAt.duration(to: now) < .seconds(20) }
            return recent.isEmpty ? nil : recent
        }

        var earliest: ContinuousClock.Instant?
        while true {
            var firstForeground: Int?
            var firstAutomatic: Int?
            var rejected: (Int, ForgeBudgetError)?
            var drainingHosts = Set<String>()
            for index in pending.indices {
                let request = pending[index].request
                guard !drainingHosts.contains(request.lane.host) else { continue }
                if running.values.contains(where: { $0.lane.overlaps(request.lane) }) {
                    // Identity probes need an idle host. Don't let later calls keep it busy indefinitely.
                    if request.lane.account == nil { drainingHosts.insert(request.lane.host) }
                    continue
                }
                if let pause = rejection(for: request, now: now, wall: wall) {
                    rejected = (index, pause)
                    break
                }
                if request.automatic {
                    if request.countsHTTP, let ready = readiness(for: request, wall: wall), ready > now {
                        earliest = min(earliest ?? ready, ready)
                        continue
                    }
                    if firstAutomatic == nil { firstAutomatic = index }
                } else if firstForeground == nil {
                    firstForeground = index
                }
            }
            if let (index, error) = rejected {
                if case let .paused(reason, _) = error { counters.pauses[reason, default: 0] += 1 }
                pending.remove(at: index).continuation.resume(throwing: error)
                continue
            }

            var selected = firstForeground ?? firstAutomatic
            if let automatic = firstAutomatic,
                foregroundStreak[pending[automatic].request.lane.host, default: 0] >= 3
            {
                selected = automatic
            }
            guard let selected else { break }
            let entry = pending.remove(at: selected)
            let host = entry.request.lane.host
            foregroundStreak[host] = entry.request.automatic ? 0 : min(3, foregroundStreak[host, default: 0] + 1)
            running[entry.id] = entry.request
            entry.continuation.resume()
        }

        if let earliest {
            wake = Task {
                do {
                    try await clock.sleep(until: earliest)
                    drain()
                } catch {}
            }
        }
    }

    private func rejection(
        for request: Request, now: ContinuousClock.Instant, wall: Date
    ) -> ForgeBudgetError? {
        let lane = request.admissionLane
        let pauses = activePauses(for: lane, resource: request.quotaResource, wall: wall, includePrimary: request.countsHTTP)
        if let throttle = pauses.filter({ $0.reason == .providerThrottle }).map(\.until).max() {
            return .paused(reason: .providerThrottle, until: throttle)
        }
        if request.automatic,
            let reserve = pauses.filter({ $0.reason == .quotaReserve }).map(\.until).max()
        {
            return .paused(reason: .quotaReserve, until: reserve)
        }

        var lowQuotaUntil: Date?
        if request.automatic {
            lowQuotaUntil = pauses.filter { $0.reason == .lowQuota }.map(\.until).max()
            if request.optional, let lowQuotaUntil {
                return .paused(reason: .lowQuota, until: lowQuotaUntil)
            }
        }

        let activeFailures = failures.filter { lane.overlaps($0.key) }.map(\.value)
        if let offline = activeFailures.first(where: \.offline),
            request.automatic || offline.until.map({ $0 > now }) == true
        {
            return .paused(reason: .offline, until: request.automatic ? nil : offline.until.map { Self.wallDate($0, now: now, wall: wall) })
        }
        if request.automatic, activeFailures.contains(where: { $0.count >= 6 }) {
            return .paused(reason: .transientFailure, until: nil)
        }
        if let until = activeFailures.compactMap(\.until).max(), until > now {
            return .paused(reason: .transientFailure, until: Self.wallDate(until, now: now, wall: wall))
        }

        let pace: Duration = .seconds(lowQuotaUntil == nil ? 10 : 20)
        let latest =
            resourceLaunches
            .filter { lane.overlaps($0.key) }
            .compactMap { $0.value[request.resource] }
            .filter { request.action == nil || $0.action != request.action }
            .map(\.launchedAt)
            .max()
        if request.countsHTTP, let latest, latest.advanced(by: pace) > now {
            return .paused(
                reason: .minimumInterval, until: Self.wallDate(latest.advanced(by: pace), now: now, wall: wall)
            )
        }
        if request.automatic, request.countsHTTP {
            let attempts = automaticLedger.filter { lane.overlaps($0.key) }.values.flatMap { $0 }.sorted()
            if attempts.count >= 90 {
                let expires = attempts[attempts.count - 90].advanced(by: .seconds(3_600))
                return .paused(reason: .automaticCeiling, until: Self.wallDate(expires, now: now, wall: wall))
            }
        }
        return nil
    }

    private func readiness(for request: Request, wall: Date) -> ContinuousClock.Instant? {
        let lane = request.admissionLane
        guard let ready = automaticReady.filter({ lane.overlaps($0.key) }).values.max() else { return nil }
        let pauses = activePauses(for: lane, resource: request.quotaResource, wall: wall)
        return pauses.contains { $0.reason == .lowQuota } ? ready.advanced(by: .seconds(10)) : ready
    }

    private func recordLaunch(_ request: Request) {
        let now = clock.now
        let lane = request.admissionLane
        resourceLaunches[lane, default: [:]][request.resource] = Launch(launchedAt: now, action: request.action)
        if request.countsHTTP {
            counters.httpAttempts += 1
        } else {
            counters.cliLaunches += 1
        }
        if request.automatic, request.countsHTTP {
            counters.automaticAttempts += 1
            automaticLedger[lane, default: []].append(now)
            let interval = 10 + Int.random(in: 1...3)
            automaticReady[lane] = now.advanced(by: .seconds(interval))
        }
    }
}

extension ForgeBudget {
    private func record(_ feedback: ForgeBudgetFeedback, for request: Request, generation: UUID) -> ForgeBudgetError? {
        let lane = request.lane
        let wall = Date()
        defer { NotificationCenter.default.post(name: Self.quotaDidChange, object: nil) }
        switch feedback {
        case .transportFailure(let offline):
            guard !offline || generation == connectivityGenerations[lane.host] else { return nil }
            recordFailure(lane, offline: offline)
        case let .response(status, headers, secondaryThrottle, graphQLCost, verifiedAccountID):
            // An explicit retry can prove recovery after a missed network-change notification.
            let host = Lane(host: lane.host, account: nil)
            if failures[host]?.offline == true, generation == connectivityGenerations[lane.host] {
                failures[host] = nil
                connectivityGenerations[lane.host] = nil
            }
            let quota = ForgeBudgetQuota(headers: headers, now: wall)
            if status == 304 {
                counters.conditionalHits += 1
            } else if let graphQLCost, (0...1_000_000).contains(graphQLCost) {
                counters.reportedGraphQLCost += graphQLCost
            }
            if status >= 400 || secondaryThrottle { counters.failedAttempts += 1 }
            let verifiedLane =
                verifiedAccountID.map {
                    Lane(host: lane.host, account: Self.digest(String($0)))
                } ?? lane
            let quotaResource = quota.resource ?? request.quotaResource
            if verifiedLane.account != nil, let remaining = quota.remaining, remaining >= 0, let limit = quota.limit, limit > 0 {
                quotaObservations[verifiedLane] = .init(
                    remaining: remaining, limit: limit, used: quota.used,
                    reset: quota.reportedReset, resource: quota.resource
                )
            }
            if secondaryThrottle || (status == 429 && quota.remaining != 0) || (status >= 400 && quota.retry != nil) {
                let count = min(secondaryFailures[lane, default: 0] + 1, 5)
                secondaryFailures[lane] = count
                let fallback = TimeInterval((60 << (count - 1)) + Int.random(in: 1...10))
                let until = quota.throttleDeadline.flatMap { $0 > wall ? $0 : nil } ?? wall.addingTimeInterval(fallback)
                persist(.providerThrottle, until: until, lane: lane, wall: wall)
                if status == 429 || secondaryThrottle || status == 403 {
                    return .paused(reason: .providerThrottle, until: until)
                }
                return nil
            }
            if quota.remaining == 0 {
                let until = quota.reset ?? wall.addingTimeInterval(60)
                persist(.providerThrottle, until: until, lane: verifiedLane, resource: quotaResource, wall: wall)
                return status == 403 || status == 429 ? .paused(reason: .providerThrottle, until: until) : nil
            }
            if (500...599).contains(status) {
                recordFailure(lane, offline: false)
                return nil
            }
            failures[lane] = nil
            secondaryFailures[lane] = nil
            if let remaining = quota.fractionRemaining, remaining <= 0.20 {
                let until = quota.reset ?? wall.addingTimeInterval(60)
                persist(
                    remaining <= 0.10 ? .quotaReserve : .lowQuota, until: until, lane: verifiedLane, resource: quotaResource, wall: wall)
            }
        }
        return nil
    }

    private func recordFailure(_ lane: Lane, offline: Bool) {
        if offline {
            failures[Lane(host: lane.host, account: nil)] = Failure(until: clock.now.advanced(by: .seconds(10)), offline: true)
            return
        }
        var failure = failures[lane, default: Failure()]
        failure.count = min(failure.count + 1, 6)
        let minutes = min(1 << (failure.count - 1), 15)
        failure.until = clock.now.advanced(by: .seconds(minutes * 60))
        failures[lane] = failure
    }

    private func activePauses(
        for lane: Lane, resource: ForgeQuotaResource?, wall: Date, includePrimary: Bool = true
    ) -> [Deadline] {
        let host = lane.host + "/"
        let account = lane.persistedKey
        return providerPauses.filter { key, _ in
            // Secondary throttles and legacy deadlines have no resource suffix.
            if key == host || key == account { return true }
            guard includePrimary else { return false }
            if let resource {
                return key == host + "/" + resource.rawValue || key == account + "/" + resource.rawValue
            }
            // Settings shows the active gate across APIs.
            return key.hasPrefix(host + "/") || key.hasPrefix(account + "/")
        }.values.flatMap { $0.values }.filter { $0.until > wall }
    }

    private func persist(
        _ reason: ForgeBudgetPauseReason, until: Date, lane: Lane, resource: ForgeQuotaResource? = nil, wall: Date
    ) {
        let key = lane.persistedKey + (resource.map { "/" + $0.rawValue } ?? "")
        let deadline = max(providerPauses[key]?[reason]?.until ?? wall, until)
        providerPauses[key, default: [:]][reason] = Deadline(reason: reason, until: deadline)
        providerPauses = providerPauses.compactMapValues { reasons in
            let active = reasons.filter { $0.value.until > wall }
            return active.isEmpty ? nil : active
        }
        if persistsProviderPauses, let encoded = try? JSONEncoder().encode(providerPauses) {
            UserDefaults.standard.set(encoded, forKey: persistenceKey)
        }
    }

    private static func wallDate(
        _ deadline: ContinuousClock.Instant, now: ContinuousClock.Instant, wall: Date
    ) -> Date {
        let duration = now.duration(to: deadline).components
        return wall.addingTimeInterval(Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
