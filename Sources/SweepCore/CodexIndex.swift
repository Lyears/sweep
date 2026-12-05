import Foundation

/// Codex 对话索引（只读，来自 `state_5.sqlite` 与 `.codex-global-state.json`）。
public struct CodexIndex {
    public struct Thread {
        public var id: String
        public var rolloutPath: String
        public var archived: Bool
        public var inPinnedSection: Bool
        public var isSubagent: Bool
        public var cwd: String
        public var updatedAt: Date?
    }

    public enum LoadError: Error { case database(String), globalState }

    public private(set) var byPath: [String: Thread] = [:]
    public private(set) var byID: [String: Thread] = [:]
    public private(set) var parentOf: [String: String] = [:]
    public private(set) var pinnedThreadIDs: Set<String> = []
    public private(set) var threadsInPinnedProjects: Set<String> = []
    public private(set) var pinnedProjectRoots: [String] = []
    public private(set) var hasDatabase = false

    public static func load(codexHome: URL) throws -> CodexIndex {
        var index = CodexIndex()
        try index.loadGlobalState(codexHome.appendingPathComponent(".codex-global-state.json"))
        try index.loadDatabase(codexHome.appendingPathComponent("state_5.sqlite"))
        return index
    }

    public func isPinned(_ id: String) -> Bool { pinnedThreadIDs.contains(id) || byID[id]?.inPinnedSection == true }
    public func rootConversation(of id: String) -> String? { ConversationGraph.root(of: id, parentOf: parentOf) }

    public func isInPinnedProject(_ id: String) -> Bool {
        if threadsInPinnedProjects.contains(id) { return true }
        guard let cwd = byID[id]?.cwd, !cwd.isEmpty else { return false }
        return pinnedProjectRoots.contains { cwd == $0 || cwd.hasPrefix($0 + "/") }
    }

    private mutating func loadGlobalState(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LoadError.globalState }
        pinnedThreadIDs = Set(state["pinned-thread-ids"] as? [String] ?? [])
        let pinnedProjects = Set(state["pinned-project-ids"] as? [String] ?? [])
        guard !pinnedProjects.isEmpty else { return }

        let projects = state["local-projects"] as? [String: [String: Any]] ?? [:]
        pinnedProjectRoots = pinnedProjects.flatMap { projects[$0]?["rootPaths"] as? [String] ?? [] }
        for (thread, assignment) in state["thread-project-assignments"] as? [String: [String: Any]] ?? [:] {
            if let p = assignment["projectId"] as? String, pinnedProjects.contains(p) { threadsInPinnedProjects.insert(thread) }
        }
        let orders = state["sidebar-project-thread-orders"] as? [String: [String: Any]] ?? [:]
        for p in pinnedProjects { threadsInPinnedProjects.formUnion(orders[p]?["threadIds"] as? [String] ?? []) }
    }

    private mutating func loadDatabase(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try SQLiteReadOnly.open(path: url.path) { db in
                let cols = try SQLiteReadOnly.columns(in: db, table: "threads")
                guard cols.contains("id"), cols.contains("rollout_path") else { throw LoadError.database("threads 表结构不认识") }
                let col = { (name: String) in cols.contains(name) ? name : "NULL" }

                var pinnedSections: Set<String> = [], subagents: Set<String> = []
                try? SQLiteReadOnly.query(db: db, sql: "SELECT id FROM thread_sections WHERE name = 'Pinned'") {
                    if let id = $0.first ?? nil { pinnedSections.insert(id) }
                }
                try? SQLiteReadOnly.query(db: db, sql: "SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges") {
                    guard let parent = $0[0], let child = $0[1] else { return }
                    parentOf[child] = parent; subagents.insert(child)
                }

                let sql = "SELECT id, rollout_path, \(col("archived")), \(col("thread_section_id")), \(col("agent_role")), "
                    + "\(col("agent_path")), \(col("updated_at_ms")), \(col("cwd")), \(col("source")) FROM threads"
                try SQLiteReadOnly.query(db: db, sql: sql) { row in
                    guard let id = row[0], let path = row[1], !path.isEmpty else { return }
                    let spawned = !(row[4] ?? "").isEmpty || !(row[5] ?? "").isEmpty || (row[8] ?? "").contains("subagent")
                    let thread = Thread(
                        id: id, rolloutPath: path, archived: row[2] == "1",
                        inPinnedSection: row[3].map { pinnedSections.contains($0) } ?? false,
                        isSubagent: subagents.contains(id) || spawned, cwd: row[7] ?? "",
                        updatedAt: row[6].flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
                    )
                    byPath[path] = thread; byID[id] = thread
                }
            }
            hasDatabase = true
        } catch let e as SQLiteReadOnly.Error {
            throw LoadError.database(e.message)
        }
    }
}
