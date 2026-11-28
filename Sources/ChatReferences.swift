import AppKit
import CoreFoundation
import Darwin
import Foundation
import OSLog
import SQLite3

enum NativeChatReferences {
    struct Summary: Codable, Equatable, Sendable {
        let accounts: Int
        let chats: Int
        let missingRecords: Int
    }

    private struct Repair {
        let summary: Summary
        let additions: [String: [String]]
    }

    static let desktopBundleID = "com.openai.codex"
    private static let settingsDatabase = ".codex-global-state.sqlite"
    private static let contentOwner = "electron-renderer-content-owner"
    private static let ownerPrefix = "electron-owner-atoms:"
    private static let referencePrefix = "thread-reference-capability:"
    private static let zstdDecoder = ["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    private static let legacyBuilds = ["26.1111.21308": "27194", "26.1111.71704": "29030"]
    private static let logger = Logger(subsystem: "io.poteto.menubar", category: "chat-references")

    static func available() -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: desktopBundleID),
              let bundle = Bundle(url: app), bundle.bundleIdentifier == desktopBundleID else { return false }
        if FileManager.default.fileExists(atPath: nativeHome.appendingPathComponent(settingsDatabase).path) {
            return true
        }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return false }
        return legacyBuilds[version] == build
    }

    static func hasSharedSQLiteState(profile: URL) throws -> Bool {
        guard let path = try databasePath(settingsDatabase, in: profile) else { return false }
        return try withDatabase(path, writable: false) { db in
            guard try hasSettingsSchema(db) else { return false }
            let query = """
            SELECT value FROM settings WHERE scope = 'global' AND key = '\(contentOwner)'
              AND NOT EXISTS (SELECT 1 FROM settings
                              WHERE scope = 'global' AND key GLOB 'electron-account-renderer-state-*')
            """
            return try withStatement(db, query) { statement in
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let raw = sqliteText(statement, column: 0) else { return false }
                    return safeLabel(try JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) != nil
                case SQLITE_DONE: return false
                default: throw PotetoError.changed
                }
            }
        }
    }

    static func check(profile: URL) throws -> Summary? {
        if let path = try databasePath(settingsDatabase, in: profile) {
            return try withDatabase(path, writable: false) { try sqliteRepair($0, profile: profile)?.summary }
        }
        let file = profile.appendingPathComponent(".codex-global-state.json")
        guard let stamp = try NativeStateFile.snapshot(file) else { return nil }
        let data = try NativeStateFile.read(file, expected: stamp)
        return try makeRepair(jsonState(data), profile: profile)?.summary
    }

    @discardableResult
    static func apply(profile: URL, support: URL, isRunning: () -> Bool) throws -> Summary? {
        guard !isRunning() else { throw PotetoError.running }
        if let path = try databasePath(settingsDatabase, in: profile) {
            return try applySQLite(path, profile: profile, isRunning: isRunning)
        }
        let file = profile.appendingPathComponent(".codex-global-state.json")
        guard let stamp = try NativeStateFile.snapshot(file) else { return nil }
        let data = try NativeStateFile.read(file, expected: stamp)
        guard let repair = try makeRepair(jsonState(data), profile: profile) else { return nil }
        guard repair.summary.missingRecords > 0 else { return repair.summary }
        let updated = try insertJSON(repair.additions, into: data)
        guard !isRunning() else { throw PotetoError.running }
        guard try NativeStateFile.snapshot(file) == stamp else { throw PotetoError.changed }
        let backup = support.appendingPathComponent("chat-references-before-update.json")
        try PrivateFiles.write(data, to: backup, limit: NativeStateFile.limit)
        guard try PrivateFiles.read(backup, limit: NativeStateFile.limit) == data else { throw PotetoError.changed }
        try NativeStateFile.write(updated, to: file, expected: stamp) {
            guard !isRunning() else { throw PotetoError.running }
        }
        guard let after = try NativeStateFile.snapshot(file),
              try NativeStateFile.read(file, expected: after) == updated else { throw PotetoError.changed }
        reportRestored(repair.summary)
        return repair.summary
    }

    private static func jsonState(_ data: Data) throws -> [String: Any] {
        var parser = UniqueJSONKeys(bytes: Array(data))
        try parser.validate()
        guard let state = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PotetoError.projectState
        }
        return state
    }

    private static func makeRepair(_ state: [String: Any], profile: URL) throws -> Repair? {
        guard let owner = safeLabel(state[contentOwner]), owner != "signed-out",
              !state.keys.contains(where: { $0.hasPrefix("electron-account-renderer-state-") }) else { return nil }

        var owners: [String: [String: Any]] = [:]
        var known: Set<String> = []
        for (key, value) in state where key.hasPrefix(ownerPrefix) && key != ownerPrefix + "signed-out" {
            guard let atoms = value as? [String: Any] else { throw PotetoError.projectState }

            var supported: Set<String> = []
            for (name, flag) in atoms where name.hasPrefix(referencePrefix) {
                let id = String(name.dropFirst(referencePrefix.count))
                if let flag = flag as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue,
                   UUID(uuidString: id)?.uuidString.lowercased() == id {
                    supported.insert(id)
                }
            }
            let identity = atoms["local-document-identity"] as? [String: Any]
            let initialized = safeLabel(identity?["accountId"]) != nil && safeLabel(identity?["userId"]) != nil
            if initialized || !supported.isEmpty {
                owners[key] = atoms
                known.formUnion(supported)
            }
        }
        guard owners[ownerPrefix + owner] != nil, owners.count > 1 else { return nil }
        guard let hosts = (state["thread-project-membership-host-ids"] ?? [:]) as? [String: String] else {
            throw PotetoError.projectState
        }
        let keys = try localThreadIDs(in: profile, candidates: known, hosts: hosts).sorted().map { referencePrefix + $0 }
        let additions = owners.mapValues { atoms in keys.filter { atoms[$0] == nil } }.filter { !$0.value.isEmpty }
        let total = additions.values.reduce(0) { $0 + $1.count }
        return Repair(summary: Summary(accounts: owners.count, chats: keys.count, missingRecords: total), additions: additions)
    }

    private static func insertJSON(_ additions: [String: [String]], into data: Data) throws -> Data {
        var parser = UniqueJSONKeys(bytes: Array(data))
        let ranges = try parser.objectMembers()
        var edits: [(index: Int, insert: Data)] = []
        for (scope, keys) in additions {
            guard let end = ranges[scope]?.upperBound, data[end - 1] == 125 else { throw PotetoError.projectState }
            let fields = keys.map { "\"\($0)\":true" }.joined(separator: ",")
            edits.append((end - 1, Data(("," + fields).utf8)))
        }
        var updated = data
        for edit in edits.sorted(by: { $0.index > $1.index }) {
            updated.insert(contentsOf: edit.insert, at: edit.index)
        }
        guard updated.count <= NativeStateFile.limit else { throw PotetoError.projectState }
        return updated
    }

    private static func hasSettingsSchema(_ db: OpaquePointer) throws -> Bool {
        let schema = """
        SELECT (SELECT user_version FROM pragma_user_version) = 1
          AND EXISTS (SELECT 1 FROM pragma_table_list('settings')
                      WHERE schema = 'main' AND type = 'table' AND ncol = 3 AND wr = 1)
          AND (SELECT count(*) FROM pragma_table_info('settings')
               WHERE upper(type) = 'TEXT' AND "notnull" = 1
                 AND ((name = 'scope' AND pk = 1) OR (name = 'key' AND pk = 2) OR (name = 'value' AND pk = 0))) = 3
          AND NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'trigger' AND tbl_name = 'settings')
        """
        return try withStatement(db, schema) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw PotetoError.changed }
            return sqlite3_column_int(statement, 0) == 1
        }
    }

    private static func sqliteRepair(_ db: OpaquePointer, profile: URL) throws -> Repair? {
        guard try hasSettingsSchema(db) else { return nil }
        let query = """
        SELECT scope, key, value FROM settings
        WHERE (scope = 'global' AND
              (key IN ('\(contentOwner)', 'thread-project-membership-host-ids') OR key GLOB 'electron-account-renderer-state-*'))
           OR (scope GLOB '\(ownerPrefix)*' AND scope <> '\(ownerPrefix)signed-out'
               AND (key = 'local-document-identity' OR key GLOB '\(referencePrefix)*'))
        """
        let state: [String: Any] = try withStatement(db, query) { statement in
            var globals: [String: Any] = [:]
            var owners: [String: [String: Any]] = [:]
            var row = sqlite3_step(statement)
            while row == SQLITE_ROW {
                guard let scope = sqliteText(statement, column: 0),
                      let key = sqliteText(statement, column: 1),
                      let raw = sqliteText(statement, column: 2) else { throw PotetoError.projectState }
                let value = try JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)
                if scope == "global" { globals[key] = value }
                else { owners[scope, default: [:]][key] = value }
                row = sqlite3_step(statement)
            }
            guard row == SQLITE_DONE else { throw PotetoError.changed }
            for (scope, atoms) in owners { globals[scope] = atoms }
            return globals
        }
        return try makeRepair(state, profile: profile)
    }

    private static func applySQLite(_ path: String, profile: URL, isRunning: () -> Bool) throws -> Summary? {
        try withDatabase(path, writable: true) { db in
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw PotetoError.changed }
            defer {
                if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            }
            guard let repair = try sqliteRepair(db, profile: profile) else { return nil }
            guard repair.summary.missingRecords > 0 else { return repair.summary }
            guard !isRunning() else { throw PotetoError.running }
            let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try withStatement(db, "INSERT INTO settings (scope, key, value) VALUES (?1, ?2, 'true')") { statement in
                for (scope, keys) in repair.additions {
                    for key in keys {
                        guard sqlite3_bind_text(statement, 1, scope, -1, copyText) == SQLITE_OK,
                              sqlite3_bind_text(statement, 2, key, -1, copyText) == SQLITE_OK,
                              sqlite3_step(statement) == SQLITE_DONE,
                              sqlite3_reset(statement) == SQLITE_OK else { throw PotetoError.changed }
                    }
                }
            }
            guard !isRunning() else { throw PotetoError.running }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw PotetoError.changed }
            reportRestored(repair.summary)
            return repair.summary
        }
    }

    private static func databasePath(_ name: String, in profile: URL) throws -> String? {
        var info = stat()
        if lstat(profile.appendingPathComponent(name).path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw PotetoError.privateFile
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              (info.st_mode & 0o022) == 0,
              lstat(profile.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0,
              let resolvedProfile = realpath(profile.path, nil) else {
            throw PotetoError.privateFile
        }
        defer { free(resolvedProfile) }
        return String(cString: resolvedProfile) + "/" + name
    }

    private static func withDatabase<Result>(_ path: String, writable: Bool, _ use: (OpaquePointer) throws -> Result) throws -> Result {
        var db: OpaquePointer?
        let mode = writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        let result = sqlite3_open_v2(path, &db, mode | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(db) }
        guard result == SQLITE_OK, let db else { throw PotetoError.changed }
        return try use(db)
    }

    private static func withStatement<Result>(_ db: OpaquePointer, _ query: String, _ use: (OpaquePointer) throws -> Result) throws -> Result {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_prepare_v2(db, query, -1, &statement, nil)
        if result == SQLITE_BUSY || result == SQLITE_LOCKED { throw PotetoError.changed }
        guard result == SQLITE_OK, let statement else { throw PotetoError.projectState }
        return try use(statement)
    }

    private static func sqliteText(_ statement: OpaquePointer, column: Int32) -> String? {
        guard let raw = sqlite3_column_text(statement, column) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: raw, count: Int(sqlite3_column_bytes(statement, column))), encoding: .utf8)
    }

    private static func localThreadIDs(in profile: URL, candidates: Set<String>, hosts: [String: String]) throws -> Set<String> {
        guard let index = try databasePath("state_5.sqlite", in: profile) else { return [] }
        let sessions = profile.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
        let query = """
        SELECT id, rollout_path, EXISTS (
            SELECT 1 FROM thread_dynamic_tools WHERE thread_id = threads.id AND name = 'read_thread'
        )
        FROM threads
        WHERE archived = 0 AND originator = 'Codex Desktop' AND thread_source = 'user'
            AND model_provider = 'openai' AND attached_thread_parent_id IS NULL
        """
        return try withDatabase(index, writable: false) { db in
            try withStatement(db, query) { statement in
                var found: Set<String> = []
                var next = sqlite3_step(statement)
                while next == SQLITE_ROW {
                    if let id = sqliteText(statement, column: 0), UUID(uuidString: id)?.uuidString.lowercased() == id,
                       hosts[id, default: "local"] == "local",
                       let path = sqliteText(statement, column: 1), let history = localHistory(path, in: sessions),
                       candidates.contains(id) || sqlite3_column_int(statement, 2) == 1 ||
                           headerDeclaresReadThread(id: id, history: history) {
                        found.insert(id)
                    }
                    next = sqlite3_step(statement)
                }
                guard next == SQLITE_DONE else { throw PotetoError.changed }
                return found
            }
        }
    }

    private static func localHistory(_ path: String, in sessions: URL) -> URL? {
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl") else { return nil }
        let url = URL(fileURLWithPath: path)
        return [url, url.appendingPathExtension("zst")].first { file in
            var info = stat()
            return lstat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG &&
                info.st_uid == getuid() && info.st_size > 0 &&
                file.resolvingSymlinksInPath().path.hasPrefix(sessions.path + "/")
        }
    }

    private static func headerDeclaresReadThread(id: String, history: URL) -> Bool {
        let fd = open(history.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard history.pathExtension == "zst" else { return headerDeclaresReadThread(id: id, input: input) }
        guard let zstdDecoder else { return false }

        let decoder = Process()
        let output = Pipe()
        decoder.executableURL = URL(fileURLWithPath: zstdDecoder)
        decoder.arguments = ["-d", "-c", "--memory=64MB"]
        decoder.standardInput = input
        decoder.standardOutput = output
        decoder.standardError = FileHandle.nullDevice
        do { try decoder.run() } catch { return false }
        defer {
            try? output.fileHandleForReading.close()
            if decoder.isRunning { decoder.terminate() }
            decoder.waitUntilExit()
        }
        return headerDeclaresReadThread(id: id, input: output.fileHandleForReading)
    }

    private static func headerDeclaresReadThread(id: String, input: FileHandle) -> Bool {
        let limit = 1_048_576
        var header = Data()
        while header.count < limit, !Task.isCancelled,
              let chunk = try? input.read(upToCount: min(16_384, limit - header.count)), !chunk.isEmpty {
            guard let newline = chunk.firstIndex(of: 10) else {
                header.append(chunk)
                continue
            }
            header.append(contentsOf: chunk.prefix(upTo: newline))
            guard let record = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
                  record["type"] as? String == "session_meta",
                  let meta = record["payload"] as? [String: Any], meta["id"] as? String == id,
                  let tools = (meta["dynamic_tools"] ?? meta["dynamicTools"]) as? [[String: Any]] else { return false }
            return tools.contains { tool in
                if tool["name"] as? String == "read_thread" { return true }
                return (tool["tools"] as? [[String: Any]])?.contains { $0["name"] as? String == "read_thread" } == true
            }
        }
        return false
    }

    static func observerReady() {
        logger.notice("Watching for normal Codex desktop exit to update local chat references")
    }

    private static func reportRestored(_ summary: Summary) {
        logger.notice("Restored \(summary.missingRecords, privacy: .public) local chat reference records for \(summary.accounts, privacy: .public) accounts")
    }

    static func reportSkipped() {
        logger.error("Could not update local Codex chat references")
    }
}
