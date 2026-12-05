import Foundation

/// Antigravity 对话索引（只读，来自 `conversation_summaries.db` 与 `annotations/<uuid>.pbtxt`）。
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
        public var isRunning: Bool { notFullyIdle || status.contains("RUNNING") || status.contains("CANCELLING") }
        public var isSubagent: Bool { !(parentID ?? "").isEmpty || nestingDepth > 0 || !agentName.isEmpty }
    }

    public struct Annotation {
        public var pinned = false
        public var starred = false
        public var archived = false
        public var lastUserViewAt: Date?
        public var sideQuestionIDs: [String] = []
    }

    public enum LoadError: Error { case database(String) }

    public private(set) var byID: [String: Conversation] = [:]
    public private(set) var annotations: [String: Annotation] = [:]
    public private(set) var parentOf: [String: String] = [:]
    public private(set) var unreadableAnnotations: Set<String> = []
    public private(set) var hasDatabase = false

    public static func load(antigravityHome: URL) throws -> AntigravityIndex {
        var index = AntigravityIndex()
        try index.loadDatabase(antigravityHome.appendingPathComponent("conversation_summaries.db"))
        index.loadAnnotations(antigravityHome.appendingPathComponent("annotations"))
        return index
    }

    public func isPinned(_ id: String) -> Bool { annotations[id]?.pinned == true }
    public func isStarred(_ id: String) -> Bool { annotations[id]?.starred == true }
    public func isArchived(_ id: String) -> Bool { annotations[id]?.archived == true || byID[id]?.archivedInFTS == true }
    public func isRunning(_ id: String) -> Bool { byID[id]?.isRunning == true }
    public func isSubagent(_ id: String) -> Bool { byID[id]?.isSubagent == true || parentOf[id] != nil }
    public func rootConversation(of id: String) -> String? { ConversationGraph.root(of: id, parentOf: parentOf) }

    private mutating func loadDatabase(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try SQLiteReadOnly.open(path: url.path) { db in
                let cols = try SQLiteReadOnly.columns(in: db, table: "conversation_summaries")
                guard cols.contains("conversation_id") else { throw LoadError.database("conversation_summaries 表结构不认识") }
                let col = { (name: String) in cols.contains(name) ? name : "NULL" }

                var archivedInFTS: Set<String> = []
                try? SQLiteReadOnly.query(db: db, sql: "SELECT conversation_id, MAX(archived) FROM conversations_fts GROUP BY conversation_id") {
                    if let id = $0[0]?.lowercased(), $0[1] == "1" { archivedInFTS.insert(id) }
                }
                try? SQLiteReadOnly.query(db: db, sql: "SELECT conversation_id, parent_id FROM conversation_parents") {
                    guard let child = $0[0]?.lowercased(), !child.isEmpty, let parent = $0[1]?.lowercased(), !parent.isEmpty else { return }
                    parentOf[child] = parent
                }

                let sql = "SELECT conversation_id, \(col("status")), \(col("not_fully_idle")), \(col("parent_conversation_id")), "
                    + "\(col("nesting_depth")), \(col("agent_name")), \(col("last_modified_time")), \(col("last_user_input_time")) "
                    + "FROM conversation_summaries"
                try SQLiteReadOnly.query(db: db, sql: sql) { row in
                    guard let rawID = row[0], !rawID.isEmpty else { return }
                    let id = rawID.lowercased(), parent = row[3].flatMap { $0.isEmpty ? nil : $0.lowercased() }
                    if let parent { parentOf[id] = parent }
                    byID[id] = Conversation(
                        id: id, status: row[1] ?? "", notFullyIdle: row[2] == "1" || row[2]?.lowercased() == "true",
                        parentID: parent, nestingDepth: row[4].flatMap(Int.init) ?? 0, agentName: row[5] ?? "",
                        lastModifiedAt: row[6].flatMap(Self.parseDate), lastUserInputAt: row[7].flatMap(Self.parseDate),
                        archivedInFTS: archivedInFTS.contains(id)
                    )
                }
            }
            hasDatabase = true
        } catch let e as SQLiteReadOnly.Error {
            throw LoadError.database(e.message)
        }
    }

    private static let quotedStringRegex = try! NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
    private static let pinnedRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?pinned\s*:\s*true\b"#)
    private static let starredRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?starred\s*:\s*true\b"#)
    private static let archivedRegex = try! NSRegularExpression(pattern: #"(?:^|\s)(?:is_)?archived\s*:\s*true\b"#)
    private static let viewTimeRegex = try! NSRegularExpression(pattern: #"last_user_view_time\s*:\s*\{[^}]*seconds\s*:\s*(-?\d+)"#)
    private static let sideQuestionRegex = try! NSRegularExpression(pattern: #"side_question_cascade_ids\s*:\s*"([0-9a-fA-F-]{36})""#)

    private mutating func loadAnnotations(_ dir: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".pbtxt") {
            let id = String(name.dropLast(".pbtxt".count)).lowercased(), url = dir.appendingPathComponent(name)
            guard UUID(uuidString: id) != nil, FileKind.of(url) == .file else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { unreadableAnnotations.insert(id); continue }
            let parsed = Self.parseAnnotation(text)
            annotations[id] = parsed
            for child in parsed.sideQuestionIDs where parentOf[child] == nil { parentOf[child] = id }
        }
    }

    static func parseAnnotation(_ text: String) -> Annotation {
        var out = Annotation()
        let fullRange = NSRange(text.startIndex..., in: text)
        out.sideQuestionIDs = sideQuestionRegex.matches(in: text, range: fullRange).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]).lowercased() }
        }
        // 去掉带引号的字符串值（如 title），避免标题里出现 "pinned: true" 造成误判
        let unquoted = quotedStringRegex.stringByReplacingMatches(in: text, range: fullRange, withTemplate: "\"\"")
        let range = NSRange(unquoted.startIndex..., in: unquoted)
        out.pinned = pinnedRegex.firstMatch(in: unquoted, range: range) != nil
        out.starred = starredRegex.firstMatch(in: unquoted, range: range) != nil
        out.archived = archivedRegex.firstMatch(in: unquoted, range: range) != nil
        if let m = viewTimeRegex.firstMatch(in: unquoted, range: range),
           let r = Range(m.range(at: 1), in: unquoted), let secs = TimeInterval(unquoted[r]), secs > 0 {
            out.lastUserViewAt = Date(timeIntervalSince1970: secs)
        }
        return out
    }

    static func parseDate(_ raw: String) -> Date? { JSONFiles.parseISO8601(raw) }
}
