import Darwin
import Dispatch
import Foundation

// MARK: - DocumentFileWatcher

/// Watches a file for changes using a vnode-based `DispatchSourceFileSystemObject`.
///
/// Atomic writes (and most text-editor saves) replace the inode via rename, which
/// fires `.rename` / `.delete` events on the original fd and leaves the old fd
/// watching a now-unlinked inode. `DocumentFileWatcher` handles this by
/// cancelling the current source, closing the fd, reopening the path, and
/// re-arming on the new inode — the rename-replace re-arm path.
///
/// A brief ENOENT between unlink and the new inode's creation is tolerated via a
/// short retry loop. Multiple rapid events in the same write cycle are debounced
/// to one `onChange` callback delivered on the main actor, unless the caller
/// asks for `coalescing: .leadingEdge`.
///
/// Usage (from a SwiftUI view's `.onAppear`/`.task`):
/// ```swift
/// let watcher = DocumentFileWatcher(url: fileURL) { /* reload — @MainActor */ }
/// watcher.start()
/// // …later (in .onDisappear):
/// watcher.stop()   // idempotent
/// ```
///
/// ## Swift 6 isolation
/// `DocumentFileWatcher` is `@MainActor`. The `DispatchSourceFileSystemObject` uses
/// `DispatchQueue.main` as its target queue so event handlers fire on the main actor
/// without crossing isolation boundaries (following the same pattern as
/// `AgentRuntimeEventBridge`). Handlers use `MainActor.assumeIsolated` to access
/// instance state safely.
@MainActor
final class DocumentFileWatcher {

    /// How the watcher treats several vnode events arriving in one write cycle.
    ///
    /// Cases, not a `Duration`: a window parameter that accepted
    /// `.milliseconds(50)` and silently delivered at 100 ms would be an
    /// argument that lies. See `scheduleOnChange` for why the window is a
    /// literal.
    enum Coalescing {
        /// Trailing ~100 ms window. Every event restarts it.
        ///
        /// Right for a file a human edits, where the interesting moment is when
        /// the writing *stops*. Wrong for a file a process appends to for
        /// minutes: the restart is unconditional, so a stream of sub-window
        /// writes postpones delivery for as long as the stream lasts.
        case debounced
        /// Deliver the first event at once, then suppress for ~100 ms and
        /// deliver one trailing event if any arrived inside that window.
        ///
        /// A rate limit rather than a coalescer: bounded delivery with no
        /// added latency on the first event and no starvation under a
        /// continuous stream, which is what a running agent's session log is.
        case leadingEdge
    }

    // MARK: - State (all @MainActor)

    private let url: URL
    private let coalescing: Coalescing
    private let requiresRegularFileWithoutSymlinks: Bool
    private let onChange: @MainActor () -> Void

    private var source: DispatchSourceFileSystemObject?
    private var secureOpenTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingTrailingEvent = false
    private var stopped = false

    // MARK: - Lifecycle

    /// - Parameter coalescing: `.leadingEdge` bounds the delivery rate without
    ///   adding latency to the first event — see `scheduleOnChange` for why a
    ///   stream of appends needs that rather than a trailing debounce.
    init(
        url: URL,
        coalescing: Coalescing = .debounced,
        requiresRegularFileWithoutSymlinks: Bool = false,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.url = url
        self.coalescing = coalescing
        self.requiresRegularFileWithoutSymlinks = requiresRegularFileWithoutSymlinks
        self.onChange = onChange
    }

    deinit {
        // Cancel the source so its cancel handler runs and closes the fd.
        // `cancel()` is safe to call from any context; it enqueues the
        // cancel handler on the source's own queue.
        //
        // The source targets DispatchQueue.main, matching this MainActor type.
        source?.cancel()
        secureOpenTask?.cancel()
        debounceTask?.cancel()
    }

    /// Start watching. Idempotent if already watching.
    func start() {
        guard !stopped, source == nil, secureOpenTask == nil else { return }
        arm()
    }

    /// Stop watching and release all resources. Idempotent.
    func stop() {
        stopped = true
        secureOpenTask?.cancel()
        secureOpenTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        pendingTrailingEvent = false
        source?.cancel()
        source = nil
    }

    // MARK: - Internal (@MainActor)

    /// Arm (or re-arm) the vnode watch on the file's current inode.
    ///
    /// If the file is momentarily absent (ENOENT — transient during atomic replace),
    /// schedule a brief retry.
    private func arm(retryBudget: Int = 20, notifyOnCompletion: Bool = false) {
        // Bail if stop() fired while a retry was sleeping — otherwise the retry path
        // would re-arm a live source after teardown, leaking the fd/source until deinit.
        guard !stopped else { return }
        // Tear down any existing source before re-arming.
        source?.cancel()
        source = nil

        let path = url.path
        if requiresRegularFileWithoutSymlinks {
            secureOpenTask = Task { [weak self] in
                let opener = Task.detached(priority: .utility) {
                    for attempt in 0...retryBudget {
                        guard !Task.isCancelled else { break }
                        let (fd, missing) = Self.openRegularFile(path)
                        guard missing, attempt < retryBudget else { return fd }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    return Int32(-1)
                }
                let fd = await withTaskCancellationHandler {
                    await opener.value
                } onCancel: {
                    opener.cancel()
                }
                guard let self, !self.stopped, !Task.isCancelled else {
                    if fd != -1 { Darwin.close(fd) }
                    return
                }
                self.secureOpenTask = nil
                if fd != -1 {
                    self.installSource(fd, notifyOnCompletion: notifyOnCompletion)
                } else if notifyOnCompletion {
                    // A removal or unsafe replacement still invalidates the old contents.
                    self.scheduleOnChange()
                }
            }
            return
        }

        let fd = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard fd != -1 else {
            guard retryBudget > 0 else {
                if notifyOnCompletion {
                    scheduleOnChange()
                }
                return
            }
            // Tolerate a transient ENOENT: the file may be briefly absent between the
            // unlink and the creation of the replacement inode during an atomic write.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000)  // 10 ms
                self?.arm(
                    retryBudget: retryBudget - 1,
                    notifyOnCompletion: true
                )
            }
            return
        }

        installSource(fd, notifyOnCompletion: notifyOnCompletion)
    }

    private nonisolated static func openRegularFile(_ path: String) -> (fd: Int32, missing: Bool) {
        let fd = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd != -1 else { return (-1, errno == ENOENT) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            return (-1, false)
        }
        return (fd, false)
    }

    private func installSource(_ fd: Int32, notifyOnCompletion: Bool) {
        // Use DispatchQueue.main as the target queue so the event handler runs on
        // the main actor without any isolation crossing. This matches the pattern
        // used by AgentRuntimeEventBridge and avoids the vnode-source-on-background-
        // queue crash that occurs in the test environment.
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend],
            queue: .main
        )

        // The cancel handler runs on the main queue after cancel(). It closes the fd.
        // `fd` is captured by value (Int32 is Sendable) — no shared mutable state.
        newSource.setCancelHandler {
            Darwin.close(fd)
        }

        // The event handler fires on the main queue. Use assumeIsolated so we can
        // access @MainActor state without an async hop (no Task overhead here).
        newSource.setEventHandler { [weak self, weak newSource] in
            guard let self, let data = newSource?.data else { return }
            MainActor.assumeIsolated {
                // Pin to this source generation: after a rename-replace re-arm,
                // the stored source is a new instance; stale fires from the old
                // source must be no-ops.
                guard self.source === newSource else { return }
                let isReplacement = data.contains(.delete) || data.contains(.rename)
                self.handleEvent(isReplacement: isReplacement)
            }
        }

        newSource.resume()
        source = newSource
        if notifyOnCompletion {
            scheduleOnChange()
        }
    }

    /// Handle a vnode event (main actor).
    private func handleEvent(isReplacement: Bool) {
        guard !stopped else { return }

        if isReplacement {
            // Atomic replace: the watched inode is gone. Tear down the source and
            // re-arm on the new inode after a brief filesystem-settle delay.
            source?.cancel()
            source = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000)  // 20 ms settle
                guard let self, !self.stopped else { return }
                self.arm(notifyOnCompletion: true)
            }
        } else {
            scheduleOnChange()
        }
    }

    /// Deliver `onChange` according to `coalescing` (~100 ms window).
    ///
    /// `.debounced` is purely trailing — every event cancels and restarts it —
    /// so a continuous stream of sub-window writes, which is what a running
    /// agent appending to its session log looks like, can postpone the callback
    /// indefinitely. `.leadingEdge` is the same window run the other way round:
    /// the first event is delivered before the window opens, so the stream that
    /// starves a debounce is exactly the stream it serves best.
    ///
    /// The window stays a literal because `script/check_test_waits.sh` rejects
    /// newly added sleeps under `Sources/`; that is also why `Coalescing` is
    /// cases rather than a duration. If a second window is ever genuinely
    /// needed, make it duration-driven and exempt this file there.
    private func scheduleOnChange() {
        switch coalescing {
        case .debounced:
            debounceTask?.cancel()
            debounceTask = nil
            openWindow(deliveringOnExpiry: true)
        case .leadingEdge:
            // A live window means one delivery already happened inside it, so
            // this event becomes the single trailing one — replacing any
            // earlier pending event rather than queueing behind it.
            guard debounceTask == nil else {
                pendingTrailingEvent = true
                return
            }
            guard !stopped else { return }
            onChange()
            openWindow(deliveringOnExpiry: false)
        }
    }

    /// Runs the ~100 ms window, then either delivers (trailing debounce) or
    /// releases the suppression, delivering once and re-opening if events
    /// arrived while it was closed (leading edge).
    private func openWindow(deliveringOnExpiry: Bool) {
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)  // 100 ms
            guard let self, !self.stopped, !Task.isCancelled else { return }
            guard !deliveringOnExpiry else {
                self.onChange()
                return
            }
            self.debounceTask = nil
            guard self.pendingTrailingEvent else { return }
            self.pendingTrailingEvent = false
            self.onChange()
            self.openWindow(deliveringOnExpiry: false)
        }
    }
}
