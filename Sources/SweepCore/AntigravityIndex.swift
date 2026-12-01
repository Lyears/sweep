import Foundation
import SQLite3

/// Antigravity 自己记录的对话状态：哪些正在运行、被置顶、标星、归档，以及父子对话关系。
/// 只读。数据来自 `conversation_summaries.db` 和 `annotations/<uuid>.pbtxt`。
public struct AntigravityIndex {
    public struct Conversation {
        public var id: String
        public var status: String
        public var notFullyIdle: Bool
        public var parentID: String?
        public var nestingDepth: Int
        public var agentName: String
        public var lastModifiedAt: Date?
        public var lastUserInputAt: Date?
        public var archivedInFTS: Bool

        public var isRunning: Bool {
            notFullyIdle || status.contains("RUNNING") || status.contains("CANCELLING")
        }

        public var isSubagent: Bool {
            !(parentID ?? "").isEmpty || nestingDepth > 0 || !agentName.isEmpty
        }
    }

    public struct Annotation {
        public var pinned = false
        public var starred = false
        public var archived = false
        public var lastUserViewAt: Date?
        public var sideQuestionIDs: [String] = []
    }

    public enum LoadError: Error {
        case database(String)
    }

    public private(set) var byID: [String: Conversation] = [:]
    public private(set) var annotations: [String: Annotation] = [:]
    public private(set) var parentOf: [String: String] = [:]
    /// 存在但无法解析的标注文件对应的对话 ID：拿不准就保留。
    public private(set) var unreadableAnnotations: Set<String> = []
    /// 数据库存在并且读出来了。
    public private(set) var hasDatabase = false

    /// 没有任何状态文件时返回空索引；数据库存在但读不懂时抛错，调用方此时不应删除任何 Antigravity 对话。
    public static func load(antigravityHome: URL) throws -> AntigravityIndex {
        var index = AntigravityIndex()
        try index.loadDatabase(antigravityHome.appendingPathComponent("conversation_summaries.db"))
        index.loadAnnotations(antigravityHome.appendingPathComponent("annotations"))
        return index
    }

    public func isPinned(_ id: String) -> Bool { annotations[id]?.pinned == true }
    public func isStarred(_ id: String) -> Bool { annotations[id]?.starred == true }
    public func isArchived(_ id: String) -> Bool {
        annotations[id]?.archived == true || byID[id]?.archivedInFTS == true
    }
    public func isRunning(_ id: String) -> Bool { byID[id]?.isRunning == true }

    public func isSubagent(_ id: String) -> Bool {
        byID[id]?.isSubagent == true || parentOf[id] != nil
    }

    /// 沿着父对话一路找到最顶层的根对话。
    public func rootConversation(of id: String) -> String? {
        var current = id
        var seen: Set<String> = [id]
        while let parent = parentOf[current] {
            guard seen.insert(parent).inserted else { return nil }
            current = parent
        }
        return current == id ? nil : current
    }

    // MARK: - 状态数据库

    private mutating func loadDatabase(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw LoadError.database("打不开")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)

        let columns = Set(try Self.rows(db, "PRAGMA table_info(conversation_summaries)").compactMap { $0.count > 1 ? $0[1] : nil })
        guard columns.contains("conversation_id") else {
            throw LoadError.database("conversation_summaries 表结构不认识")
        }
        func column(_ name: String) -> String { columns.contains(name) ? name : "NULL" }

        // FTS 表里可能有归档标记；读不到或没有这张表时当作未归档
        var archivedInFTS: Set<String> = []
        if let ftsRows = try? Self.rows(db, "SELECT conversation_id, MAX(archived) FROM conversations_fts GROUP BY conversation_id") {
            for row in ftsRows {
                if let id = row[0]?.lowercased(), row[1] == "1" { archivedInFTS.insert(id) }
            }
        }

        // conversation_parents 记录了侧栏子问题或子 agent 的归属
        if let parentRows = try? Self.rows(db, "SELECT conversation_id, parent_id FROM conversation_parents") {
            for row in parentRows {
                guard let child = row[0]?.lowercased(), !child.isEmpty,
                      let parent = row[1]?.lowercased(), !parent.isEmpty else { continue }
                parentOf[child] = parent
            }
        }

        let sql = "SELECT conversation_id, \(column("status")), \(column("not_fully_idle")), "
            + "\(column("parent_conversation_id")), \(column("nesting_depth")), \(column("agent_name")), "
            + "\(column("last_modified_time")), \(column("last_user_input_time")) FROM conversation_summaries"
        for row in try Self.rows(db, sql) {
            guard let rawID = row[0], !rawID.isEmpty else { continue }
            let id = rawID.lowercased()
            let parent = row[3].flatMap { $0.isEmpty ? nil : $0.lowercased() }
            if let parent { parentOf[id] = parent }
            let conv = Conversation(
                id: id,
                status: row[1] ?? "",
                notFullyIdle: row[2] == "1" || row[2]?.lowercased() == "true",
                parentID: parent,
                nestingDepth: row[4].flatMap(Int.init) ?? 0,
                agentName: row[5] ?? "",
                lastModifiedAt: row[6].flatMap(Self.parseDate),
                lastUserInputAt: row[7].flatMap(Self.parseDate),
                archivedInFTS: archivedInFTS.contains(id)
            )
            byID[id] = conv
        }
        hasDatabase = true
    }

    // MARK: - 标注文件（pbtxt）

    private static let quotedStringRegex = try! NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
    private static let pinnedRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?pinned\s*:\s*true\b"#)
    private static let starredRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?starred\s*:\s*true\b"#)
    private static let archivedRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?archived\s*:\s*true\b"#)
    private static let viewTimeRegex = try! NSRegularExpression(pattern: #"last_user_view_time\s*:\s*\{[^}]*seconds\s*:\s*(-?\d+)"#)
    private static let sideQuestionRegex = try! NSRegularExpression(pattern: #"side_question_cascade_ids\s*:\s*"([0-9a-fA-F-]{36})""#)

    private mutating func loadAnnotations(_ dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasSuffix(".pbtxt") {
            let id = String(name.dropLast(".pbtxt".count)).lowercased()
            guard UUID(uuidString: id) != nil else { continue }
            let url = dir.appendingPathComponent(name)
            guard FileKind.of(url) == .file else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                unreadableAnnotations.insert(id)
                continue
            }
            let parsed = Self.parseAnnotation(text)
            annotations[id] = parsed
            for child in parsed.sideQuestionIDs {
                if parentOf[child] == nil { parentOf[child] = id }
            }
        }
    }

    static func parseAnnotation(_ text: String) -> Annotation {
        var out = Annotation()
        let fullRange = NSRange(text.startIndex..., in: text)
        for m in sideQuestionRegex.matches(in: text, range: fullRange) {
            if let r = Range(m.range(at: 1), in: text) {
                out.sideQuestionIDs.append(String(text[r]).lowercased())
            }
        }
        // 去掉带引号的字符串值（如 title），避免标题里出现 "pinned: true" 造成误判
        let unquoted = quotedStringRegex.stringByReplacingMatches(in: text, range: fullRange, withTemplate: "\"\"")
        let range = NSRange(unquoted.startIndex..., in: unquoted)
        out.pinned = pinnedRegex.firstMatch(in: unquoted, range: range) != nil
        out.starred = starredRegex.firstMatch(in: unquoted, range: range) != nil
        out.archived = archivedRegex.firstMatch(in: unquoted, range: range) != nil
        if let m = viewTimeRegex.firstMatch(in: unquoted, range: range),
           let r = Range(m.range(at: 1), in: unquoted),
           let secs = TimeInterval(unquoted[r]), secs > 0 {
            out.lastUserViewAt = Date(timeIntervalSince1970: secs)
        }
        return out
    }

    /// 解析 `2026-11-28 03:10:11.474489+00:00` 或 RFC3339 格式的时间戳；忽略 `0001-01-01` 占位值。
    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0001-01-01") else { return nil }
        // SQLite 里常以空格分隔日期和时间；统一换成 T 供 ISO8601DateFormatter 解析
        var normalized = trimmed
        if normalized.count > 10 {
            let idx = normalized.index(normalized.startIndex, offsetBy: 10)
            if normalized[idx] == " " {
                normalized.replaceSubrange(idx...idx, with: "T")
            }
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: normalized) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: normalized)
    }

    private static func rows(_ db: OpaquePointer, _ sql: String) throws -> [[String?]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            throw LoadError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [[String?]] = []
        let count = sqlite3_column_count(stmt)
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw LoadError.database(String(cString: sqlite3_errmsg(db))) }
            out.append((0..<count).map { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } })
        }
        return out
    }
}
