import Foundation

public enum ScanMode: Equatable { case display, cleanup }

/// 只读扫描：找出各规则命中的项并给出处置结论，不做任何删除。
public struct Scanner {
    let config: Config, env: Env, pins: PinStore, tight: Bool, includeDisabled: Bool, mode: ScanMode
    private var cache: DirCache?
    public init(config: Config, env: Env, pins: PinStore, tight: Bool = false, includeDisabled: Bool = false, mode: ScanMode = .display, cache: DirCache? = nil) {
        self.config = config; self.env = env; self.pins = pins; self.tight = tight; self.includeDisabled = includeDisabled; self.mode = mode; self.cache = cache
    }

    public func scan(rules: Set<RuleID> = Set(RuleID.allCases)) -> [Candidate] {
        var worker = self
        let ownsCache = worker.cache == nil && env.usePersistentDirCache
        if ownsCache { worker.cache = env.loadDirCache(config: config) }
        defer { if ownsCache { worker.cache?.save(to: env.dirCacheFile) } }
        let active = RuleID.allCases.filter { rules.contains($0) && worker.isEnabled($0) }
        let projects = (active.contains(.buildCaches) || active.contains(.dependencies)) ? worker.walkProjects() : ProjectMatches()
        return worker.applyExcludes(active.parallelMap { worker.candidates(for: $0, projects: projects) }.flatMap { $0 })
    }

    private func isEnabled(_ rule: RuleID) -> Bool {
        mode == .cleanup ? (rule != .bigItems && config.isEnabled(rule)) : (includeDisabled || rule == .workCopies || rule == .bigItems || config.isEnabled(rule))
    }

    private func candidates(for rule: RuleID, projects: ProjectMatches) -> [Candidate] {
        switch rule {
        case .buildCaches: buildCaches(projects.caches); case .dependencies: dependencies(projects.dependencies)
        case .workCopies: workCopies(); case .agentTemp: agentTemp()
        case .conversations: conversations(); case .claudeConversations: claudeConversations()
        case .antigravityConversations: antigravityConversations(); case .packageCaches: packageCaches()
        case .appCaches: appCaches(); case .bigItems: bigItems()
        case .artifacts: scanAge(walkFiles(config.artifacts.paths, skipHidden: false), rule: .artifacts, threshold: config.artifacts.idleDays)
        case .recordings: scanAge(walkFiles(config.recordings.paths, skipHidden: true), rule: .recordings, threshold: config.recordings.idleDays)
        }
    }

    private var cacheIdleDays: Double { tight ? 1.0 / 24 : config.idleDays }
    private func idleDays(_ date: Date) -> Double { env.now.timeIntervalSince(date) / 86400 }
    static func idleText(_ days: Double) -> String { days < 1 ? "\(Int(days * 24)) 小时没更新" : "\(Int(days)) 天没更新" }
    private func byPath(_ list: [Candidate]) -> [Candidate] { list.sorted { $0.url.path < $1.url.path } }
    static func plainPath(_ url: URL) -> String { let p = url.path; return p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p }

    private func idleVerdict(_ m: Measurement, threshold: Double) -> Verdict {
        if m.unreadable { return .keep(reason: "无法完整读取") }
        guard let latest = m.latest else { return .keep(reason: "无法读取") }
        let idle = idleDays(latest); return idle >= threshold ? .delete(reason: Self.idleText(idle)) : .keep(reason: "最近有更新")
    }

    private func applyExcludes(_ list: [Candidate]) -> [Candidate] {
        let excluded = config.excludes.map { Self.plainPath(env.expand($0)) }; guard !excluded.isEmpty else { return list }
        return list.filter { c in !([c.url] + c.extraURLs).map(Self.plainPath).contains { p in excluded.contains { $0 == p || p.hasPrefix($0 + "/") || $0.hasPrefix(p + "/") } } }
    }

    private func walkFiles(_ paths: [String], skipHidden: Bool) -> [(url: URL, root: URL)] {
        paths.map(env.expand).flatMap { root -> [(URL, URL)] in
            guard let w = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
            return w.compactMap { ($0 as? URL).flatMap { u in FileKind.of(u) == .file && (!skipHidden || !u.lastPathComponent.hasPrefix(".")) ? (u, root) : nil } }
        }
    }

    private func scanAge(_ items: [(url: URL, root: URL)], rule: RuleID, threshold: Double) -> [Candidate] {
        let cutoff = env.now.addingTimeInterval(-threshold * 86400)
        return byPath(items.parallelMap { item -> Candidate? in
            guard let m = Measure.measure(item.url, cutoff: cutoff, mode: mode, cache: cache) else { return nil }
            let v = idleVerdict(m, threshold: threshold)
            return mode == .cleanup && !v.isDelete ? nil : Candidate(rule: rule, url: item.url, root: item.root, bytes: m.bytes, lastActivity: m.latest, verdict: v)
        }.compactMap { $0 })
    }

    // MARK: - 项目目录遍历

    private struct CacheMatch { let url: URL, kind: CacheKind, projectDir: URL, root: URL }
    private struct DependencyMatch { let url: URL, project: URL, root: URL, activity: Double }
    private struct ProjectMatches { var caches: [CacheMatch] = [], dependencies: [DependencyMatch] = [] }
    private static let skippedDirs: Set<String> = ["Pods", "__pycache__", ".venv", "venv"]
    private static let rebuildManifests: Set<String> = ["uv.lock", "poetry.lock", "Pipfile.lock", "pyproject.toml"]
    private static let modernJSCaches: Set<String> = [".turbo", ".nuxt", ".output", ".svelte-kit", ".astro", ".parcel-cache", ".expo"]
    private static let swiftBuildSubdirs: Set<String> = ["out", "index-build", "arm64-apple-macosx", "x86_64-apple-macosx"]
    private static let cacheDirTagSig = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8), maxDepth = 8

    static func isNextCacheName(_ name: String) -> Bool {
        name == ".next" || (name.hasPrefix(".next-") && name.count > 6 && name.dropFirst(6).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
    }
    static func isBunBuildName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".bun-build") else { return false }
        let parts = name.dropFirst().dropLast(10).split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isHexDigit) }
    }
    static func hasValidCacheDirTag(in dirPath: String) -> Bool {
        let tag = dirPath + "/CACHEDIR.TAG"
        guard FileKind.info(tag)?.kind == .file, let fh = FileHandle(forReadingAtPath: tag) else { return false }
        defer { try? fh.close() }; return (try? fh.read(upToCount: cacheDirTagSig.count)) == cacheDirTagSig
    }

    private func walkProjects() -> ProjectMatches {
        var all = ProjectMatches(), seen: Set<String> = []
        for root in config.effectiveProjectRoots(env: env).map(env.expand) where seen.insert(Self.plainPath(root)).inserted && FileKind.of(root) == .directory {
            let prefix = root.path == "/" ? "/" : root.path + "/"
            for part in (Measure.listDir(root.path) ?? []).parallelMap({ entry -> ProjectMatches in
                var found = ProjectMatches(); let path = prefix + entry.name
                if entry.kind == .file, Self.isBunBuildName(entry.name) { found.caches.append(CacheMatch(url: URL(fileURLWithPath: path), kind: .bunBuild, projectDir: root, root: root)) }
                else if entry.kind == .directory, entry.name != "node_modules", !Self.skippedDirs.contains(entry.name) { _ = walk(path, dirMtime: entry.mtime, depth: 1, root: root, into: &found) }
                return found
            }) { all.caches += part.caches; all.dependencies += part.dependencies }
        }
        return all
    }

    private func walk(_ dir: String, dirMtime: Double, depth: Int, root: URL, into out: inout ProjectMatches) -> (latest: Double, pending: [String]) {
        var latest = dirMtime, pending: [String] = []
        guard depth <= Self.maxDepth, let entries = Measure.listDir(dir) else { return (latest, pending) }
        let siblings = Set(entries.map(\.name)), dirURL = URL(fileURLWithPath: dir), prefix = dir == "/" ? "/" : dir + "/"
        func addCache(_ p: String, _ k: CacheKind, proj: URL = dirURL) { out.caches.append(CacheMatch(url: URL(fileURLWithPath: p), kind: k, projectDir: proj, root: root)) }
        for entry in entries {
            let name = entry.name, path = prefix + name
            guard entry.kind == .directory else {
                if entry.kind == .file, Self.isBunBuildName(name) { addCache(path, .bunBuild) }
                else if entry.kind == .file, name == ".git", let gitDir = gitdirFromFile(path, in: dir) { latest = max(latest, entry.mtime, gitLatest(gitDir)) }
                else { latest = max(latest, entry.mtime) }
                continue
            }
            if Self.isNextCacheName(name) || Self.modernJSCaches.contains(name) {
                if siblings.contains("package.json") { addCache(path, Self.isNextCacheName(name) ? .next : .modernJS) }
            } else if name == ".build", siblings.contains("Package.swift") {
                for sub in Measure.listDir(path) ?? [] where sub.kind == .directory && Self.swiftBuildSubdirs.contains(sub.name) { addCache(path + "/" + sub.name, .swiftBuild) }
            } else if name == "target", Self.hasValidCacheDirTag(in: path) {
                if dirURL.lastPathComponent == "src-tauri" { addCache(path, .cargoTarget, proj: dirURL.deletingLastPathComponent()) }
            } else if name == "node_modules" {
                if siblings.contains("package.json") { pending.append(path); latest = max(latest, shallowLatest(path, dirMtime: entry.mtime)) }
            } else if (name == ".venv" || name == "venv"), FileKind.info(path + "/pyvenv.cfg") != nil {
                if !siblings.isDisjoint(with: Self.rebuildManifests) || siblings.contains(where: { $0.hasPrefix("requirements") && $0.hasSuffix(".txt") }) {
                    pending.append(path); latest = max(latest, virtualEnvLatest(path, dirMtime: entry.mtime))
                }
            } else if name == ".git" {
                latest = max(latest, gitLatest(path))
            } else if !Self.skippedDirs.contains(name) {
                let inner = walk(path, dirMtime: entry.mtime, depth: depth + 1, root: root, into: &out); latest = max(latest, inner.latest); pending += inner.pending
            }
        }
        if siblings.contains(".git") || depth == 1 {
            out.dependencies += pending.map { DependencyMatch(url: URL(fileURLWithPath: $0), project: dirURL, root: root, activity: latest) }; pending = []
        }
        return (latest, pending)
    }

    private func shallowLatest(_ dir: String, dirMtime: Double) -> Double { (Measure.listDir(dir) ?? []).reduce(dirMtime) { max($0, $1.mtime) } }
    private func virtualEnvLatest(_ dir: String, dirMtime: Double) -> Double { (Measure.listDir(dir + "/lib") ?? []).reduce(dirMtime) { max($0, FileKind.info(dir + "/lib/" + $1.name + "/site-packages")?.mtime ?? 0) } }
    private func gitLatest(_ gitDir: String) -> Double { ["", "/index", "/HEAD", "/logs/HEAD", "/FETCH_HEAD", "/ORIG_HEAD"].compactMap { FileKind.info(gitDir + $0)?.mtime }.max() ?? 0 }
    private func gitdirFromFile(_ path: String, in dir: String) -> String? {
        guard let line = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n", maxSplits: 1).first?.trimmingCharacters(in: .whitespacesAndNewlines), line.hasPrefix("gitdir:") else { return nil }
        let target = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return target.isEmpty ? nil : (target.hasPrefix("/") ? target : URL(fileURLWithPath: dir).appendingPathComponent(target).standardizedFileURL.path)
    }

    // MARK: - 构建缓存 & 依赖

    private func buildCaches(_ matches: [CacheMatch]) -> [Candidate] {
        let judged = matches.parallelMap { match -> (CacheMatch, Measurement, Verdict, Git.Tracking?) in
            let m = Measure.measure(match.url, cache: cache), v = cacheVerdict(m); return (match, m, v, v.isDelete ? Git.tracking(of: match.url) : nil)
        }
        return byPath(judged.compactMap { match, m, preliminary, tracking in
            var v = preliminary, blocked = false
            if case .delete(let why) = v {
                if case .untracked? = tracking { if env.processProbe.isInUse(projectDir: match.projectDir, kind: match.kind) { v = .keep(reason: "\(why)，但有进程正在使用"); blocked = true } }
                else { v = .keep(reason: "含 git 跟踪的文件") }
            }
            return mode == .cleanup && !v.isDelete && !blocked ? nil : Candidate(rule: .buildCaches, url: match.url, root: match.root, bytes: m.bytes, lastActivity: m.latest, verdict: v, blockedByProcess: blocked)
        })
    }

    private func cacheVerdict(_ m: Measurement) -> Verdict {
        if m.unreadable { return .keep(reason: "无法完整读取") }
        if m.containsKeypair { return .keep(reason: "含密钥文件（*-keypair.json），已保护") }
        guard let latest = m.latest else { return .keep(reason: "无法读取") }
        let idle = idleDays(latest)
        if idle >= cacheIdleDays { return .delete(reason: Self.idleText(idle)) }
        return m.bytes > Int64(config.buildCaches.sizeCapGB * Format.gigabyte) ? .delete(reason: "超过 \(Format.gb(config.buildCaches.sizeCapGB)) 上限") : .keep(reason: "最近在用")
    }

    private func dependencies(_ matches: [DependencyMatch]) -> [Candidate] {
        let threshold = tight ? config.idleDays : config.dependencies.idleDays, refs = env.externalReferences().map { $0.lowercased() }
        let isRef: (URL) -> Bool = { url in let p = (realPath(url) ?? url.path).lowercased(); return refs.contains { $0 == p || $0.hasPrefix(p + "/") } }
        let make: (DependencyMatch, Int64, Verdict) -> Candidate = { Candidate(rule: .dependencies, url: $0.url, root: $0.root, bytes: $1, lastActivity: Date(timeIntervalSince1970: $0.activity), verdict: $2) }
        let delReason: (Double) -> String = { "项目 \(Int($0)) 天没动，依赖可重新安装" }
        if mode == .cleanup {
            let ready = matches.compactMap { m -> (DependencyMatch, Double)? in
                let idle = (env.now.timeIntervalSince1970 - m.activity) / 86400
                return idle >= threshold && !isRef(m.project) && !env.processProbe.isInUse(projectDir: m.project, kind: .dependencies) ? (m, idle) : nil
            }.parallelMap { (m, idle) -> (DependencyMatch, Double)? in if case .untracked = Git.tracking(of: m.url) { return (m, idle) }; return nil }
                .compactMap { $0 }
            return byPath(ready.parallelMap { m, idle -> Candidate? in let sz = Measure.measure(m.url, cache: cache); return sz.unreadable ? nil : make(m, sz.bytes, .delete(reason: delReason(idle))) }.compactMap { $0 })
        }
        let judged = matches.parallelMap { match -> (DependencyMatch, Measurement, Verdict, Git.Tracking?) in
            let m = Measure.measure(match.url, cache: cache), idle = (env.now.timeIntervalSince1970 - match.activity) / 86400
            let v: Verdict = m.unreadable ? .keep(reason: "无法完整读取") : (idle >= threshold ? .delete(reason: delReason(idle)) : .keep(reason: "项目最近有改动"))
            return (match, m, v, v.isDelete ? Git.tracking(of: match.url) : nil)
        }
        return byPath(judged.map { match, m, preliminary, tracking in
            var v = preliminary
            if v.isDelete {
                if isRef(match.project) { v = .keep(reason: "被全局命令、技能或定时任务引用") }
                else if case .untracked? = tracking { if env.processProbe.isInUse(projectDir: match.project, kind: .dependencies) { v = .keep(reason: "项目里有进程在运行") } }
                else { v = .keep(reason: "含 git 跟踪的文件") }
            }
            return make(match, m.bytes, v)
        })
    }

    // MARK: - Agent 临时目录 & 统一对话评估引擎

    private func agentTemp() -> [Candidate] {
        byPath(scanAge(config.agentTemp.globs.flatMap { Glob.expand($0, env: env) }.map { ($0.url, $0.root) }, rule: .agentTemp, threshold: cacheIdleDays)
            + (config.agentTemp.pruneOldVersions ? MoleRules.oldAgentVersions(env: env, mode: mode, cache: cache) : []))
    }

    static func ageBucket(_ idle: Double) -> String { idle < 3 ? "3 天内更新过" : idle < 7 ? "3–7 天没更新" : idle < 30 ? "7–30 天没更新" : idle < 90 ? "30–90 天没更新" : "90 天以上没更新" }

    private struct ConvRecord {
        var url: URL, extraURLs: [URL] = [], root: URL, minDepth: Int = 1, id: String?, bytes: Int64, latest: Date?
        var archived = false, compressed = false, scanFiles: [URL] = [], guardVerdict: (Verdict, String)? = nil
        var missingInDB = false, isSubagent = false, rootOwnerID: String? = nil, checkMarkOnSubagent = false
    }

    private func evaluateConversations(_ records: [ConvRecord], rule: RuleID, appName: String, idleThreshold: Double, loadedPins: [Pin]?, bind: Bool) -> [Candidate] {
        let marks = bind ? loadedPins.map { bindMarks($0, to: records) } : loadedPins
        let judged = records.filter { !$0.isSubagent }.parallelMap { ($0, regularConvVerdict($0, appName: appName, idleThreshold: idleThreshold, pins: marks)) }
        let verdictOf = Dictionary(judged.compactMap { r, res in r.id.map { ($0, res.0) } }, uniquingKeysWith: { _, b in b })
        return judged.map { makeConv($0.0, rule: rule, $0.1.0, $0.1.1) } + records.filter(\.isSubagent).map { r in
            let maybeMark: (Verdict, String) -> (Verdict, String) = { r.checkMarkOnSubagent ? unlessMarked($0, $1, record: r, pins: marks) : ($0, $1) }
            let (v, cat): (Verdict, String) = r.guardVerdict
                ?? r.rootOwnerID.flatMap { verdictOf[$0] }.map { $0.isDelete ? maybeMark(.delete(reason: "子 agent 的会话，所属对话已可清理"), "子 agent 的会话") : (.keep(reason: "所属对话保留"), "子 agent（所属对话保留）") }
                ?? (r.latest.flatMap { idleDays($0) >= idleThreshold ? maybeMark(.delete(reason: "子 agent 的会话，\(Self.idleText(idleDays($0)))"), "子 agent 的会话") : nil } ?? (.keep(reason: "最近有更新"), "子 agent（最近有更新）"))
            return makeConv(r, rule: rule, v, cat)
        }
    }

    private func makeConv(_ r: ConvRecord, rule: RuleID, _ v: Verdict, _ cat: String) -> Candidate {
        Candidate(rule: rule, url: r.url, extraURLs: r.extraURLs, root: r.root, minDepth: r.minDepth, bytes: r.bytes, lastActivity: r.latest, verdict: v, category: cat)
    }

    private func regularConvVerdict(_ r: ConvRecord, appName: String, idleThreshold: Double, pins: [Pin]?) -> (Verdict, String) {
        if let g = r.guardVerdict { return g }
        guard let latest = r.latest else { return (.keep(reason: "无法读取"), "无法判断") }
        let idle = idleDays(latest), bucket = Self.ageBucket(idle), preliminary: (Verdict, String)
        if r.archived {
            guard idle >= config.idleDays else { return (.keep(reason: "已归档，但最近还有更新"), bucket) }
            preliminary = (.delete(reason: "已归档，\(Self.idleText(idle))"), "已归档")
        } else {
            guard idle >= idleThreshold else { return (.keep(reason: "最近有更新"), bucket) }
            preliminary = r.missingInDB ? (.delete(reason: "\(appName) 里没有这条对话的记录，\(Self.idleText(idle))"), "\(appName) 里没有记录") : (.delete(reason: Self.idleText(idle)), bucket)
        }
        return unlessMarked(preliminary.0, preliminary.1, record: r, pins: pins)
    }

    private func bindMarks(_ loaded: [Pin], to records: [ConvRecord]) -> [Pin] {
        let unbound = loaded.filter { $0.sessionID == nil }; guard let earliest = unbound.map(\.createdAt).min() else { return loaded }
        let tokens = Set(unbound.map(\.token))
        let found = records.filter { !$0.compressed && $0.id != nil && !$0.scanFiles.isEmpty && ($0.latest ?? .distantPast) >= earliest }
            .parallelMap { r -> (String, Set<String>) in (r.id!, r.scanFiles.reduce(into: []) { $0.formUnion(TokenScanner.tokens(in: $1).intersection(tokens)) }) }
        var map: [String: String] = [:]; for (id, hits) in found { for t in hits { map[t] = id } }
        guard !map.isEmpty else { return loaded }
        try? pins.bind(map)
        return loaded.map { var p = $0; if p.sessionID == nil, let id = map[p.token] { p.sessionID = id }; return p }
    }

    private func unlessMarked(_ v: Verdict, _ cat: String, record: ConvRecord, pins: [Pin]?) -> (Verdict, String) {
        guard v.isDelete else { return (v, cat) }
        guard let pins else { return (.keep(reason: "标记名单读取失败，暂不删除"), "无法判断") }
        if let id = record.id?.lowercased(), let pin = pins.first(where: { $0.sessionID?.lowercased() == id }) { return (.keep(reason: "已标记：\(pin.label)"), "已标记") }
        if record.compressed { return record.latest.map { l in pins.contains { $0.sessionID == nil && $0.createdAt <= l } } == true ? (.keep(reason: "可能是被标记的对话（已压缩，无法确认）"), "无法判断") : (v, cat) }
        for f in record.scanFiles { if let pin = PinStore.match(pins: pins, file: f, sessionID: nil) { return (.keep(reason: "已标记：\(pin.label)"), "已标记") } }
        return (v, cat)
    }

    // MARK: - Codex / Claude / Antigravity 对话收集

    private func conversations() -> [Candidate] {
        let loadedPins = try? pins.all()
        let byHome = Dictionary(grouping: config.conversations.codexRoots.map(env.expand)) { $0.deletingLastPathComponent().path }
        return byPath(byHome.flatMap { home, roots -> [Candidate] in
            let files = walkFiles(roots.map(\.path), skipHidden: false).filter { let n = $0.url.lastPathComponent; return n.hasPrefix("rollout-") && (n.hasSuffix(".jsonl") || n.hasSuffix(".jsonl.zst")) }
            guard !files.isEmpty else { return [] }
            let index = try? CodexIndex.load(codexHome: URL(fileURLWithPath: home))
            let records = files.parallelMap { file -> ConvRecord in
                let m = Measure.measure(file.url, cache: cache), compressed = file.url.path.hasSuffix(".zst")
                let recorded = compressed ? String(file.url.path.dropLast(4)) : file.url.path, thread = index?.byPath[recorded]
                let tail = String(URL(fileURLWithPath: recorded).lastPathComponent.dropLast(6).suffix(36))
                let id = thread?.id ?? (UUID(uuidString: tail) != nil ? tail.lowercased() : nil)
                let isSub = thread?.isSubagent == true || id.map { index?.parentOf[$0] != nil } == true
                let guardV: (Verdict, String)? = isSub ? nil : id.flatMap { index?.isPinned($0) == true ? (.keep(reason: "Codex 里 pin 的"), "Codex 里 pin 的") : index?.isInPinnedProject($0) == true ? (.keep(reason: "在 Codex 置顶的项目里"), "在置顶项目里的") : nil }
                return ConvRecord(url: file.url, root: file.root, id: id, bytes: m.bytes, latest: [m.latest, thread?.updatedAt].compactMap { $0 }.max(),
                                  archived: thread?.archived == true || file.root.lastPathComponent == "archived_sessions", compressed: compressed,
                                  scanFiles: compressed ? [] : [file.url], guardVerdict: guardV, missingInDB: index?.hasDatabase == true && thread == nil,
                                  isSubagent: isSub, rootOwnerID: id.flatMap { index?.rootConversation(of: $0) })
            }
            guard index != nil else { return records.map { makeConv($0, rule: .conversations, .keep(reason: "读不懂 Codex 的状态，无法确认哪些对话被置顶，暂不删除"), "无法判断") } }
            return evaluateConversations(records, rule: .conversations, appName: "Codex", idleThreshold: config.conversations.idleDays, loadedPins: loadedPins, bind: true)
        })
    }

    private func claudeConversations() -> [Candidate] {
        let loadedPins = try? pins.all(), fm = FileManager.default
        let records: [ConvRecord] = config.claudeConversations.claudeRoots.map(env.expand).flatMap { root in
            fm.names(at: root.path).map(root.appendingPathComponent).filter { FileKind.of($0) == .directory }.flatMap { pDir -> [ConvRecord] in
                var files: [String: URL] = [:], dirs: [String: URL] = [:]
                for n in fm.names(at: pDir.path) {
                    let u = pDir.appendingPathComponent(n)
                    if case .file = FileKind.of(u), n.hasSuffix(".jsonl"), UUID(uuidString: String(n.dropLast(6))) != nil { files[String(n.dropLast(6))] = u }
                    else if case .directory = FileKind.of(u), UUID(uuidString: n) != nil { dirs[n] = u }
                }
                return Set(files.keys).union(dirs.keys).sorted().parallelMap { id in
                    let file = files[id], dir = dirs[id], parts = [file, dir].compactMap { $0 }.map { Measure.measure($0, cache: cache) }
                    return ConvRecord(url: file ?? dir!, extraURLs: file != nil && dir != nil ? [dir!] : [], root: root, id: id,
                                      bytes: parts.reduce(0) { $0 + $1.bytes }, latest: parts.contains(where: \.unreadable) ? env.now : parts.compactMap(\.latest).max(),
                                      scanFiles: file.map { [$0] } ?? [])
                }
            }
        }
        return byPath(evaluateConversations(records, rule: .claudeConversations, appName: "Claude", idleThreshold: config.claudeConversations.idleDays, loadedPins: loadedPins, bind: false))
    }

    private func antigravityConversations() -> [Candidate] {
        let loadedPins = try? pins.all(), fm = FileManager.default; var seen: Set<String> = []
        struct Bucket { var main: [URL] = [], sidecars: [URL] = [], brain: URL?, ann: URL?, imp: URL?, archived = false }
        return byPath(config.antigravityConversations.roots.map(env.expand).filter { seen.insert(Self.plainPath($0)).inserted && FileKind.of($0) == .directory }.flatMap { root -> [Candidate] in
            var buckets: [String: Bucket] = [:]
            for (rel, archived) in [("conversations", false), ("conversations_archive", true)] {
                let dir = root.appendingPathComponent(rel)
                for n in fm.names(at: dir.path) where !n.hasPrefix(".") {
                    let u = dir.appendingPathComponent(n); guard FileKind.of(u) == .file else { continue }
                    let pair: (String, Bool)? = n.hasSuffix(".db-wal") || n.hasSuffix(".db-shm") ? (String(n.dropLast(7)), true) : n.hasSuffix(".db") || n.hasSuffix(".pb") ? (String(n.dropLast(3)), false) : nil
                    guard let (id, isSide) = pair, UUID(uuidString: id) != nil else { continue }
                    let k = id.lowercased()
                    if isSide { buckets[k, default: Bucket()].sidecars.append(u) } else { buckets[k, default: Bucket()].main.append(u) }
                    if archived { buckets[k, default: Bucket()].archived = true }
                }
            }
            for (rel, suffix, isDir, set) in [("brain", "", true, { (b: inout Bucket, u: URL) in b.brain = u }), ("annotations", ".pbtxt", false, { $0.ann = $1 }), ("implicit", ".pb", false, { $0.imp = $1 })] as [(String, String, Bool, (inout Bucket, URL) -> Void)] {
                let dir = root.appendingPathComponent(rel)
                for n in fm.names(at: dir.path) where suffix.isEmpty || n.hasSuffix(suffix) {
                    let id = String(n.dropLast(suffix.count)), u = dir.appendingPathComponent(n)
                    if UUID(uuidString: id) != nil, FileKind.of(u) == (isDir ? .directory : .file) { set(&buckets[id.lowercased(), default: Bucket()], u) }
                }
            }
            guard !buckets.isEmpty else { return [] }
            let index = try? AntigravityIndex.load(antigravityHome: root)
            let records = buckets.keys.sorted().parallelMap { id -> ConvRecord in
                let b = buckets[id]!, all = b.main.sorted { $0.path < $1.path } + b.sidecars.sorted { $0.path < $1.path } + [b.brain, b.ann, b.imp].compactMap { $0 }
                let hasPrimary = !b.main.isEmpty || b.brain != nil || b.ann != nil || b.imp != nil
                var bytes: Int64 = 0, dates: [Date] = [], unreadable = false
                for u in all {
                    let m = Measure.measure(u, cache: cache); bytes += m.bytes; unreadable = unreadable || m.unreadable
                    let n = u.lastPathComponent
                    if !(hasPrimary && (n.hasSuffix(".db-shm") || (n.hasSuffix(".db-wal") && m.bytes == 0))), let t = m.latest { dates.append(t) }
                }
                if let c = index?.byID[id] { dates += [c.lastModifiedAt, c.lastUserInputAt].compactMap { $0 } }
                if let v = index?.annotations[id]?.lastUserViewAt { dates.append(v) }
                let transcripts = b.brain.map { brain in ["transcript.jsonl", "transcript_full.jsonl"].map { brain.appendingPathComponent(".system_generated/logs/\($0)") }.filter { FileKind.of($0) == .file } } ?? []
                let guardV: (Verdict, String)? = (unreadable || index?.unreadableAnnotations.contains(id) == true) ? (.keep(reason: "无法完整读取"), "无法判断")
                    : index?.isRunning(id) == true ? (.keep(reason: "正在运行"), "正在运行")
                    : index?.isPinned(id) == true ? (.keep(reason: "Antigravity 里置顶的"), "Antigravity 里置顶的")
                    : index?.isStarred(id) == true ? (.keep(reason: "Antigravity 里标星的"), "Antigravity 里标星的") : nil
                return ConvRecord(url: all[0], extraURLs: Array(all.dropFirst()), root: root, minDepth: 2, id: id, bytes: bytes,
                                  latest: dates.max(), archived: b.archived || index?.isArchived(id) == true, scanFiles: transcripts,
                                  guardVerdict: guardV, missingInDB: index?.hasDatabase == true && index?.byID[id] == nil,
                                  isSubagent: index?.isSubagent(id) == true, rootOwnerID: index?.rootConversation(of: id), checkMarkOnSubagent: true)
            }
            guard index != nil else { return records.map { makeConv($0, rule: .antigravityConversations, .keep(reason: "读不懂 Antigravity 的状态，暂不删除"), "无法判断") } }
            return evaluateConversations(records, rule: .antigravityConversations, appName: "Antigravity", idleThreshold: config.antigravityConversations.idleDays, loadedPins: loadedPins, bind: true)
        })
    }

    // MARK: - 包缓存 / 应用缓存 / 工作副本 / 其他大户

    private func packageCaches() -> [Candidate] {
        let measured = config.packageCaches.paths.map(env.expand).filter { FileKind.of($0) == .directory }.parallelMap { ($0, Measure.measure($0, cache: cache)) }
        let total = measured.reduce(Int64(0)) { $0 + $1.1.bytes }, cap = tight ? 0 : Int64(config.packageCaches.totalCapGB * Format.gigabyte), capText = Format.gb(config.packageCaches.totalCapGB)
        let verdict: Verdict = total <= cap ? .keep(reason: "包缓存合计 \(Format.bytes(total))，未到 \(capText) 上限") : (tight ? .delete(reason: "空间不足，清空包缓存") : .delete(reason: "包缓存合计 \(Format.bytes(total))，超过 \(capText) 上限"))
        return byPath(measured.map { Candidate(rule: .packageCaches, url: $0.0, root: env.home, minDepth: 2, bytes: $0.1.bytes, lastActivity: $0.1.latest, verdict: $0.1.unreadable ? .keep(reason: "无法完整读取") : verdict) })
    }

    private func appCaches() -> [Candidate] {
        let owned = Set(config.packageCaches.paths.map { Self.plainPath(env.expand($0)) } + config.agentTemp.globs.flatMap { Glob.expand($0, env: env) }.map { Self.plainPath($0.url) })
        let skipExact = Set(Config.AppCaches.builtinSkipExact.map { $0.lowercased() }), skipPrefixes = config.appCaches.skipPrefixes.map { $0.lowercased() }, cutoff = env.now.addingTimeInterval(-cacheIdleDays * 86400)
        let entries: [(url: URL, root: URL, isAI: Bool)] = config.appCaches.roots.map(env.expand).flatMap { root in
            FileManager.default.names(at: root.path).compactMap { name -> (URL, URL, Bool)? in
                let lower = name.lowercased(), url = root.appendingPathComponent(name)
                guard !name.hasPrefix("."), !skipExact.contains(lower), !skipPrefixes.contains(where: lower.hasPrefix),
                      let kind = FileKind.of(url), kind == .directory || kind == .file, !owned.contains(Self.plainPath(url)) else { return nil }
                let isAI = Config.AppCaches.aiToolKeywords.contains(where: lower.contains)
                return mode == .cleanup && config.appCaches.keepAITools && isAI ? nil : (url, root, isAI)
            }
        }
        let base: [Candidate] = entries.parallelMap { e -> (URL, URL, Measurement, Verdict)? in
            guard let m = Measure.measure(e.url, cutoff: cutoff, mode: mode, cache: cache) else { return nil }
            return (e.url, e.root, m, config.appCaches.keepAITools && e.isAI ? .keep(reason: "AI 工具的缓存，按设置保留") : idleVerdict(m, threshold: cacheIdleDays))
        }.compactMap { $0 }.compactMap { url, root, m, preliminary in
            var v = preliminary, blocked = false
            if case .delete(let why) = v, ChromiumGuard.hasLiveLockInOrUnder(url, probe: env.processProbe) { v = .keep(reason: "\(why)，但应用正在运行"); blocked = true }
            return mode == .cleanup && !v.isDelete && !blocked ? nil : Candidate(rule: .appCaches, url: url, root: root, bytes: m.bytes, lastActivity: m.latest, verdict: v, blockedByProcess: blocked)
        }
        return byPath(base + MoleRules.aiToolLeafCaches(env: env, idleDays: cacheIdleDays, mode: mode, cache: cache) + MoleRules.codeSignClones(env: env, idleDays: cacheIdleDays, mode: mode, cache: cache))
    }

    private func workCopies() -> [Candidate] {
        let globs = config.workCopies.globs + config.effectiveProjectRoots(env: env).flatMap { ["\($0)/*-worktrees/*", "\($0)/*-build*"] }
        var seen: Set<String> = []
        let matches = globs.flatMap { Glob.expand($0, env: env) }.filter { FileKind.of($0.url) == .directory && seen.insert(Self.plainPath($0.url)).inserted }
        let cutoff = env.now.addingTimeInterval(-config.workCopies.idleDays * 86400)
        let cleanReason: (Double, URL) -> String = { "干净的 git 工作树，\(Int($0)) 天没动；分支保留在 \($1.lastPathComponent)" }
        if mode == .cleanup {
            let ready = matches.parallelMap { m in worktreeGitMain(m.url).main.map { (m, $0) } }.compactMap { $0 }.filter { !env.processProbe.isInUse(projectDir: $0.0.url, kind: .dependencies) }
            return byPath(ready.parallelMap { match, main -> Candidate? in
                guard let m = Measure.measure(match.url, cutoff: cutoff, mode: .cleanup, cache: cache), !m.unreadable, let latest = m.latest, idleDays(latest) >= config.workCopies.idleDays else { return nil }
                return Candidate(rule: .workCopies, url: match.url, root: match.root, bytes: m.bytes, lastActivity: m.latest, verdict: .delete(reason: cleanReason(idleDays(latest), main)), postDelete: .pruneWorktrees(mainRepository: main))
            }.compactMap { $0 })
        }
        let evaluated = matches.parallelMap { match -> (Glob.Match, Measurement, Verdict, URL?) in
            let m = Measure.measure(match.url, cache: cache)
            guard config.workCopies.enabled || includeDisabled else { return (match, m, .keep(reason: "仅展示，不自动清理"), nil) }
            if FileKind.of(match.url.appendingPathComponent(".git")) != .file { return (match, m, .keep(reason: "不是 git 工作树，无法确认里面有没有独有的改动"), nil) }
            if m.unreadable { return (match, m, .keep(reason: "无法完整读取"), nil) }
            guard let latest = m.latest else { return (match, m, .keep(reason: "无法读取"), nil) }
            let idle = idleDays(latest); guard idle >= config.workCopies.idleDays else { return (match, m, .keep(reason: "最近有改动"), nil) }
            let (main, reason) = worktreeGitMain(match.url)
            return main.map { (match, m, .delete(reason: cleanReason(idle, $0)), $0) } ?? (match, m, .keep(reason: reason!), nil)
        }
        return byPath(evaluated.map { match, m, preliminary, main in
            let inUse = main != nil && env.processProbe.isInUse(projectDir: match.url, kind: .dependencies)
            return Candidate(rule: .workCopies, url: match.url, root: match.root, bytes: m.bytes, lastActivity: m.latest, verdict: inUse ? .keep(reason: "工作树里有进程在运行") : preliminary, postDelete: inUse ? nil : main.map { .pruneWorktrees(mainRepository: $0) })
        })
    }

    private func worktreeGitMain(_ url: URL) -> (main: URL?, reason: String?) {
        guard FileKind.of(url.appendingPathComponent(".git")) == .file else { return (nil, "不是 git 工作树，无法确认里面有没有独有的改动") }
        guard let status = Git.output(["-C", url.path, "status", "--porcelain"]) else { return (nil, "读不出 git 状态") }
        guard status.isEmpty else { return (nil, "有未提交的改动") }
        let branches = (Git.output(["-C", url.path, "branch", "-a", "--contains", "HEAD"]) ?? "").split(separator: "\n").filter { !$0.contains("HEAD detached") && !$0.contains("(no branch") }
        guard !branches.isEmpty else { return (nil, "当前提交不在任何分支上") }
        guard let common = Git.output(["-C", url.path, "rev-parse", "--path-format=absolute", "--git-common-dir"]), common.hasSuffix("/.git") else { return (nil, "找不到所属的主仓库") }
        return (URL(fileURLWithPath: String(common.dropLast(5))), nil)
    }

    private func bigItems() -> [Candidate] {
        Config.BigItems.builtin.compactMap { item in
            let url = env.expand(item.path); guard FileKind.of(url) != nil else { return nil }
            let m = Measure.measure(url, cache: cache)
            return Candidate(rule: .bigItems, url: url, root: env.home, minDepth: 2, bytes: m.bytes, lastActivity: m.latest, verdict: .keep(reason: item.note))
        }
    }
}

extension Verdict { var isDelete: Bool { if case .delete = self { return true }; return false } }
