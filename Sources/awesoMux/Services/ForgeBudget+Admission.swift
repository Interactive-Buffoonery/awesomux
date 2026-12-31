import CryptoKit
import Foundation

extension ForgeBudget {
    struct Selection {
        var foreground: Int?
        var automatic: Int?
        var rejection: (Int, ForgeBudgetError)?
    }
    func selectPending(now: ContinuousClock.Instant, wall: Date, earliest: inout ContinuousClock.Instant?) -> Selection {
        var selected = Selection()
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
                selected.rejection = (index, pause)
                break
            }
            if request.automatic {
                if request.countsHTTP, let ready = readiness(for: request, wall: wall), ready > now {
                    earliest = min(earliest ?? ready, ready)
                    continue
                }
                if selected.automatic == nil { selected.automatic = index }
            } else if selected.foreground == nil {
                selected.foreground = index
            }
        }
        return selected
    }
    func rejection(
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

    func activePauses(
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

    func persist(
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
}
