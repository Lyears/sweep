import Foundation

/// 结束闲置进程的规则。和删文件的 RuleID 分开：对象是进程树，不是路径。
public enum ProcessRule: String, Codable, CaseIterable {
    case orphans, codexTools, devServers, idleSessions
    public var title: String {
        switch self { case .orphans: "孤儿残留进程"; case .codexTools: "Codex 积压的工具进程"; case .devServers: "agent 遗留的 dev server 和构建"; case .idleSessions: "闲置的 agent 终端会话" }
    }
}

public struct ProcessEntry: Equatable {
    public var pid: Int32, ppid: Int32, uid: UInt32, name: String, executable: String, arguments: [String]
    public var startMicros: Int64, cpuSeconds: Double, memory: Int64, tty: String?, cwd: String?
    public init(pid: Int32, ppid: Int32, uid: UInt32, name: String, executable: String, arguments: [String],
                startMicros: Int64, cpuSeconds: Double, memory: Int64, tty: String?, cwd: String? = nil) {
        self.pid = pid; self.ppid = ppid; self.uid = uid; self.name = name; self.executable = executable
        self.arguments = arguments; self.startMicros = startMicros; self.cpuSeconds = cpuSeconds; self.memory = memory; self.tty = tty; self.cwd = cwd
    }
    public var command: String { arguments.isEmpty ? executable : arguments.joined(separator: " ") }
    public var key: String { "\(pid)@\(startMicros)" }
}

public struct ProcessSnapshot {
    public var processes: [ProcessEntry], userID: UInt32, selfPID: Int32, launchdPIDs: Set<Int32>?, underMemoryPressure: Bool, ttyInput: [String: Date]
    public init(processes: [ProcessEntry], userID: UInt32, selfPID: Int32, launchdPIDs: Set<Int32>?, underMemoryPressure: Bool, ttyInput: [String: Date]) {
        self.processes = processes; self.userID = userID; self.selfPID = selfPID; self.launchdPIDs = launchdPIDs; self.underMemoryPressure = underMemoryPressure; self.ttyInput = ttyInput
    }
}

public protocol ProcessSystem { func snapshot() -> ProcessSnapshot?; func end(_ processes: [ProcessEntry]) -> [ProcessEntry] }
public struct NoProcessSystem: ProcessSystem { public init() {}; public func snapshot() -> ProcessSnapshot? { nil }; public func end(_ processes: [ProcessEntry]) -> [ProcessEntry] { [] } }

/// 从命令行认出进程是什么。只认得出的才会被结束，认不出的一律不碰。
enum ProcessSignature {
    private static func regex(_ parts: String...) -> NSRegularExpression { try! NSRegularExpression(pattern: parts.joined(separator: "|"), options: [.caseInsensitive]) }
    private static let mcp = regex(#"(^|[^a-z0-9])mcp([^a-z0-9]|$)|@modelcontextprotocol/"#)
    private static let devTool = regex(#"(^|[\s/])(next (dev|build)|next-server|vite|webpack|turbopack|jest|vitest|tsc|nodemon|storybook|workerd)([\s:]|$)"#, #"(^|[\s/])(bun test|esbuild --service|wrangler dev)"#, #"(^|[\s/])(npm|pnpm|yarn|bun) (run )?(dev|build|test|start)([\s:]|$)"#)
    private static let server = regex(#"(^|[\s/])(next dev|next-server|vite|nodemon|storybook|wrangler dev)([\s:]|$)"#, #"(^|[\s/])(npm|pnpm|yarn|bun) (run )?(dev|start)([\s:]|$)"#)
    private static let buildOrTest = regex(#"(^|[\s/])(next build|vite build|tsc|jest|vitest|playwright|bun test)([\s:]|$)"#, #"(^|[\s/])(npm|pnpm|yarn|bun) (run )?(build|test)([\s:]|$)"#)
    private static let temp = regex(#"(^|\s)(/private)?/tmp/|/var/folders/[^/]+/[^/]+/T/"#)
    private static let claudeScratch = regex(#"/claude-[0-9]+/([^/\s]+)/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/"#)
    private static let antigravityBrain = regex(#"/\.gemini/(antigravity(?:-[a-z0-9]+)?)/brain/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/"#)
    private static let wrappers: Set<String> = ["sh", "bash", "zsh", "dash", "timeout", "gtimeout", "env", "nohup"]
    private static let agentNames: Set<String> = ["claude", "codex", "gemini", "agy", "opencode", "cursor-agent", "aider", "goose", "amp", "droid", "kimi", "qwen", "crush"]
    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool { re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    private static func pairs(_ re: NSRegularExpression, in text: String, lowerSecond: Bool = false) -> [(String, String)] {
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let a = Range(m.range(at: 1), in: text), let b = Range(m.range(at: 2), in: text) else { return nil }
            return (String(text[a]), lowerSecond ? String(text[b]).lowercased() : String(text[b]))
        }
    }
    static func isMCP(_ command: String) -> Bool { matches(mcp, command) }
    static func isDevTool(_ command: String) -> Bool { matches(devTool, command) }
    static func isTemp(_ command: String) -> Bool { matches(temp, command) }
    static func isWrapper(_ p: ProcessEntry) -> Bool { wrappers.contains(p.name) }
    static func isCodexApp(_ p: ProcessEntry) -> Bool { p.name == "codex" && p.tty == nil && p.executable.contains(".app/Contents/") }
    static func isCodexTool(_ command: String) -> Bool { isMCP(command) || command.contains("/cua_node/") }
    static func isBundled(_ p: ProcessEntry) -> Bool { [".app/", ".appex/", ".xpc/", ".framework/"].contains { p.executable.contains($0) } }
    static func isServerTree(_ members: [ProcessEntry]) -> Bool { members.contains { matches(server, $0.command) } && !members.contains { matches(buildOrTest, $0.command) } }
    static func claudeSessions(in command: String) -> [(project: String, session: String)] { pairs(claudeScratch, in: command).map { ($0.0, $0.1) } }
    static func antigravitySessions(in command: String) -> [(rootName: String, session: String)] { pairs(antigravityBrain, in: command, lowerSecond: true).map { ($0.0, $0.1) } }
    static func isAgent(_ p: ProcessEntry) -> Bool {
        let name = p.name.lowercased()
        if agentNames.contains(name) || name.hasPrefix("grok") || p.executable.contains("/.local/share/claude/versions/") || (name == "language_server" && p.executable.contains("/Antigravity.app/")) { return true }
        return (name == "node" || name == "bun") && p.arguments.count > 1 && agentNames.contains(URL(fileURLWithPath: p.arguments[1]).lastPathComponent.lowercased())
    }
}

public struct ProcessWatch: Codable, Equatable {
    public struct Seen: Codable, Equatable { public var cpu: Double, lastActive: Date, lastBusy: Date }
    public var date: Date?, seen: [String: Seen] = [:]
    static let activeShare = 0.01, busyShare = 0.05, window: TimeInterval = 600
    public init() {}
    public mutating func observe(_ snapshot: ProcessSnapshot, now: Date) {
        let win = date.map { min(max(now.timeIntervalSince($0), 1), Self.window) } ?? Self.window
        var next: [String: Seen] = [:]
        for p in snapshot.processes where p.uid == snapshot.userID {
            guard var entry = seen[p.key] else { next[p.key] = Seen(cpu: p.cpuSeconds, lastActive: now, lastBusy: now); continue }
            let used = p.cpuSeconds - entry.cpu, typed = date.flatMap { last in p.tty.flatMap { snapshot.ttyInput[$0] }.map { $0 > last } } ?? false
            entry.cpu = p.cpuSeconds
            if typed || used >= Self.activeShare * win { entry.lastActive = now }
            if typed || used >= Self.busyShare * win { entry.lastBusy = now }
            next[p.key] = entry
        }
        seen = next; date = now
    }
    public static func load(from url: URL) -> ProcessWatch { (try? JSONFiles.read(ProcessWatch.self, from: url)) ?? ProcessWatch() }
    public func save(to url: URL) throws { try JSONFiles.write(self, to: url) }
}

public enum ProcessVerdict: Equatable { case end(reason: String), keep(reason: String) }
public struct ProcessCandidate: Equatable {
    public let rule: ProcessRule, members: [ProcessEntry], idleSince: Date, verdict: ProcessVerdict
    public var root: ProcessEntry { members[0] }
    public var memory: Int64 { members.reduce(0) { $0 + $1.memory } }
    public var isEnd: Bool { if case .end = verdict { return true }; return false }
    public var reason: String { switch verdict { case .end(let r), .keep(let r): return r } }
}

/// 按规则从进程表里挑出候选，并判断结束还是保留。不碰真实进程。
public struct ProcessPlanner {
    let config: Config.Processes, now: Date, claudeActivity: (String, String) -> Date?, antigravityActivity: (String, String) -> Date?
    static let claudeSessionGrace: TimeInterval = 6 * 3600
    public init(config: Config.Processes, now: Date,
                claudeActivity: @escaping (String, String) -> Date? = { _, _ in nil },
                antigravityActivity: @escaping (String, String) -> Date? = { _, _ in nil }) {
        self.config = config; self.now = now; self.claudeActivity = claudeActivity; self.antigravityActivity = antigravityActivity
    }

    public func plan(_ snapshot: ProcessSnapshot, watch: ProcessWatch) -> [ProcessCandidate] {
        let byPID = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: snapshot.processes.filter { $0.pid > 1 }, by: \.ppid)
        var treeCache: [Int32: [ProcessEntry]] = [:]
        func tree(_ root: ProcessEntry) -> [ProcessEntry] {
            if let hit = treeCache[root.pid] { return hit }
            var out: [ProcessEntry] = [], visited: Set<Int32> = []
            func visit(_ p: ProcessEntry) {
                guard visited.insert(p.pid).inserted else { return }
                out.append(p); (children[p.pid] ?? []).sorted { $0.pid < $1.pid }.forEach(visit)
            }
            visit(root); treeCache[root.pid] = out; return out
        }
        func ancestors(_ p: ProcessEntry) -> [ProcessEntry] {
            var out: [ProcessEntry] = [], cur = p
            while cur.ppid > 1, let parent = byPID[cur.ppid], out.count < 64 { out.append(parent); cur = parent }
            return out
        }
        var protected: Set<Int32> = [snapshot.selfPID]
        if let me = byPID[snapshot.selfPID] { protected.formUnion(ancestors(me).map(\.pid)) }
        var found: [(rule: ProcessRule, root: ProcessEntry)] = [], foundPIDs: Set<Int32> = []
        func add(_ rule: ProcessRule, _ p: ProcessEntry) { if foundPIDs.insert(p.pid).inserted { found.append((rule, p)) } }

        if config.orphans {
            let leftover: (String) -> Bool = { ProcessSignature.isMCP($0) || ProcessSignature.isDevTool($0) || ProcessSignature.isTemp($0) }
            for p in snapshot.processes where p.ppid == 1 && p.uid == snapshot.userID && !ProcessSignature.isBundled(p) && snapshot.launchdPIDs?.contains(p.pid) != true {
                if p.tty != nil ? ProcessSignature.isMCP(p.command) : (leftover(p.command) || (ProcessSignature.isWrapper(p) && tree(p).dropFirst().contains { leftover($0.command) })) { add(.orphans, p) }
            }
        }
        if config.codexTools { for host in snapshot.processes where ProcessSignature.isCodexApp(host) { for tool in children[host.pid] ?? [] where ProcessSignature.isCodexTool(tool.command) { add(.codexTools, tool) } } }
        if config.devServers {
            for p in snapshot.processes where ProcessSignature.isDevTool(p.command) && byPID[p.ppid].map({ !ProcessSignature.isDevTool($0.command) }) != false && ancestors(p).contains(where: ProcessSignature.isAgent) { add(.devServers, p) }
        }
        if config.idleSessions { for p in snapshot.processes where p.tty != nil && ProcessSignature.isAgent(p) && !ProcessSignature.isCodexApp(p) { add(.idleSessions, p) } }

        var duplicateOf: [Int32: Int32] = [:]
        let servers = found.filter { $0.rule == .devServers && !($0.root.cwd ?? "").isEmpty && ProcessSignature.isServerTree(tree($0.root)) }
            .map { ($0.root, lastActivity(tree($0.root), .devServers, watch)) }
        for group in Dictionary(grouping: servers, by: { $0.0.cwd! }).values where group.count > 1 {
            let kept = group.max { a, b in a.1 != b.1 ? a.1 < b.1 : a.0.startMicros > b.0.startMicros }!
            for (root, _) in group where root.pid != kept.0.pid { duplicateOf[root.pid] = kept.0.pid }
        }
        let judged = found.map { judge($0.rule, tree($0.root), snapshot: snapshot, watch: watch, protected: protected, duplicateOf: duplicateOf[$0.root.pid]) }
        let ending = Set(judged.filter(\.isEnd).map(\.root.pid))
        return judged.filter { !ancestors($0.root).contains { ending.contains($0.pid) } }
    }

    private func lastActivity(_ members: [ProcessEntry], _ rule: ProcessRule, _ watch: ProcessWatch) -> Date { members.map { watch.seen[$0.key].map { rule == .idleSessions ? $0.lastBusy : $0.lastActive } ?? now }.max() ?? now }
    private func activeSessionReason(for members: [ProcessEntry]) -> String? {
        for (label, latest) in [
            ("Claude", members.flatMap { ProcessSignature.claudeSessions(in: $0.command) }.compactMap { claudeActivity($0.project, $0.session) }.max()),
            ("Antigravity", members.flatMap { ProcessSignature.antigravitySessions(in: $0.command) }.compactMap { antigravityActivity($0.rootName, $0.session) }.max()),
        ] where latest.map({ now.timeIntervalSince($0) < Self.claudeSessionGrace }) == true {
            return "所属的 \(label) 会话 \(String(format: "%.1f", max(0, now.timeIntervalSince(latest!)) / 3600)) 小时前还有动静"
        }
        return nil
    }

    private func judge(_ rule: ProcessRule, _ members: [ProcessEntry], snapshot: ProcessSnapshot, watch: ProcessWatch, protected: Set<Int32>, duplicateOf: Int32?) -> ProcessCandidate {
        let idleSince = lastActivity(members, rule, watch), idleHours = max(0, now.timeIntervalSince(idleSince)) / 3600
        var threshold = (rule == .orphans && members.contains { ProcessSignature.isDevTool($0.command) }) ? max(config.orphanIdleHours, config.devServerIdleHours) : config.idleHours(rule)
        var idleText = "闲置 \(String(format: "%.1f", idleHours)) 小时"
        if let duplicateOf { threshold = config.duplicateDevServerIdleMinutes / 60; idleText += "，同一项目还有 pid \(duplicateOf) 在用" }
        func make(_ v: ProcessVerdict) -> ProcessCandidate { ProcessCandidate(rule: rule, members: members, idleSince: idleSince, verdict: v) }
        if members.contains(where: { protected.contains($0.pid) }) { return make(.keep(reason: "包含 Sweep 自己或它的上级进程")) }
        if members.contains(where: { $0.uid != snapshot.userID }) { return make(.keep(reason: "进程树里有别的用户的进程")) }
        if let hit = config.excludes.first(where: { ex in !ex.isEmpty && members.contains { $0.command.contains(ex) } }) { return make(.keep(reason: "在排除名单里（\(hit)）")) }
        if rule == .orphans, snapshot.launchdPIDs == nil { return make(.keep(reason: "读不到 launchd 的服务列表，分不清是不是常驻服务")) }
        if rule == .orphans, let reason = activeSessionReason(for: members) { return make(.keep(reason: reason)) }
        let memory = members.reduce(Int64(0)) { $0 + $1.memory }
        if rule == .devServers, config.devServerMemoryCapGB > 0, Double(memory) > config.devServerMemoryCapGB * Format.gigabyte, ProcessSignature.isServerTree(members) {
            return make(.end(reason: "内存 \(Format.bytes(memory)) 超过上限 \(Format.number(config.devServerMemoryCapGB)) GB"))
        }
        if rule == .idleSessions, !snapshot.underMemoryPressure { return make(.keep(reason: "\(idleText)；内存不紧张，先不结束")) }
        return idleHours >= threshold ? make(.end(reason: idleText)) : make(.keep(reason: "\(idleText)；满 \(Format.number(threshold)) 小时才结束"))
    }
}

public struct ProcessResult {
    public var candidates: [ProcessCandidate] = [], ended: [ProcessCandidate] = [], failed: [ProcessCandidate] = [], error: String?
    public var freedBytes: Int64 { ended.reduce(0) { $0 + $1.memory } }
}

public enum ProcessText {
    public static func list(_ result: ProcessResult, home: String, limitPerRule: Int? = 15) -> String {
        var lines: [String] = []
        func appendSection(_ items: [ProcessCandidate], prefix: String, suffix: String) {
            for item in limitPerRule.map({ Array(items.prefix($0)) }) ?? items {
                var cmd = item.root.command.replacingOccurrences(of: home, with: "~")
                if cmd.count > 90 { cmd = String(cmd.prefix(89)) + "…" }
                let line = "  \(Format.bytes(item.memory).padding(toLength: 8, withPad: " ", startingAt: 0)) pid \(item.root.pid)\(item.members.count > 1 ? "（\(item.members.count) 个进程）" : "")  \(item.reason)\n             \(cmd)"
                lines.append(prefix.isEmpty ? line : prefix + line.dropFirst(1))
            }
            if let limit = limitPerRule, items.count > limit { lines.append("  … 另有 \(items.count - limit) 个\(suffix)") }
        }
        for rule in ProcessRule.allCases {
            let items = result.candidates.filter { $0.rule == rule }; guard !items.isEmpty else { continue }
            let ending = items.filter(\.isEnd).sorted { $0.memory > $1.memory }, kept = items.filter { !$0.isEnd }.sorted { $0.memory > $1.memory }
            lines.append("\(rule.title) — 可结束 \(ending.count) 个，\(Format.bytes(ending.reduce(0) { $0 + $1.memory }))")
            appendSection(ending, prefix: "", suffix: ""); appendSection(kept, prefix: "  保留", suffix: "保留"); lines.append("")
        }
        return lines.isEmpty ? "没有发现 agent 留下的进程。" : lines.joined(separator: "\n")
    }
    public static func summary(_ ended: [ProcessCandidate]) -> String { ProcessRule.allCases.compactMap { r in let n = ended.filter { $0.rule == r }.count; return n > 0 ? "\(r.title) \(n)" : nil }.joined(separator: "、") }
}

public struct ProcessReaper {
    let env: Env
    public init(env: Env) { self.env = env }
    public func run(_ config: Config.Processes, end: Bool) -> ProcessResult {
        var result = ProcessResult()
        guard let snapshot = env.processSystem.snapshot() else { result.error = "读不到进程表，这一轮不结束任何进程"; return result }
        var watch = ProcessWatch.load(from: env.processesFile); watch.observe(snapshot, now: env.now); try? watch.save(to: env.processesFile)
        let projects = env.home.appendingPathComponent(".claude/projects"), gemini = env.home.appendingPathComponent(".gemini")
        let planner = ProcessPlanner(
            config: config, now: env.now,
            claudeActivity: { p, s in FileKind.info(projects.appendingPathComponent("\(p)/\(s).jsonl").path).map { Date(timeIntervalSince1970: $0.mtime) } },
            antigravityActivity: { r, s in
                let root = gemini.appendingPathComponent(r)
                return ["conversations/\(s).db", "conversations/\(s).db-wal", "brain/\(s)/.system_generated/logs/transcript.jsonl"]
                    .compactMap { FileKind.info(root.appendingPathComponent($0).path)?.mtime }.max().map { Date(timeIntervalSince1970: $0) }
            }
        )
        result.candidates = planner.plan(snapshot, watch: watch)
        let targets = result.candidates.filter(\.isEnd); guard end, !targets.isEmpty else { return result }
        let ended = Set(env.processSystem.end(targets.flatMap { $0.members.reversed() }).map(\.key))
        for c in targets {
            let ok = ended.contains(c.root.key)
            if ok { result.ended.append(c) } else { result.failed.append(c) }
            SweepLog.append("\(SweepLog.stamp(env.now)) \(ok ? "END" : "ERROR") \(c.rule.rawValue) \(Format.bytes(c.memory)) pid \(c.root.pid) \(String(c.root.command.prefix(160))) — \(ok ? c.reason : "没能结束")", env: env)
        }
        return result
    }
}
