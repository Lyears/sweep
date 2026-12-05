import Darwin
import Foundation

/// 检查 Chromium / Electron 配置目录的 SingletonLock（fail-closed：无法解析或 PID 存活均视为占用）。
public enum ChromiumGuard {
    public static func hasLiveSingletonLock(in dir: URL, probe: ProcessProbe) -> Bool {
        let lock = dir.appendingPathComponent("SingletonLock"); var st = stat()
        if lstat(lock.path, &st) != 0 { return errno != ENOENT && errno != ENOTDIR }
        guard (st.st_mode & S_IFMT) == S_IFLNK else { return true }
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: lock.path),
              let dash = dest.lastIndex(of: "-"), let pid = Int32(dest[dest.index(after: dash)...]), pid > 0 else { return true }
        return probe.isProcessAlive(pid: pid)
    }
    static func hasLiveLockInOrUnder(_ dir: URL, probe: ProcessProbe) -> Bool {
        hasLiveSingletonLock(in: dir, probe: probe) || FileManager.default.names(at: dir.path).contains {
            let sub = dir.appendingPathComponent($0); return FileKind.of(sub) == .directory && hasLiveSingletonLock(in: sub, probe: probe)
        }
    }
}

/// Mole P0 清理能力：AI 精准缓存叶、Chromium 签名副本（5 重守卫）、AI Agent 旧版本二进制修剪。
enum MoleRules {
    private static let chromiumLeaves = [
        "Cache", "Code Cache", "GPUCache", "GraphiteDawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
        "component_crx_cache", "extensions_crx_cache", "Default/Cache", "Default/Code Cache", "Default/GPUCache", "Default/Service Worker/CacheStorage",
    ]
    private static let aiSpecs: [(root: String, leaves: [String], partitions: String?, keywords: [String])] = [
        ("~/Library/Caches/Codex", ["Default/Cache", "Default/Code Cache", "codex-browser-app/Cache", "codex-browser-app/Code Cache"], "Default/Partitions", ["codex", "Codex.app"]),
        ("~/Library/Application Support/Antigravity", ["Cache", "Code Cache", "GPUCache", "GraphiteDawnCache", "DawnGraphiteCache", "DawnWebGPUCache"], nil, ["antigravity", "Antigravity.app", "language_server"]),
        ("~/.gemini/antigravity-browser-profile", chromiumLeaves, nil, ["antigravity", "Antigravity.app", "language_server"]),
        ("~/Library/Application Support/Claude", ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "sentry"], nil, ["Claude.app", "/Claude"]),
        ("~/.cache/chrome-devtools-mcp/chrome-profile", chromiumLeaves, nil, ["chrome-devtools-mcp", "chrome-profile"]),
    ]

    static func aiToolLeafCaches(env: Env, idleDays: Double, mode: ScanMode, cache: DirCache?) -> [Candidate] {
        let idleSec = idleDays * 86400, cutoff = env.now.addingTimeInterval(-idleSec)
        return aiSpecs.flatMap { spec -> [Candidate] in
            let root = env.expand(spec.root); guard FileKind.of(root) == .directory else { return [] }
            let partLeaves = spec.partitions.map { subdirs(of: root.appendingPathComponent($0)).flatMap { [$0.appendingPathComponent("Cache"), $0.appendingPathComponent("Code Cache")] } } ?? []
            let existing = (spec.leaves.map(root.appendingPathComponent) + partLeaves).filter { FileKind.of($0) == .directory }
            guard !existing.isEmpty else { return [] }
            let running = env.processProbe.isAppRunning(keywords: spec.keywords) || ChromiumGuard.hasLiveLockInOrUnder(root, probe: env.processProbe)
            return existing.compactMap { leaf in
                guard let m = Measure.measure(leaf, cutoff: cutoff, mode: mode, cache: cache) else { return nil }
                let (v, blocked) = evaluateStale(m, env: env, idleSec: idleSec) { running ? (.keep(reason: "\($0)，但应用正在运行"), true) : (.delete(reason: $0), false) }
                return mode == .cleanup && !blocked && !v.isDelete ? nil : Candidate(rule: .appCaches, url: leaf, root: root, minDepth: 1, bytes: m.bytes, lastActivity: m.latest, verdict: v, blockedByProcess: blocked, category: "AI 应用精准缓存")
            }
        }
    }

    private static let browserNames: [String: String] = [
        "com.google.Chrome": "Google Chrome", "com.google.Chrome.beta": "Google Chrome Beta", "com.google.Chrome.dev": "Google Chrome Dev", "com.google.Chrome.canary": "Google Chrome Canary",
        "org.chromium.Chromium": "Chromium", "com.brave.Browser": "Brave Browser", "com.brave.Browser.beta": "Brave Browser Beta", "com.brave.Browser.nightly": "Brave Browser Nightly",
        "com.microsoft.edgemac": "Microsoft Edge", "com.microsoft.edgemac.Beta": "Microsoft Edge Beta", "com.microsoft.edgemac.Dev": "Microsoft Edge Dev", "com.microsoft.edgemac.Canary": "Microsoft Edge Canary",
        "net.imput.helium": "Helium",
    ]

    static func codeSignClones(env: Env, idleDays: Double, mode: ScanMode, cache: DirCache?) -> [Candidate] {
        guard let rawRoot = env.systemTempCachesRoot, FileKind.of(rawRoot) == .directory else { return [] }
        let root = URL(fileURLWithPath: realPath(rawRoot) ?? rawRoot.path), idleSec = max(idleDays * 86400, 3600), cutoff = env.now.addingTimeInterval(-idleSec)
        let xDirs = subdirs(of: root).flatMap(subdirs).map { $0.appendingPathComponent("X") }.filter { FileKind.of($0) == .directory }
        return xDirs.flatMap(subdirs).filter { $0.lastPathComponent.hasSuffix(".code_sign_clone") }.flatMap { outer -> [Candidate] in
            let bid = String(outer.lastPathComponent.dropLast(16)); guard let browserName = browserNames[bid] else { return [] }
            let keywords = [browserName + ".app", browserName]
            return subdirs(of: outer).filter { $0.lastPathComponent.hasPrefix("code_sign_clone.") }.compactMap { clone in
                let exec = verifiedExecutable(in: clone, expectedBundleID: bid)
                if exec == nil && mode == .cleanup { return nil }
                guard let m = Measure.measure(clone, cutoff: cutoff, mode: mode, cache: cache) else { return nil }
                let (v, blocked): (Verdict, Bool) = exec != nil ? evaluateStale(m, env: env, idleSec: idleSec) { why in
                    if env.processProbe.isAppRunning(keywords: keywords) { return (.keep(reason: "\(why)，但浏览器正在运行"), true) }
                    switch env.processProbe.hasOpenFileHandle(under: clone.path) {
                    case false?: return (.delete(reason: why), false)
                    case true?: return (.keep(reason: "\(why)，但文件仍被进程打开"), true)
                    case nil: return (.keep(reason: "无法确认文件句柄占用，暂不删除"), false)
                    }
                } : (.keep(reason: "签名副本结构校验未通过，已跳过"), false)
                return mode == .cleanup && !blocked && !v.isDelete ? nil : Candidate(rule: .appCaches, url: clone, root: root, minDepth: 4, bytes: m.bytes, lastActivity: m.latest, verdict: v, blockedByProcess: blocked, category: "浏览器签名副本")
            }
        }
    }

    private static func verifiedExecutable(in clone: URL, expectedBundleID: String) -> String? {
        let entries = FileManager.default.names(at: clone.path).filter { $0 != ".DS_Store" }
        guard entries.count == 1, entries[0].hasSuffix(".app") || entries[0].hasSuffix(".app.bundle") else { return nil }
        let app = clone.appendingPathComponent(entries[0]), contents = app.appendingPathComponent("Contents")
        let macOS = contents.appendingPathComponent("MacOS"), plist = contents.appendingPathComponent("Info.plist")
        guard FileKind.of(app) == .directory, FileKind.of(contents) == .directory, FileKind.of(macOS) == .directory,
              FileKind.of(plist) == .file, let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bid = dict["CFBundleIdentifier"] as? String, bid == expectedBundleID, browserNames[bid] != nil,
              let exec = dict["CFBundleExecutable"] as? String, !exec.isEmpty, !exec.contains("/"), exec != ".", exec != ".." else { return nil }
        let execURL = macOS.appendingPathComponent(exec)
        return FileKind.of(execURL) == .file ? (realPath(execURL) ?? execURL.path) : nil
    }

    struct SemVer: Comparable {
        let nums: [Int], pre: [String]
        static func parse(_ raw: String) -> SemVer? {
            var s = raw
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
            let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let rawNums = parts[0].split(separator: ".", omittingEmptySubsequences: false), nums = rawNums.compactMap { Int($0) }.filter { $0 >= 0 }
            guard (3...4).contains(rawNums.count), nums.count == rawNums.count, parts.count < 2 || !parts[1].isEmpty else { return nil }
            return SemVer(nums: nums, pre: parts.count == 2 ? parts[1].split(separator: ".").map(String.init) : [])
        }
        static func < (l: SemVer, r: SemVer) -> Bool {
            for i in 0..<max(l.nums.count, r.nums.count) { let a = i < l.nums.count ? l.nums[i] : 0, b = i < r.nums.count ? r.nums[i] : 0; if a != b { return a < b } }
            if l.pre.isEmpty != r.pre.isEmpty { return !l.pre.isEmpty }
            for (a, b) in zip(l.pre, r.pre) where a != b {
                if let ai = Int(a), let bi = Int(b) { return ai < bi }
                return Int(a) != nil ? true : (Int(b) != nil ? false : a < b)
            }
            return l.pre.count < r.pre.count
        }
    }

    private struct VersionSource { enum Active { case file(String), symlinks([String]), keepLatestTwo }; let roots: [String], active: Active, dirsOnly: Bool, prefix: String?, appKeywords: [String]? }
    private static let versionSources: [VersionSource] = [
        .init(roots: ["~/Library/Application Support/Claude/claude-code", "~/Library/Application Support/Claude/claude-code-vm"],
              active: .file("~/Library/Application Support/Claude/claude-code-vm/.sdk-version"), dirsOnly: false, prefix: nil, appKeywords: ["Claude.app", "/Claude", "claude-code"]),
        .init(roots: ["~/.local/share/claude/versions"], active: .symlinks(["~/.local/bin/claude"]), dirsOnly: false, prefix: nil, appKeywords: nil),
        .init(roots: ["~/.local/share/cursor-agent/versions"], active: .symlinks(["~/.local/bin/cursor-agent", "~/.local/share/cursor-agent/current"]), dirsOnly: false, prefix: nil, appKeywords: nil),
        .init(roots: ["~/.agent-browser/browsers"], active: .keepLatestTwo, dirsOnly: true, prefix: "chrome-", appKeywords: nil),
    ]

    static func oldAgentVersions(env: Env, mode: ScanMode, cache: DirCache?) -> [Candidate] {
        var cmdsCache: (loaded: Bool, cmds: [String]?) = (false, nil)
        let cmdBlocked: (URL) -> Bool = { url in
            if !cmdsCache.loaded { cmdsCache = (true, env.processProbe.runningCommands()) }
            guard let cmds = cmdsCache.cmds else { return true }
            let resolved = realPath(url) ?? url.path, rel = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            return cmds.contains { $0.contains(resolved) || $0.contains(url.path) || $0.contains(rel) }
        }
        return versionSources.flatMap { src -> [Candidate] in
            let roots = src.roots.map(env.expand), actives: Set<String>?
            switch src.active {
            case .file(let p): guard let v = (try? String(contentsOf: env.expand(p), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return [] }; actives = [v]
            case .symlinks(let links): let vs = activeFromSymlinks(links.map(env.expand), under: roots[0]); guard !vs.isEmpty else { return [] }; actives = vs
            case .keepLatestTwo: actives = nil
            }
            let blocked: (URL) -> Bool = src.appKeywords.map { kw in let r = env.processProbe.isAppRunning(keywords: kw); return { _ in r } } ?? cmdBlocked
            return roots.flatMap { pruneVersions(in: $0, actives: actives, dirsOnly: src.dirsOnly, prefix: src.prefix, isBlocked: blocked, mode: mode, cache: cache) }
        }
    }

    private static func activeFromSymlinks(_ links: [URL], under versionsDir: URL) -> Set<String> {
        guard let realBase = realPath(versionsDir) else { return [] }
        let basePrefix = realBase.hasSuffix("/") ? realBase : realBase + "/"
        var found: Set<String> = []
        for link in links where FileKind.of(link) == .symlink {
            if let resolved = realPath(link), resolved.hasPrefix(basePrefix),
               let first = resolved.dropFirst(basePrefix.count).split(separator: "/", maxSplits: 1).first, !first.isEmpty { found.insert(String(first)) }
        }
        return found
    }

    private static func pruneVersions(in root: URL, actives: Set<String>?, dirsOnly: Bool, prefix: String?,
                                      isBlocked: (URL) -> Bool, mode: ScanMode, cache: DirCache?) -> [Candidate] {
        guard FileKind.of(root) == .directory else { return [] }
        let parsed: [(name: String, url: URL, ver: SemVer)] = FileManager.default.names(at: root.path).compactMap { name in
            let url = root.appendingPathComponent(name)
            guard let k = FileKind.of(url), dirsOnly ? k == .directory : (k == .directory || k == .file) else { return nil }
            let raw = prefix.map { name.hasPrefix($0) ? String(name.dropFirst($0.count)) : nil } ?? name
            return raw.flatMap(SemVer.parse).map { (name, url, $0) }
        }.sorted { $0.ver > $1.ver }
        var keep: Set<String> = []
        if let actives {
            guard parsed.contains(where: { actives.contains($0.name) }) else { return [] }
            keep.formUnion(actives)
            if let second = parsed.first(where: { !actives.contains($0.name) }) { keep.insert(second.name) }
        } else { guard parsed.count > 2 else { return [] }; keep.formUnion(parsed.prefix(2).map(\.name)) }
        let activeDesc = actives.map { $0.sorted().joined(separator: ", ") }
        return parsed.compactMap { item in
            let isKeep = keep.contains(item.name); if mode == .cleanup && isKeep { return nil }
            let m = Measure.measure(item.url, cache: cache)
            let (v, blocked): (Verdict, Bool) = isKeep ? (.keep(reason: actives?.contains(item.name) == true ? "当前激活版本" : "保留次新版本"), false)
                : m.unreadable ? (.keep(reason: "无法完整读取"), false)
                : isBlocked(item.url) ? (.keep(reason: "旧版本，但有进程正在使用"), true)
                : (.delete(reason: activeDesc.map { "旧版本（当前 \($0)）" } ?? "旧版本（已保留最新 2 个版本）"), false)
            return Candidate(rule: .agentTemp, url: item.url, root: root, minDepth: 1, bytes: m.bytes, lastActivity: m.latest, verdict: v, blockedByProcess: blocked, category: "旧版本二进制")
        }
    }

    private static func subdirs(of dir: URL) -> [URL] { FileManager.default.names(at: dir.path).map(dir.appendingPathComponent).filter { FileKind.of($0) == .directory } }
    private static func evaluateStale(_ m: Measurement, env: Env, idleSec: Double, onStale: (String) -> (Verdict, Bool)) -> (Verdict, Bool) {
        if m.unreadable { return (.keep(reason: "无法完整读取"), false) }
        guard let latest = m.latest else { return (.keep(reason: "无法读取"), false) }
        let elapsed = env.now.timeIntervalSince(latest)
        return elapsed >= idleSec ? onStale(Scanner.idleText(elapsed / 86400)) : (.keep(reason: "最近有更新"), false)
    }
}
