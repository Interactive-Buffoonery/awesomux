import Foundation

/// A single operation owns the provider request until its last consumer leaves.
actor ForgeSharedWork<Key: Hashable & Sendable, Value: Sendable> {
    private struct Entry {
        let generation: UUID
        let intent: ForgeIntent
        let task: Task<Void, Never>
        var subscribers: [UUID: CheckedContinuation<Value, any Error>]
    }

    private var entries: [Key: Entry] = [:]

    func perform(
        _ key: Key, intent: ForgeIntent, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        while true {
            let joinedAutomatic = intent == .explicit && entries[key]?.intent == .automatic
            do {
                return try await subscribe(key, intent: intent, operation: operation)
            } catch ForgeError.paused(let reason, _) where joinedAutomatic && reason != .providerThrottle {
                // Re-enter the budget with this subscriber's intent, keeping all explicit gates in force.
                continue
            }
        }
    }

    private func subscribe(
        _ key: Key, intent: ForgeIntent, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let subscriber = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if entries[key] != nil {
                    entries[key]?.subscribers[subscriber] = continuation
                    return
                }
                let generation = UUID()
                let task = Task {
                    let result: Result<Value, any Error>
                    do {
                        result = .success(try await operation())
                    } catch {
                        result = .failure(error)
                    }
                    finish(key, generation: generation, result: result)
                }
                entries[key] = Entry(generation: generation, intent: intent, task: task, subscribers: [subscriber: continuation])
            }
        } onCancel: {
            Task { await self.unsubscribe(key, subscriber: subscriber) }
        }
    }

    func cancel(where predicate: @Sendable (Key) -> Bool) {
        for key in entries.keys.filter(predicate) {
            guard let entry = entries.removeValue(forKey: key) else { continue }
            entry.task.cancel()
            for continuation in entry.subscribers.values {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func unsubscribe(_ key: Key, subscriber: UUID) {
        guard let continuation = entries[key]?.subscribers.removeValue(forKey: subscriber) else { return }
        if entries[key]?.subscribers.isEmpty == true {
            entries.removeValue(forKey: key)?.task.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    private func finish(_ key: Key, generation: UUID, result: Result<Value, any Error>) {
        guard entries[key]?.generation == generation, let entry = entries.removeValue(forKey: key) else { return }
        for continuation in entry.subscribers.values {
            continuation.resume(with: result)
        }
    }
}
