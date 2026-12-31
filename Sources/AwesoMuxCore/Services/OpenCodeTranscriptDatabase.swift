import Darwin
import Foundation
import SecureFileIO
import SQLite3

/// Reads a bounded OpenCode session snapshot directly from its live SQLite store.
public enum OpenCodeTranscriptDatabase {
    static let databaseFileName = "opencode.db"
    public static let maximumTurns = 256
    public static let maximumParts = 4_096
    /// Leaves expansion room above the rendered-document budget while bounding
    /// hostile SQLite payloads far below the independent row caps.
    public static let maximumSourceBytes = 8 * 1_024 * 1_024
    static let maximumPartBytes = 256 * 1_024
    static let maximumMessageBytes = 64 * 1_024

    public static func read(
        dataHome: URL,
        sessionID: String,
        maximumTurns: Int = maximumTurns,
        maximumParts: Int = maximumParts,
        maximumSourceBytes: Int = maximumSourceBytes,
        effectiveUID: uid_t = geteuid()
    ) -> Result<OpenCodeTranscriptSnapshot, AgentTranscriptUnavailable> {
        let databaseURL = dataHome.resolvingSymlinksInPath().appending(path: databaseFileName)
        let database: OpaquePointer
        switch openDatabase(databaseURL, effectiveUID: effectiveUID) {
        case .failure(let error): return .failure(error)
        case .success(let connection): database = connection
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1_000)
        guard sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil) == SQLITE_OK else {
            return .failure(.databaseUnavailable)
        }

        let isV2 = tableExists("session_v2", database: database)
        let sessionTable = isV2 ? "session_v2" : "session"
        switch sessionExists(database: database, sessionID: sessionID, table: sessionTable) {
        case .success(false): return .failure(.notFound)
        case .failure: return .failure(.databaseUnavailable)
        case .success(true): break
        }

        let turnLimit = min(max(1, maximumTurns), Int(Int32.max) - 1)
        let partLimit = min(max(1, maximumParts), Int(Int32.max) - 1)
        let sourceByteLimit = max(1, maximumSourceBytes)
        let sql = transcriptQuery(isV2: isV2)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else {
            return .failure(.databaseUnavailable)
        }
        defer { sqlite3_finalize(statement) }
        guard bind(sessionID, to: 1, in: statement) == SQLITE_OK,
            sqlite3_bind_int(statement, 2, Int32(clamping: turnLimit + 1)) == SQLITE_OK,
            sqlite3_bind_int(statement, 3, Int32(clamping: turnLimit)) == SQLITE_OK,
            sqlite3_bind_int(statement, 4, Int32(clamping: maximumMessageBytes)) == SQLITE_OK,
            sqlite3_bind_int(statement, 5, Int32(clamping: maximumPartBytes)) == SQLITE_OK,
            sqlite3_bind_int(statement, 6, Int32(clamping: partLimit + 1)) == SQLITE_OK
        else {
            return .failure(.databaseUnavailable)
        }

        let limits = Limits(turns: turnLimit, parts: partLimit, bytes: sourceByteLimit)
        return readMessages(statement, databaseURL: databaseURL, isV2: isV2, limits: limits)
    }

    private static func openDatabase(
        _ databaseURL: URL, effectiveUID: uid_t
    ) -> Result<OpaquePointer, AgentTranscriptUnavailable> {
        let path = databaseURL.path
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            return .failure(errno == ENOENT ? .notFound : .databaseUnavailable)
        }
        guard metadata.st_uid == effectiveUID,
            metadata.st_mode & S_IFMT == S_IFREG
        else {
            return .failure(.databaseUnavailable)
        }

        let openPath: String
        do {
            let handle = try SecureFileReader.open(
                at: databaseURL,
                effectiveUID: effectiveUID,
                symlinkPolicy: .rejectFinalComponent
            )
            openPath = handle.resolvedURL.path
        } catch {
            return .failure(.databaseUnavailable)
        }

        guard let (sqlitePath, flags) = sqliteLocation(for: openPath) else {
            return .failure(.databaseUnavailable)
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2(sqlitePath, &database, flags, nil) == SQLITE_OK,
            let database
        else {
            if let database { sqlite3_close(database) }
            return .failure(.databaseUnavailable)
        }
        return .success(database)
    }

    private static func sqliteLocation(for openPath: String) -> (String, Int32)? {
        let walPath = openPath + "-wal"
        let sharedMemoryPath = openPath + "-shm"
        let hasWALSidecars =
            FileManager.default.fileExists(atPath: walPath)
            || FileManager.default.fileExists(atPath: sharedMemoryPath)
        let sqlitePath: String
        var flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        if hasWALSidecars {
            sqlitePath = openPath
        } else {
            var components = URLComponents(
                url: URL(fileURLWithPath: openPath), resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "immutable", value: "1")]
            guard let immutablePath = components?.string else {
                return nil
            }
            sqlitePath = immutablePath
            flags |= SQLITE_OPEN_URI
        }
        return (sqlitePath, flags)
    }

    private struct Limits {
        let turns: Int
        let parts: Int
        let bytes: Int
    }

    private struct MessageBuffer {
        var descendingMessages: [OpenCodeTranscriptSnapshot.Message] = []
        var currentID: String?
        var currentData: Data?
        var currentParts: [OpenCodeTranscriptSnapshot.Part] = []

        mutating func flushCurrentMessage() {
            guard let currentID else { return }
            descendingMessages.append(
                OpenCodeTranscriptSnapshot.Message(id: currentID, data: currentData, parts: currentParts)
            )
        }

        mutating func append(_ part: OpenCodeTranscriptSnapshot.Part, id: String, statement: OpaquePointer) {
            if currentID == id {
                currentParts.append(part)
            } else {
                flushCurrentMessage()
                currentID = id
                currentData = OpenCodeTranscriptDatabase.data(at: 1, in: statement)
                currentParts = [part]
            }
        }
    }

    private static func readMessages(
        _ statement: OpaquePointer, databaseURL: URL, isV2: Bool, limits: Limits
    ) -> Result<OpenCodeTranscriptSnapshot, AgentTranscriptUnavailable> {
        var buffer = MessageBuffer()
        var rowCount = 0
        var candidateCount = 0
        var sourceByteCount = 0
        var sourceBudgetExceeded = false
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return .failure(.databaseUnavailable) }
            rowCount += 1
            candidateCount = max(candidateCount, Int(sqlite3_column_int(statement, 4)))
            guard rowCount <= limits.parts else { continue }

            let id = string(at: 0, in: statement)
            let isNewMessage = buffer.currentID != id
            let retainedRowBytes =
                Int(sqlite3_column_bytes(statement, 2))
                + (isNewMessage ? Int(sqlite3_column_bytes(statement, 1)) : 0)
            guard retainedRowBytes <= limits.bytes - sourceByteCount else {
                sourceBudgetExceeded = true
                break
            }
            sourceByteCount += retainedRowBytes

            let part = OpenCodeTranscriptSnapshot.Part(
                data: normalizedPart(data(at: 2, in: statement), isV2: isV2),
                byteCount: Int(sqlite3_column_int64(statement, 3))
            )
            buffer.append(part, id: id, statement: statement)
        }
        buffer.flushCurrentMessage()

        let messages = buffer.descendingMessages.reversed().map { message in
            OpenCodeTranscriptSnapshot.Message(
                id: message.id,
                data: message.data,
                parts: message.parts.reversed()
            )
        }
        return .success(
            OpenCodeTranscriptSnapshot(
                databaseURL: databaseURL,
                messages: messages,
                isTruncated: candidateCount > limits.turns || rowCount > limits.parts
                    || sourceBudgetExceeded
            )
        )
    }

    private static func normalizedPart(_ data: Data?, isV2: Bool) -> Data? {
        guard isV2, let data,
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["type"] as? String == "tool"
        else { return data }
        object["tool"] = object.removeValue(forKey: "name")
        if var state = object["state"] as? [String: Any] {
            state["output"] = state.removeValue(forKey: "content")
            object["state"] = state
        }
        return try? JSONSerialization.data(withJSONObject: object)
    }

}

extension OpenCodeTranscriptDatabase {
    private static func tableExists(_ name: String, database: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                database, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", -1, &statement, nil
            ) == SQLITE_OK, let statement
        else { return false }
        defer { sqlite3_finalize(statement) }
        guard bind(name, to: 1, in: statement) == SQLITE_OK else { return false }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func sessionExists(
        database: OpaquePointer,
        sessionID: String,
        table: String
    ) -> Result<Bool, AgentTranscriptUnavailable> {
        var statement: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                database, "SELECT 1 FROM \(table) WHERE id = ?1 LIMIT 1", -1, &statement, nil
            ) == SQLITE_OK,
            let statement
        else {
            return .failure(.databaseUnavailable)
        }
        defer { sqlite3_finalize(statement) }
        guard bind(sessionID, to: 1, in: statement) == SQLITE_OK else {
            return .failure(.databaseUnavailable)
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return .success(true)
        case SQLITE_DONE: return .success(false)
        default: return .failure(.databaseUnavailable)
        }
    }

    private static func bind(_ value: String, to index: Int32, in statement: OpaquePointer) -> Int32 {
        value.withCString { pointer in
            sqlite3_bind_text(
                statement,
                index,
                pointer,
                -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
        }
    }

    private static func string(at index: Int32, in statement: OpaquePointer) -> String {
        guard let text = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: text)
    }

    private static func data(at index: Int32, in statement: OpaquePointer) -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
            let bytes = sqlite3_column_blob(statement, index)
        else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }
}
