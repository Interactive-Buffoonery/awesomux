import AwesoMuxBridgeProtocol
import Foundation

/// Pure decision logic for launch-time orphan daemon GC (ADR-0011).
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
        func isHex(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) }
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
            guard let fields = listFields(tokens), let name = fields["name"], let id = TerminalSessionID(rawValue: name) else { continue }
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

    private static func listFields(_ tokens: [Substring]) -> [String: String]? {
        var fields: [String: String] = [:]
        for token in tokens {
            guard let separator = token.firstIndex(of: "=") else { continue }
            // `amx list` indents each line ("  name=…"), so trim the key.
            let key = token[..<separator].trimmingCharacters(in: .whitespaces)
            if fields[key] != nil, reservedListKey(key) {
                return nil
            }
            fields[key] = String(token[token.index(after: separator)...])
        }
        return fields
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
    /// signal.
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
                session.layout.forEachPane {
                    if !$0.isBrowser { livePane.insert($0.terminalSessionID) }
                }
            }
        }
        var restorable = Set<TerminalSessionID>()
        for closed in recentlyClosed {
            closed.layout.forEachPane {
                if !$0.isBrowser { restorable.insert($0.terminalSessionID) }
            }
        }
        lastClosedTransient?.layout.forEachPane {
            if !$0.isBrowser { restorable.insert($0.terminalSessionID) }
        }
        return (livePane, restorable.subtracting(livePane))
    }

    public static func reachableSessionIDs(
        groups: [SessionGroup],
        recentlyClosed: [RecentlyClosedWorkspace],
        lastClosedTransient: RecentlyClosedWorkspace?
    ) -> Set<TerminalSessionID> {
        let reachable = reachability(groups: groups, recentlyClosed: recentlyClosed, lastClosedTransient: lastClosedTransient)
        return reachable.livePane.union(reachable.restorable)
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

    public struct SessionSets: Sendable {
        let owned: Set<TerminalSessionID>
        let livePane: Set<TerminalSessionID>
        let idle: Set<TerminalSessionID>
        let pinned: Set<TerminalSessionID>

        public init(
            owned: Set<TerminalSessionID>, livePane: Set<TerminalSessionID>,
            idle: Set<TerminalSessionID>, pinned: Set<TerminalSessionID>
        ) {
            self.owned = owned
            self.livePane = livePane
            self.idle = idle
            self.pinned = pinned
        }
    }

    /// Ordinary sessions require opt-in cleanup. Disposable SSH carriers have
    /// no restorable shell and only need the shared identity and live-pane checks.
    public static func reapable(
        live: [LiveDaemon],
        sessions: SessionSets,
        capThresholdSeconds: Int?,
        gcStart: Int
    ) -> [LiveDaemon] {
        var seen = Set<TerminalSessionID>()
        return live.filter { daemon in
            guard seen.insert(daemon.id).inserted, isUUIDShaped(daemon.id.rawValue),
                daemon.clients == 0, daemon.createdEpoch < gcStart,
                !sessions.livePane.contains(daemon.id)
            else { return false }
            if daemon.recoveryMetadata?.isRemoteCarrier == true { return true }
            return !sessions.owned.contains(daemon.id)
                && isExpired(
                    daemon, idle: sessions.idle.contains(daemon.id), pinned: sessions.pinned.contains(daemon.id),
                    capThresholdSeconds: capThresholdSeconds, now: gcStart
                )
        }
    }
}
