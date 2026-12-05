import Darwin
import Foundation

extension FileManager { func names(at path: String) -> [String] { (try? contentsOfDirectory(atPath: path)) ?? [] } }

/// 通过进程列表与工作目录判断项目缓存或应用是否正被使用。一个实例只取一次进程快照。
public final class LiveProcessProbe: ProcessProbe {
    private let lock = NSLock()
    private var loaded = false, cachedSnapshot: [(pid: pid_t, command: String)]?, directories: [pid_t: String?] = [:]
    public init() {}
    private static let cacheNeedles: [CacheKind: [String]] = [
        .next: ["next dev", "next build", "next start", "next-server", "turbopack"], .cargoTarget: ["cargo", "rustc", "tauri"], .bunBuild: ["bun build"],
        .dependencies: ["node", "bun", "npm", "pnpm", "yarn", "deno", "vite", "tsx", "python", "uvicorn", "gunicorn", "celery"],
        .modernJS: ["next", "vite", "nuxt", "astro", "svelte", "turbo", "parcel", "expo", "node"], .swiftBuild: ["swift", "swift-build", "swift-frontend", "sourcekit-lsp"],
    ]
    static func matches(command: String, cwd: String, projectDir: String, kind: CacheKind) -> Bool {
        guard (cacheNeedles[kind] ?? []).contains(where: command.contains) else { return false }
        let p = projectDir.lowercased(), d = cwd.lowercased(); return d == p || d.hasPrefix(p + "/")
    }
    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo(); let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        return proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size
            ? withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } : nil
    }
    static func processList() -> [(pid: pid_t, command: String)]? { LiveProcessSystem.commandList() }
    private func loadSnapshot() -> [(pid: pid_t, command: String)]? { lock.withLock { if !loaded { cachedSnapshot = Self.processList(); loaded = true }; return cachedSnapshot } }
    private func cwd(of pid: pid_t) -> String? { lock.withLock { if let hit = directories[pid] { return hit }; let r = Self.workingDirectory(of: pid); directories[pid] = .some(r); return r } }
    public func isInUse(projectDir: URL, kind: CacheKind) -> Bool {
        guard let snapshot = loadSnapshot() else { return true }
        let project = realPath(projectDir) ?? projectDir.path, needles = Self.cacheNeedles[kind] ?? []
        return snapshot.contains { e in needles.contains(where: e.command.contains) && (cwd(of: e.pid).map { Self.matches(command: e.command, cwd: $0, projectDir: project, kind: kind) } ?? false) }
    }
    public func isAppRunning(keywords: [String]) -> Bool {
        guard let snapshot = loadSnapshot() else { return true }
        let needles = keywords.map { $0.lowercased() }.filter { !$0.isEmpty }
        return !needles.isEmpty && snapshot.contains { let c = $0.command.lowercased(); return needles.contains(where: c.contains) }
    }
    public func isProcessAlive(pid: Int32) -> Bool { pid > 0 && (LiveProcessSystem.bsdInfo(pid).map { $0.pbi_status != 5 } ?? (kill(pid, 0) == 0 || errno == EPERM)) }
    public func hasOpenFileHandle(under pathPrefix: String) -> Bool? { LiveProcessSystem.openFilesHolding(prefix: pathPrefix) }
    public func runningCommands() -> [String]? { loadSnapshot()?.map(\.command) }
}

extension Env {
    public var scanFile: URL { supportDir.appendingPathComponent("last-scan.json") }
    public var previewFile: URL { supportDir.appendingPathComponent("preview.txt") }
    public static func live(now: Date = Date()) -> Env {
        let override = ProcessInfo.processInfo.environment["SWEEP_HOME"].map(URL.init(fileURLWithPath:)), home = override ?? FileManager.default.homeDirectoryForCurrentUser
        var env = Env(home: home, now: now, processProbe: LiveProcessProbe(), freeBytes: { Disk.usage(at: home).free })
        env.externalReferences = { ExternalReferences.collect(home: home) }; env.processSystem = LiveProcessSystem(canEnd: override == nil)
        env.systemTempCachesRoot = override == nil ? URL(fileURLWithPath: "/private/var/folders") : nil; env.usePersistentDirCache = true; return env
    }
    private func globBase(_ pattern: String) -> URL {
        var url = URL(fileURLWithPath: "/")
        for part in expand(pattern).pathComponents.dropFirst() {
            if part.contains("*") { break }
            url.appendPathComponent(part)
        }
        return url
    }
    public func loadDirCache(config: Config? = nil, extraRoots: [URL] = []) -> DirCache? {
        guard usePersistentDirCache else { return nil }
        let configRoots: [URL] = config.map { c in
            (c.effectiveProjectRoots(env: self) + c.conversations.extraCodexRoots + c.claudeConversations.extraClaudeRoots
                + c.antigravityConversations.extraRoots + c.recordings.extraPaths + c.packageCaches.extraPaths
                + c.artifacts.extraPaths).map(expand)
            + (c.agentTemp.extraGlobs + c.workCopies.extraGlobs).map(globBase)
        } ?? []
        let homeNorm = DirCache.normalize(home.standardizedFileURL.path), homePrefix = homeNorm == "/" ? "/" : homeNorm + "/"
        var seen: Set<String> = [homeNorm], roots: [URL] = [home]
        for u in (systemTempCachesRoot.map { [$0] } ?? []) + configRoots + extraRoots {
            let norm = DirCache.normalize(u.standardizedFileURL.path)
            guard norm != homeNorm, !norm.hasPrefix(homePrefix), seen.insert(norm).inserted else { continue }
            roots.append(URL(fileURLWithPath: norm))
        }
        return DirCache.load(from: dirCacheFile, roots: roots)
    }
}

public enum Disk {
    public static func usage(at url: URL) -> (free: Int64, total: Int64) {
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]) else { return (0, 0) }
        return (v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0), Int64(v.volumeTotalCapacity ?? 0))
    }
}

extension RuleID {
    private static let meta: [RuleID: (title: String, detail: (Config, String) -> String)] = [
        .buildCaches: ("构建缓存", { c, idle in "项目里的构建缓存（.next、Vite/Nuxt/Astro/Turbo、Swift .build、bun 残留和 Tauri target）。\(idle)没更新，或单个超过 \(Format.number(c.buildCaches.sizeCapGB)) GB 时清理，下次构建会重新生成。" }),
        .dependencies: ("闲置项目的依赖", { c, _ in "闲置项目的 node_modules 和能重建的虚拟环境。项目 \(Format.number(c.dependencies.idleDays)) 天没有改动时清理，回到项目后重新安装即可。被全局命令、技能、定时任务用到的项目不清。" }),
        .workCopies: ("工作树和构建副本", { c, _ in "worktree 和构建副本。\(c.workCopies.enabled ? "" : "目前只显示体积。打开后，")干净、\(Format.number(c.workCopies.idleDays)) 天没动\(c.workCopies.enabled ? "、提交都在分支上" : "")的 git 工作树会被移除，分支保留。不是 git 工作树的普通副本永远只展示。" }),
        .agentTemp: ("Agent 临时目录", { _, idle in "Agent 构建时建的临时目录（~/.cache/bnbot-* 等）、旧版本残留和崩溃转储。\(idle)没更新时清理。" }),
        .conversations: ("Codex 对话", { c, idle in "Codex 的会话记录。\(Format.number(c.conversations.idleDays)) 天没更新就删除，删除后无法恢复。pin 的、置顶项目里的、sweep keep 标记的都不删；已归档的安静 \(idle)就删；子 agent 跟随所属对话。" }),
        .claudeConversations: ("Claude 对话", { c, _ in "Claude Code 的会话记录，不含记忆目录。\(Format.number(c.claudeConversations.idleDays)) 天没更新且未用 sweep keep 标记时删除，删除后无法恢复。" }),
        .antigravityConversations: ("Antigravity 对话", { c, idle in "Antigravity（agy）的对话库、brain 产物与标注，不含知识库和全局 scratch。\(Format.number(c.antigravityConversations.idleDays)) 天没更新就删除，删除后无法恢复。运行中、置顶、标星或标记的不删；已归档安静 \(idle)就删。" }),
        .packageCaches: ("包与工具缓存", { c, _ in "Yarn、npm、pnpm、bun、uv、pip、Homebrew 下载缓存和 Docker Scout。合计超过 \(Format.number(c.packageCaches.totalCapGB)) GB 时清空，之后按需重新下载。" }),
        .appCaches: ("应用缓存", { c, idle in "~/Library/Caches 与系统临时缓存。\(idle)没更新且应用未运行时清理；\(c.appCaches.keepAITools ? "系统缓存、浏览器测试内核不动，AI 工具仅清无状态缓存叶、保留账号与登录数据" : "系统缓存和浏览器测试内核不动")。" }),
        .artifacts: ("Agent 产物", { c, _ in "Agent 生成的图片、视频和浏览器录屏。\(Format.number(c.artifacts.idleDays)) 天没更新时删除，删除后无法恢复。" }),
        .recordings: ("语音输入的录音", { c, _ in "闪电说保存的历史录音。\(Format.number(c.recordings.idleDays)) 天前的删除；转写文字不受影响，只是旧条目不能再回放。" }),
        .bigItems: ("其他大户", { _, _ in "体积大、但不能靠删文件来清理的东西。列在这里只是让你看得见，Sweep 不会动它们。" }),
    ]
    public var title: String { Self.meta[self]!.title }
    public func detail(_ config: Config) -> String { Self.meta[self]!.detail(config, "\(Format.number(config.idleDays)) 天") }
}

public enum ReportText {
    public static func scan(_ candidates: [Candidate], limitPerRule: Int? = 15, disabled: Set<RuleID> = []) -> String {
        let total: ([Candidate]) -> Int64 = { $0.reduce(0) { $0 + $1.bytes } }
        let row: (Candidate) -> String = { c in let s = Format.bytes(c.bytes); return "  \(String(repeating: " ", count: max(0, 9 - s.count)))\(s)  \(c.url.path)（\(c.reason)）" }
        var lines: [String] = []
        for rule in RuleID.allCases {
            let items = candidates.filter { $0.rule == rule }; guard !items.isEmpty else { continue }
            let del = items.filter(\.isDelete).sorted { $0.bytes > $1.bytes }, kept = items.filter { !$0.isDelete }
            lines.append("\(disabled.contains(rule) ? "\(rule.title)（已关闭，不会清理）— 打开后可清理" : "\(rule.title) — 可清理") \(del.count) 项，\(Format.bytes(total(del)))")
            let shown = limitPerRule.map { Array(del.prefix($0)) } ?? del
            lines += shown.map(row)
            if shown.count < del.count { lines.append("  … 另有 \(del.count - shown.count) 项，\(Format.bytes(total(Array(del.dropFirst(shown.count)))))") }
            let isSpecial: (Candidate) -> Bool = { $0.blockedByProcess || $0.reason.hasPrefix("已标记") }
            lines += kept.filter(isSpecial).map { "  保留" + row($0).dropFirst(1) }
            lines += Dictionary(grouping: kept.filter { !isSpecial($0) }, by: \.reason).sorted { $0.key < $1.key }.map { "  保留 \($0.value.count) 项，\(Format.bytes(total($0.value)))（\($0.key)）" }
            lines.append("")
        }
        let all = candidates.filter { $0.isDelete && !disabled.contains($0.rule) }
        return (lines + ["合计可清理 \(all.count) 项，\(Format.bytes(total(all)))"]).joined(separator: "\n")
    }
}

public enum Notifier {
    public static func post(title: String, body: String) {
        guard ProcessInfo.processInfo.environment["SWEEP_NO_NOTIFY"] == nil else { return }
        let q: (String) -> String = { "\"" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", "display notification \(q(body)) with title \(q(title))"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); p.waitUntilExit()
    }
}

public struct ScanItem: Codable, Equatable { public var path: String, bytes: Int64, reason: String }
public struct KeptGroup: Codable, Equatable { public var reason: String, count: Int, bytes: Int64 }
public struct ScanTotals: Equatable { public var scanned: Int64, cleanable: Int64, switchedOff: Int64, kept: Int64 }
public struct SummaryGroup: Codable, Equatable, Hashable { public var label: String, count: Int, bytes: Int64, deletable: Bool }
public struct RuleSummary: Codable, Equatable {
    public var deletableCount: Int, deletableBytes: Int64, keptCount: Int, keptBytes: Int64
    @Default<EmptyArray<ScanItem>> public var top: [ScanItem] = []
    @Default<EmptyArray<KeptGroup>> public var kept: [KeptGroup] = []
    @Default<EmptyArray<SummaryGroup>> public var groups: [SummaryGroup] = []
    public var netDeletableBytes: Int64?, netKeptBytes: Int64?
    public init(deletableCount: Int = 0, deletableBytes: Int64 = 0, keptCount: Int = 0, keptBytes: Int64 = 0) {
        self.deletableCount = deletableCount; self.deletableBytes = deletableBytes; self.keptCount = keptCount; self.keptBytes = keptBytes
    }
}

public struct ScanSummary: Codable, Equatable {
    public var date: Date; var rules: [String: RuleSummary]
    public subscript(rule: RuleID) -> RuleSummary? { rules[rule.rawValue] }
    public var deletableBytes: Int64 { rules.values.reduce(0) { $0 + $1.deletableBytes } }
    public var deletableCount: Int { rules.values.reduce(0) { $0 + $1.deletableCount } }
    public func totals(disabled: Set<RuleID>) -> ScanTotals {
        var t = ScanTotals(scanned: 0, cleanable: 0, switchedOff: 0, kept: 0)
        for (k, r) in rules {
            let d = r.netDeletableBytes ?? r.deletableBytes
            if let id = RuleID(rawValue: k), disabled.contains(id) { t.switchedOff += d } else { t.cleanable += d }
            t.kept += r.netKeptBytes ?? r.keptBytes
        }
        t.scanned = t.cleanable + t.switchedOff + t.kept; return t
    }
    public func deletable(in wanted: Set<RuleID>) -> (count: Int, bytes: Int64) { wanted.compactMap { rules[$0.rawValue] }.reduce((0, Int64(0))) { ($0.0 + $1.deletableCount, $0.1 + $1.deletableBytes) } }
    public static func make(from candidates: [Candidate], date: Date) -> ScanSummary {
        let containers = candidates.filter { $0.rule == .workCopies }.map { $0.url.path + "/" }
        var nested: [String: Int64] = [:], rules: [String: RuleSummary] = [:]
        for c in candidates where !containers.isEmpty && c.rule != .workCopies { if let hit = containers.first(where: c.url.path.hasPrefix) { nested[hit, default: 0] += c.bytes } }
        let sum: ([Candidate]) -> Int64 = { $0.reduce(0) { $0 + $1.bytes } }
        let net: ([Candidate]) -> Int64 = { $0.reduce(0) { $0 + max(0, $1.bytes - (nested[$1.url.path + "/"] ?? 0)) } }
        let bucket: ([Candidate], (Candidate) -> String) -> [(key: String, count: Int, bytes: Int64)] = { Dictionary(grouping: $0, by: $1).map { ($0.key, $0.value.count, sum($0.value)) }.sorted { ($0.2, $1.0) > ($1.2, $0.0) } }
        for (rule, items) in Dictionary(grouping: candidates, by: \.rule) {
            let del = items.filter(\.isDelete).sorted { $0.bytes > $1.bytes }, kept = items.filter { !$0.isDelete }
            var e = RuleSummary(deletableCount: del.count, deletableBytes: sum(del), keptCount: kept.count, keptBytes: sum(kept))
            e.top = del.prefix(8).map { ScanItem(path: $0.url.path, bytes: $0.bytes, reason: $0.reason) }
            e.kept = bucket(kept, \.reason).map { KeptGroup(reason: $0.key, count: $0.count, bytes: $0.bytes) }
            e.groups = bucket(del) { $0.category ?? "可清理" }.map { SummaryGroup(label: $0.key, count: $0.count, bytes: $0.bytes, deletable: true) }
                + bucket(kept) { $0.category ?? $0.reason }.map { SummaryGroup(label: $0.key, count: $0.count, bytes: $0.bytes, deletable: false) }
            e.netDeletableBytes = net(del); e.netKeptBytes = net(kept); rules[rule.rawValue] = e
        }
        return ScanSummary(date: date, rules: rules)
    }
    public static func load(from url: URL) -> ScanSummary? { (try? JSONFiles.read(ScanSummary.self, from: url)) ?? nil }
    public func save(to url: URL) throws { try JSONFiles.write(self, to: url) }
}

public enum ExternalReferences {
    public static func linkTargets(in directories: [URL]) -> [String] {
        var out: [String] = []
        func visit(_ dir: URL, scoped: Bool) {
            for name in FileManager.default.names(at: dir.path) {
                let url = dir.appendingPathComponent(name)
                if case .symlink = FileKind.of(url), let real = realPath(url) { out.append(real) }
                else if !scoped, name.hasPrefix("@"), FileKind.of(url) == .directory { visit(url, scoped: true) }
            }
        }
        directories.forEach { visit($0, scoped: false) }; return out
    }
    public static func launchAgentPaths(in directory: URL) -> [String] {
        var out: [String] = []
        func collect(_ v: Any) {
            if let text = v as? String {
                for tok in text.split(whereSeparator: { " \t\n\"';&|=<>()".contains($0) }) {
                    if tok.hasPrefix("/") { out.append(String(tok)) } else if tok.hasPrefix("~/") { out.append(NSString(string: String(tok)).expandingTildeInPath) }
                }
            } else if let list = v as? [Any] { list.forEach(collect) } else if let dict = v as? [String: Any] { dict.values.forEach(collect) }
        }
        for name in FileManager.default.names(at: directory.path) where name.hasSuffix(".plist") {
            if let d = try? Data(contentsOf: directory.appendingPathComponent(name)), let plist = try? PropertyListSerialization.propertyList(from: d, format: nil) { collect(plist) }
        }
        return out
    }
    public static func collect(home: URL) -> [String] {
        let children: (String) -> [URL] = { let d = home.appendingPathComponent($0); return FileManager.default.names(at: d.path).map(d.appendingPathComponent) }
        let dirs = ["/opt/homebrew/lib/node_modules", "/usr/local/lib/node_modules", "/opt/homebrew/bin", "/usr/local/bin"].map(URL.init(fileURLWithPath:))
            + [".bun/install/global/node_modules", ".bun/bin", ".local/bin", "Library/pnpm", ".yarn/bin", ".config/yarn/link",
               ".claude/skills", ".codex/skills", ".bnbot/skills", ".gemini/config/skills", ".agents/skills"].map(home.appendingPathComponent)
            + children("Library/pnpm/global").map { $0.appendingPathComponent("node_modules") }
            + children(".nvm/versions/node").flatMap { [$0.appendingPathComponent("lib/node_modules"), $0.appendingPathComponent("bin")] }
        return linkTargets(in: dirs) + launchAgentPaths(in: home.appendingPathComponent("Library/LaunchAgents"))
    }
    public static func scan(env: Env, config: Config = Config()) -> [String] {
        let roots = config.effectiveProjectRoots(env: env).map { env.expand($0).path.lowercased() + "/" }
        return Set(env.externalReferences().filter { ref in roots.contains { ref.lowercased().hasPrefix($0) } }).sorted()
    }
}
