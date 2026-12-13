import AwesoMuxBridgeProtocol
import Foundation

/// Pure decision logic for launch-time orphan daemon GC (INT-570 / ADR-0011).
/// Lives in Core so the whole correctness matrix is unit-testable; `AmxBackend`
/// supplies the `amx`/`ps` text this consumes.
public enum DaemonGCPlan {
    public static func remoteCarrierSessionIDs(in groups: [SessionGroup]) -> Set<TerminalSessionID> {
        Set(
            groups.flatMap(\.sessions).flatMap(\.panes)
                .filter { $0.executionPlan.remoteOwnedExecution != nil }.map(\.terminalSessionID))
    }

    /// Compare the previous ownership snapshot with all current panes so moves
    /// keep their carrier, while closes and session-ID recycling stop the old one.
    public static func closedRemoteCarrierSessionIDs(
        previous: Set<TerminalSessionID>, groups: [SessionGroup]
    ) -> Set<TerminalSessionID> {
        previous.subtracting(groups.flatMap(\.sessions).flatMap(\.panes).map(\.terminalSessionID))
    }

    /// awesoMux mints `TerminalSessionID.generate()` = lowercased UUID. Only
    /// these are GC candidates, so a hand-run `amx attach dev` is never killed.
    public static func isUUIDShaped(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard bytes.count == 36 else { return false }
        func isHex(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) || (0x61...0x66).contains(b) }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                if byte != 0x2d { return false }  // '-'
            } else if !isHex(byte) {
                return false
            }
        }
        return true
    }

    public static func parseAmxList(_ raw: String) -> [LiveDaemon] {
        var result: [LiveDaemon] = []
        var seen = Set<String>()
        for line in raw.split(whereSeparator: \.isNewline) {
            // amx writes names verbatim, including whitespace. A tab before
            // pid or a broken line can make another socket look like this one.
            let tokens = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard let first = tokens.first, first.drop(while: { $0 == " " }).hasPrefix("name=") else { continue }
            // A fragment without an amx result can continue as a second,
            // apparently valid name on the next line.
            guard tokens.dropFirst().contains(where: { $0.hasPrefix("pid=") || $0.hasPrefix("err=") }) else { return [] }
            guard tokens[1].hasPrefix("pid=") || tokens[1].hasPrefix("err=") else { continue }
            var fields: [String: String] = [:]
            var duplicateReservedKey = false
            for token in tokens {
                guard let eq = token.firstIndex(of: "=") else { continue }
                // `amx list` indents each line ("  name=…"), so trim the key.
                let key = token[..<eq].trimmingCharacters(in: .whitespaces)
                if fields[key] != nil, reservedListKey(key) {
                    duplicateReservedKey = true
                }
                fields[key] = String(token[token.index(after: eq)...])
            }
            guard !duplicateReservedKey, let name = fields["name"], let id = TerminalSessionID(rawValue: name) else { continue }
            // An unreachable socket still owns its name. No other row can
            // safely supply a PID for that name in the same inventory.
            if fields["err"] != nil {
                // amx emits either pid or err. Both mean the socket name
                // contains a tab and the parsed name is only a prefix.
                guard fields["pid"] == nil else { continue }
                guard seen.insert(name).inserted else { return [] }
                continue
            }
            guard let pidString = fields["pid"], let pid = Int32(pidString), pid > 0,
                let createdString = fields["created"], let created = Int(createdString)
            else { continue }
            guard seen.insert(name).inserted else { return [] }
            // Fail safe: if `clients` is absent/unparseable we cannot prove the
            // daemon is unattached, so default to 1 (in use) and spare it.
            let clients = fields["clients"].flatMap(Int.init) ?? 1
            // Absent, unparseable, or not > 1 all mean "unknown" — never a
            // dropped row and never a strict-parse failure: a daemon from a
            // build predating the field emits nothing (or the zeroed 0 its
            // struct ships), and that is precisely the population the
            // orphan-attach sweep must not kill. Failing the parse here would
            // abort the sweep exactly when it matters; `resolvedDaemonPID`
            // covers unknowns with the listed pid's parent instead, and takes
            // the same `> 1` line: pid 1 is launchd, never a daemon, so
            // accepting it would excuse the wrong process from the sweep.
            let daemonPID = fields["daemon_pid"].flatMap(Int32.init).flatMap { $0 > 1 ? $0 : nil }
            let recoveryFields = fields.filter { $0.key.hasPrefix(DaemonRecoveryMetadata.labelPrefix) }
            let recoveryMetadata =
                recoveryFields.isEmpty
                ? nil
                : DaemonRecoveryMetadata.decode(fields: recoveryFields)
            let cwd =
                fields["cwd_b64"].flatMap(decodeListValue)
                ?? fields["cwd"] ?? fields["start_dir"]
            result.append(
                LiveDaemon(
                    id: id, pid: pid, createdEpoch: created, clients: clients,
                    daemonPID: daemonPID, cwd: cwd, recoveryMetadata: recoveryMetadata
                ))
        }
        return result
    }

    private static func reservedListKey(_ key: String) -> Bool {
        [
            "name", "pid", "clients", "created", "cwd", "cwd_b64", "start_dir", "cmd",
            "cmd_b64", "ended", "exit_code", "daemon_pid", "err", "status",
        ]
        .contains(key)
    }

    private static func decodeListValue(_ encoded: String) -> String? {
        guard encoded.utf8.count <= 16_384,
            let data = Data(base64Encoded: encoded),
            let value = String(data: data, encoding: .utf8)
        else { return nil }
        return value
    }

    /// All-or-nothing variant of `parseAmxList` for destructive consumers:
    /// nil unless every nonblank line yields a distinct daemon. The tolerant
    /// parser's skip-what-you-can't-read is fail-safe for the daemon reaper
    /// (an unparsed row just isn't killed) but fail-DANGEROUS for the
    /// status-file sweep, where a dropped live row reads as "no daemon →
    /// stale file → delete". Format drift must abort the sweep instead.
    public static func parseAmxListStrict(_ raw: String) -> [LiveDaemon]? {
        let nonblankLines = raw.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let parsed = parseAmxList(raw)
        return parsed.count == nonblankLines.count ? parsed : nil
    }

    public static func parseProcessSnapshot(_ raw: String) -> [ProcEntry] {
        var result: [ProcEntry] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3,
                let pid = Int32(parts[0]), let ppid = Int32(parts[1])
            else { continue }
            let command = parts[2...].joined(separator: " ")
            result.append(ProcEntry(pid: pid, ppid: ppid, command: command))
        }
        return result
    }

    /// Idle iff every direct child of the daemon is a recognized login shell
    /// with no children of its own. Zero children counts as idle (nothing runs).
    ///
    /// Ceiling: this is process-tree evidence, not prompt state. A shell busy in
    /// a builtin / function / `read` loop with no child process reads as idle.
    /// Acceptable for v1 because reaping also requires `clients == 0` (detached)
    /// and the bridge ships off; upgrade path is an `amx`-sourced prompt/idle
    /// signal (shared with the INT-217 QuitRiskPolicy work).
    public static func isIdle(daemonPID: Int32, in snapshot: [ProcEntry]) -> Bool {
        let children = snapshot.filter { $0.ppid == daemonPID }
        for child in children {
            guard ShellRecognition.isRecognizedShell(child.command) else {
                return false  // exec'd over the shell — live work
            }
            if snapshot.contains(where: { $0.ppid == child.pid }) {
                return false  // shell is running a foreground command
            }
        }
        return true
    }

    /// Splits reachable ids by *how* they're reachable: a live workspace pane
    /// (`livePane`) vs only a reopen / recently-closed entry (`restorable`). The
    /// two sets are disjoint — a live id is removed from `restorable` — so the
    /// session-manager surface can show `owned` distinctly from `detachedRestorable`.
    public static func reachability(
        groups: [SessionGroup],
        recentlyClosed: [RecentlyClosedWorkspace],
        lastClosedTransient: RecentlyClosedWorkspace?
    ) -> (livePane: Set<TerminalSessionID>, restorable: Set<TerminalSessionID>) {
        // Include remote-owned pane IDs: their local carriers are owned too.
        var livePane = Set<TerminalSessionID>()
        for group in groups {
            for session in group.sessions {
                session.layout.forEachPane { livePane.insert($0.terminalSessionID) }
            }
        }
        var restorable = Set<TerminalSessionID>()
        for closed in recentlyClosed {
            closed.layout.forEachPane { restorable.insert($0.terminalSessionID) }
        }
        lastClosedTransient?.layout.forEachPane { restorable.insert($0.terminalSessionID) }
        return (livePane, restorable.subtracting(livePane))
    }

    public static func reachableSessionIDs(
        groups: [SessionGroup],
        recentlyClosed: [RecentlyClosedWorkspace],
        lastClosedTransient: RecentlyClosedWorkspace?
    ) -> Set<TerminalSessionID> {
        let r = reachability(groups: groups, recentlyClosed: recentlyClosed, lastClosedTransient: lastClosedTransient)
        return r.livePane.union(r.restorable)
    }

    /// The process tree tells us whether a session is idle now. Its creation
    /// timestamp measures session age, not how long it has been idle.
    static func isExpired(
        _ daemon: LiveDaemon, idle: Bool, pinned: Bool, capThresholdSeconds: Int?, now: Int
    ) -> Bool {
        guard let capThresholdSeconds, capThresholdSeconds > 0, idle, !pinned,
            daemon.createdEpoch >= 0, daemon.createdEpoch <= now
        else { return false }
        return now - daemon.createdEpoch >= capThresholdSeconds
    }

    /// A file observed in an amx directory, as input to a stale-file sweep
    /// (`staleStatusFiles` for `$TMPDIR/amx/*.status.jsonl`, `staleSessionLogs`
    /// for `$TMPDIR/amx/logs/<uuid>.log[.old]`). `modifiedEpoch` is the mtime.
    public struct FileCandidate: Equatable {
        public let filename: String
        public let modifiedEpoch: Int

        public init(filename: String, modifiedEpoch: Int) {
            self.filename = filename
            self.modifiedEpoch = modifiedEpoch
        }
    }

    /// Session id embedded in a per-attach status filename
    /// (`<lowercase-uuid>-<8 lowercase hex>.status.jsonl`, minted by
    /// `AmxBackend.makeStatusChannel`), or nil for anything else. Strict on
    /// purpose: GC must never delete a file it cannot positively attribute
    /// to a minted session. Deliberate scope ceiling: hand-named sessions
    /// (`amx attach dev`) also mint status files but are never candidates —
    /// same sparing rule as the daemon reaper's `isUUIDShaped` gate. Their
    /// volume is dev-only; widen only with a name-set cross-check. A
    /// same-UID process can also squat `<live-uuid>-<any hex>` to keep its
    /// own junk file spared — nuisance only, it already has full
    /// same-user filesystem access.
    public static func statusFileSessionID(_ filename: String) -> TerminalSessionID? {
        let suffix = ".status.jsonl"
        guard filename.hasSuffix(suffix) else { return nil }
        let stem = filename.dropLast(suffix.count)
        guard stem.count == 45 else { return nil }  // uuid(36) + "-" + token(8)
        let uuid = String(stem.prefix(36))
        let separatorIndex = stem.index(stem.startIndex, offsetBy: 36)
        let token = stem[stem.index(after: separatorIndex)...]
        func isLowercaseHex(_ c: Character) -> Bool {
            ("0"..."9").contains(c) || ("a"..."f").contains(c)
        }
        guard isUUIDShaped(uuid),
            stem[separatorIndex] == "-",
            token.allSatisfy(isLowercaseHex)
        else { return nil }
        return TerminalSessionID(rawValue: uuid)
    }

    /// A status file must be at least this old (relative to sweep start)
    /// before it can be deleted. Another app instance mints its status file
    /// BEFORE `amx attach` registers the daemon — during a slow (remote)
    /// preflight that gap is seconds, and such a session is in neither this
    /// instance's `owned` set nor `amx list` yet. Leaked orphans are hours
    /// to days old, so a wide grace costs nothing: they're gone next launch.
    public static let statusFileGraceSeconds = 3600

    /// Launch-GC sweep for leaked per-attach status files: every attach mints
    /// a fresh file and only a clean `AmxStatusFileWatcher.stop()` removes it,
    /// so crashes and force-kills accumulate orphans forever — mostly as
    /// stale GENERATIONS of sessions that are still alive, so sparing by
    /// session id would keep the actual backlog forever.
    ///
    /// A file is deletable unless one of three things protects it:
    /// - its session has an attached client (`attached`, from `amx list`
    ///   `clients > 0`): an active status channel can only belong to an
    ///   attach process, and a quiet long-lived attach's file mtime can be
    ///   arbitrarily old, so attachment — not recency — is the discriminator
    ///   for "current channel". One session can hold several simultaneously
    ///   active channels (pop-up mirror), which is why no newest-N heuristic
    ///   is safe here.
    /// - it is inside the grace window (covers an in-flight attach whose
    ///   daemon/client is not visible in `amx list` yet — including another
    ///   app instance's).
    /// - its name cannot be positively attributed to a minted session.
    ///
    /// Sessions whose only clients are leaked orphan attach processes
    /// (Interactive-Buffoonery/awesomux#183) are spared too — the safe
    /// direction; their files become collectable once #183 reaps orphans.
    public static func staleStatusFiles(
        candidates: [FileCandidate],
        attached: Set<TerminalSessionID>,
        gcStart: Int,
        graceSeconds: Int = statusFileGraceSeconds
    ) -> [String] {
        candidates.compactMap { candidate in
            guard let id = statusFileSessionID(candidate.filename),
                !attached.contains(id),
                candidate.modifiedEpoch < gcStart - graceSeconds
            else { return nil }
            return candidate.filename
        }
    }

    /// Session id embedded in a per-session log filename under
    /// `$TMPDIR/amx/logs/`. zmx writes `<session_name>.log` and rotates it to
    /// `<session_name>.log.old` at 5 MB (`LogSystem.rotate`), so BOTH shapes
    /// are attributable to the same session. awesoMux session names are minted
    /// lowercase UUIDs, so this returns the id only for `<uuid>.log[.old]`.
    /// Same strict-attribution ceiling as `statusFileSessionID`: the global
    /// `zmx.log` (non-UUID stem) and hand-named sessions are never candidates,
    /// so GC only ever deletes a log it can positively attribute to a minted
    /// session. `.log.old` naturally sorts against the same id, keeping a
    /// rotated dead session's pair reclaimed together.
    public static func logFileSessionID(_ filename: String) -> TerminalSessionID? {
        let stem: Substring
        if filename.hasSuffix(".log") {
            stem = filename.dropLast(4)
        } else if filename.hasSuffix(".log.old") {
            stem = filename.dropLast(8)
        } else {
            return nil
        }
        guard stem.count == 36, isUUIDShaped(String(stem)) else { return nil }
        return TerminalSessionID(rawValue: String(stem))
    }

    /// Launch-GC sweep for leaked per-session log files: zmx opens the log at
    /// daemon spawn and only a dead session's file lingers, so orphans pile up
    /// forever (37 observed, Interactive-Buffoonery/awesomux#184).
    ///
    /// Unlike status files (one per attach, so `attached` is the discriminator),
    /// there is exactly one live log — plus at most one rotated `.old` — per
    /// session NAME. So a log is spared unless one of these protects it:
    /// - its session has a LIVE daemon (`liveSessionIDs`, any client count).
    ///   The current `<uuid>.log` is held open by the daemon (any client
    ///   count) and actively written; its rotated `<uuid>.log.old` is a closed
    ///   file (zmx closes it before renaming, `LogSystem.rotate`) but is
    ///   retained as bounded diagnostic history — at most one per session,
    ///   reclaimed with the current log once the session dies. Sparing it does
    ///   not affect rotation: zmx's `rename(2)` replaces any existing `.old`.
    /// - it is inside the grace window. Log-specific rationale (do NOT reuse the
    ///   status file's): the daemon creates the log at spawn, at the same moment
    ///   it registers in `amx list`, so the gap is near-zero. Grace only covers
    ///   a slow launch where we observe the file a beat before the daemon shows
    ///   up in the list snapshot.
    /// - its session is `owned` (a live pane or a restorable/recently-closed
    ///   entry). Closes the log-path resurrection race: because logs reuse one
    ///   path per session NAME (status files do not — each attach mints a fresh
    ///   token), a session dead at the list snapshot but recreated by restore
    ///   before unlink reopens the SAME path (`LogSystem.init` seeks to end
    ///   without touching mtime, so a mtime re-stat would not catch it).
    ///   `owned` is captured pre-restore, so it already names every id THIS
    ///   instance can recreate this launch — sparing it fences the in-process
    ///   race deterministically without a second `amx list`. (It does not fence
    ///   a second same-profile instance recreating a session between our list
    ///   and unlink; like the rest of this subsystem that residual rests on the
    ///   grace window — see issue #184.) Cost is bounded and not a leak: a log
    ///   is spared only while its session stays reachable in the workspace tree
    ///   (≤2 files per id), and becomes collectable the launch after the session
    ///   leaves `owned`.
    /// - its name cannot be positively attributed to a minted session.
    public static func staleSessionLogs(
        candidates: [FileCandidate],
        liveSessionIDs: Set<TerminalSessionID>,
        owned: Set<TerminalSessionID>,
        gcStart: Int,
        graceSeconds: Int = statusFileGraceSeconds
    ) -> [String] {
        candidates.compactMap { candidate in
            guard let id = logFileSessionID(candidate.filename),
                !liveSessionIDs.contains(id),
                !owned.contains(id),
                candidate.modifiedEpoch < gcStart - graceSeconds
            else { return nil }
            return candidate.filename
        }
    }

    /// Instrumentation for the restore-attach race
    /// (Interactive-Buffoonery/awesomux#184): the status files that would be
    /// deleted RIGHT NOW if their session were not attached — attributable,
    /// past the grace window, and spared solely by the `attached` gate — plus
    /// how many distinct sessions they span. This is the direct measure of what
    /// the attach gate keeps alive. It is still an UPPER BOUND on leaked stale
    /// generations: a session's legitimately-current channel that happens to
    /// have an old mtime also counts, and a session can hold several
    /// simultaneous live channels (pop-up mirror) — which is exactly why no
    /// newest-N reclamation is safe. "Measure first" (issue): the caller emits
    /// this every sweep INCLUDING zero, so a run of zeros is a real observation
    /// (the race is not losing) rather than an absent, ambiguous log line.
    public static func attachGateSparedStatusFiles(
        candidates: [FileCandidate],
        attached: Set<TerminalSessionID>,
        gcStart: Int,
        graceSeconds: Int = statusFileGraceSeconds
    ) -> (files: Int, sessions: Int) {
        var sessions = Set<TerminalSessionID>()
        var files = 0
        for candidate in candidates {
            guard let id = statusFileSessionID(candidate.filename),
                attached.contains(id),
                candidate.modifiedEpoch < gcStart - graceSeconds
            else { continue }
            files += 1
            sessions.insert(id)
        }
        return (files, sessions.count)
    }

    /// Ordinary sessions require opt-in cleanup. Disposable SSH carriers have
    /// no restorable shell and only need the shared identity and live-pane checks.
    public static func reapable(
        live: [LiveDaemon],
        owned: Set<TerminalSessionID>,
        livePane: Set<TerminalSessionID>,
        idle: Set<TerminalSessionID>,
        pinned: Set<TerminalSessionID>,
        capThresholdSeconds: Int?,
        gcStart: Int
    ) -> [LiveDaemon] {
        var seen = Set<TerminalSessionID>()
        return live.filter { daemon in
            guard seen.insert(daemon.id).inserted, isUUIDShaped(daemon.id.rawValue),
                daemon.clients == 0, daemon.createdEpoch < gcStart,
                !livePane.contains(daemon.id)
            else { return false }
            if daemon.recoveryMetadata?.isRemoteCarrier == true { return true }
            return !owned.contains(daemon.id)
                && isExpired(
                    daemon, idle: idle.contains(daemon.id), pinned: pinned.contains(daemon.id),
                    capThresholdSeconds: capThresholdSeconds, now: gcStart
                )
        }
    }

    // MARK: - Orphan attach client GC (Interactive-Buffoonery/awesomux#183)

    /// A listed session's OWN daemon pid, or nil when it cannot be established.
    ///
    /// `amx list` publishes the daemon's forkpty SHELL CHILD in `pid`, never
    /// the daemon itself, so every consumer that means "the daemon" has to
    /// resolve it: `daemonPID` where the daemon publishes it, otherwise the
    /// listed pid's parent — the process that forkpty'd that shell. The parent
    /// term is the only one covering daemons from builds predating
    /// `daemon_pid`, which is the entire inherited population on the first
    /// launch after upgrade.
    ///
    /// nil is reachable in production, not a theoretical branch:
    /// `AmxBackend.currentProcessSnapshot()` caps `ps` output at 4 MB, and a
    /// truncated snapshot silently drops rows. A daemon that publishes no
    /// `daemon_pid` and whose shell row was one of the dropped ones has no
    /// resolution left. Callers must treat that as "unknown", never as
    /// evidence about what the process is.
    public static func resolvedDaemonPID(_ daemon: LiveDaemon, in snapshot: [ProcEntry]) -> Int32? {
        if let published = daemon.daemonPID { return published }
        // pid 1 is launchd: a shell already reparented to it names no daemon.
        guard let ppid = snapshot.first(where: { $0.pid == daemon.pid })?.ppid, ppid > 1 else { return nil }
        return ppid
    }

    /// Every pid that might BE a live daemon rather than a leaked attach
    /// client — the exclusion set both orphan passes below fence against —
    /// or nil when any live daemon's own pid is unresolvable.
    ///
    /// The listed `pid`s are in the set too (a shell is never an attach
    /// client, and dropping the term would be a silent widening), but they are
    /// not the point: without the resolved daemon pids, a daemon inherited
    /// from a previous app run clears every orphan fence at once — it keeps
    /// the client's `amx attach <uuid>` argv (it forks without exec'ing), its
    /// client died with the old app so `ppid == 1`, and it easily outlives
    /// `orphanAttachMinAgeSeconds` — and gets SIGTERMed on launch.
    ///
    /// nil is all-or-nothing on purpose. A partial set is worse than no set:
    /// the unresolvable daemon is missing from it, which is exactly the input
    /// that makes this pass SIGTERM a live daemon. Callers must skip the
    /// sweep, matching the fail-dangerous stance the rest of this pass takes
    /// on unreadable input. Cost of skipping: a genuinely leaked attach client
    /// survives one more launch. Cost of the alternative: the user's running
    /// agent work dies.
    ///
    /// A reused pid can only add an extra exclusion, which is the safe
    /// direction — over-excluding costs a leaked client, under-excluding
    /// destroys running work.
    public static func liveDaemonPIDs(live: [LiveDaemon], snapshot: [ProcEntry]) -> Set<Int32>? {
        var pids = Set(live.map(\.pid))
        for daemon in live {
            guard let resolved = resolvedDaemonPID(daemon, in: snapshot) else { return nil }
            pids.insert(resolved)
        }
        return pids
    }

    /// A crashed/force-killed app leaves its `amx attach <uuid>` child
    /// orphaned to launchd (macOS reparents to pid 1 — verified empirically,
    /// not assumed). That child blocks reading stdin forever with no
    /// timeout, keeping its daemon's `clients` count >= 1 and permanently
    /// defeating `reapable`.
    ///
    /// Cheap first pass over the `ps` snapshot already fetched for busy/idle
    /// classification (no extra IO). Intentionally a shortlist, not a kill
    /// decision: `comm` alone can't distinguish an attach client from the
    /// daemon itself (same binary), so a live daemon pid must still be
    /// excluded via `daemonPIDs`, and `comm` needs basename normalization
    /// because `ps comm=` reports the full executable path for anything
    /// outside `/bin`, `/usr/bin` (e.g. a bundled `.../amx`) — confirmed live
    /// on this machine, not assumed from `/bin/zsh`-shaped test fixtures.
    public static func candidateOrphanAttachPIDs(
        snapshot: [ProcEntry],
        daemonPIDs: Set<Int32>,
        executableName: String
    ) -> [Int32] {
        snapshot.compactMap { entry -> Int32? in
            guard ShellRecognition.basename(entry.command) == executableName,
                entry.ppid == 1,
                !daemonPIDs.contains(entry.pid)
            else { return nil }
            return entry.pid
        }.sorted()
    }

    /// One `ps -p <pids> -o pid=,ppid=,etime=,args=` row for a candidate
    /// pid. `args` is deliberately the LAST `-o` field: BSD `ps` truncates a
    /// text column to a computed width unless it is the final field —
    /// confirmed live (a mid-list `comm=` showed `/usr/libexec/log`,
    /// truncated, while the same field last showed the full
    /// `/usr/libexec/logd`). `etime` stays a safe fixed-width middle field.
    ///
    /// ponytail: whitespace-splitting `args` cannot unambiguously separate
    /// argv0 from the subcommand if the exec'd path itself contains a space
    /// (an install location like `/Applications/awesoMux Dev.app/...`) —
    /// `argv0` would truncate at the first space and fail the basename
    /// check in `confirmedOrphanAttachSamples`, missing that orphan (a false
    /// negative, the safe direction — never a false-positive kill). Ceiling:
    /// resolve the executable path via `proc_pidpath()`/libproc instead of
    /// parsing `args` text if a space-containing install path is ever real.
    public struct AttachProcessSample: Equatable, Sendable {
        public let pid: Int32
        public let ppid: Int32
        public let etimeSeconds: Int
        /// `args` split on its first three tokens: argv0 (executable path as
        /// exec'd), the subcommand (`attach`, `list`, `kill`, ...), and — for
        /// `attach` — the session id argument, needed to enforce the same
        /// `isUUIDShaped` fence `reapable()` already applies to daemons (a
        /// hand-run `amx attach dev` must never be a GC candidate here
        /// either — see `confirmedOrphanAttachSamples`).
        public let argv0: String
        public let subcommand: String?
        public let sessionArgument: String?

        public init(
            pid: Int32, ppid: Int32, etimeSeconds: Int, argv0: String,
            subcommand: String?, sessionArgument: String?
        ) {
            self.pid = pid
            self.ppid = ppid
            self.etimeSeconds = etimeSeconds
            self.argv0 = argv0
            self.subcommand = subcommand
            self.sessionArgument = sessionArgument
        }
    }

    /// Parses `ps -p <pids> -o pid=,ppid=,etime=,args=` output. `maxSplits:
    /// 3` keeps everything from the session-id argument onward joined as one
    /// trailing element rather than shredding it — `amx attach <uuid>` has no
    /// further arguments today, so the third split element IS the session id.
    public static func parseAttachProcessSamples(_ raw: String) -> [AttachProcessSample] {
        var result: [AttachProcessSample] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4,
                let pid = Int32(parts[0]),
                let ppid = Int32(parts[1]),
                let etime = parseEtimeSeconds(String(parts[2]))
            else { continue }
            let argsTokens = parts[3].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard let argv0 = argsTokens.first else { continue }
            let subcommand = argsTokens.count > 1 ? String(argsTokens[1]) : nil
            let sessionArgument = argsTokens.count > 2 ? String(argsTokens[2]) : nil
            result.append(
                AttachProcessSample(
                    pid: pid, ppid: ppid, etimeSeconds: etime,
                    argv0: String(argv0), subcommand: subcommand, sessionArgument: sessionArgument
                ))
        }
        return result
    }

    /// BSD `ps etime=` is `[[dd-]hh:]mm:ss` (e.g. `05-22:03:16`, `01:23`,
    /// `00:01`). No locale/timezone dependence, unlike `lstart=` — the
    /// reason this field was chosen for the age fence over parsing a
    /// multi-token timestamp.
    static func parseEtimeSeconds(_ etime: String) -> Int? {
        var daysPart = 0
        var clock = etime
        if let dashIndex = etime.firstIndex(of: "-") {
            guard let days = Int(etime[etime.startIndex..<dashIndex]) else { return nil }
            daysPart = days
            clock = String(etime[etime.index(after: dashIndex)...])
        }
        let clockTokens = clock.split(separator: ":")
        let clockParts = clockTokens.compactMap { Int($0) }
        guard clockParts.count == clockTokens.count, !clockParts.isEmpty else { return nil }
        var seconds = 0
        for part in clockParts {
            seconds = seconds * 60 + part
        }
        return daysPart * 86400 + seconds
    }

    /// A leaked orphan is hours-to-days old (issue's own observed data: one
    /// spanned 5 days). A daemon mid-double-fork-daemonize is briefly
    /// `ppid == 1` before it registers in `amx list`, but that transition
    /// completes in milliseconds — this floor is a wide, cheap grace that
    /// cannot mistake a just-starting daemon for a leaked orphan (mirrors
    /// `statusFileGraceSeconds`'s "wide grace costs nothing" reasoning).
    public static let orphanAttachMinAgeSeconds = 60

    /// Second, narrow confirmation pass — run only when the cheap shortlist
    /// above is non-empty. Requires every fence at once: still alive, still
    /// orphaned, still not a daemon, positively an `attach` invocation (not
    /// `list`/`kill`/`send`/`history` — those exit in well under a second and
    /// would never clear `minAgeSeconds` from a genuine same-instance run,
    /// but a foreign/other-instance one-shot orphaned by an unrelated crash
    /// could; the subcommand check removes that ambiguity entirely rather
    /// than relying on timing), old enough to rule out an in-progress daemon
    /// startup race, AND attached to a UUID-shaped session — the exact same
    /// fence `reapable()` applies to daemons ("Only these are GC candidates,
    /// so a hand-run `amx attach dev` is never killed"). Without this fence
    /// an orphaned hand-run `amx attach dev` would be signaled by this pass
    /// even though the daemon side of GC always spares it.
    ///
    /// `localSessionSockets` is the profile fence (INT-914): the session names
    /// whose live socket sits in THIS launch's socket directory. Every fence
    /// above is process-local — a sister profile's daemon matches them all
    /// once its app relaunched and re-attached (it keeps the client's
    /// `amx attach <uuid>` argv and the `ppid == 1` its old instance's dying
    /// client left behind), and `daemonPIDs` cannot spare it: that set is
    /// built from THIS profile's `amx list` only. Where the session's socket
    /// file lives is the one ground truth that cannot cross profiles, so a
    /// session with no local socket is never this pass's to kill.
    public static func confirmedOrphanAttachSamples(
        samples: [AttachProcessSample],
        daemonPIDs: Set<Int32>,
        executableName: String,
        localSessionSockets: Set<String>,
        minAgeSeconds: Int = orphanAttachMinAgeSeconds
    ) -> [AttachProcessSample] {
        samples.compactMap { sample -> AttachProcessSample? in
            guard let sessionArgument = sample.sessionArgument, isUUIDShaped(sessionArgument),
                sample.ppid == 1,
                ShellRecognition.basename(sample.argv0) == executableName,
                sample.subcommand == "attach",
                !daemonPIDs.contains(sample.pid),
                sample.etimeSeconds >= minAgeSeconds,
                localSessionSockets.contains(sessionArgument)
            else { return nil }
            return sample
        }.sorted { $0.pid < $1.pid }
    }

    /// A targeted `ps` sample still describes the process confirmed earlier.
    /// Elapsed time may advance, but every identity-bearing field must remain
    /// stable. A lower elapsed time is evidence that the pid was reused.
    public static func isSameAttachProcess(
        _ current: AttachProcessSample,
        as expected: AttachProcessSample
    ) -> Bool {
        current.pid == expected.pid
            && current.ppid == expected.ppid
            && current.etimeSeconds >= expected.etimeSeconds
            && current.argv0 == expected.argv0
            && current.subcommand == expected.subcommand
            && current.sessionArgument == expected.sessionArgument
    }

}
