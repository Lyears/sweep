import Foundation

public struct DeletedItem: Codable, Equatable { public var rule: RuleID, path: String, bytes: Int64, reason: String }

public struct RunReport: Equatable {
    public var date: Date, dryRun: Bool, deleted: [DeletedItem] = [], errors: [String] = []
    public var freedBytes: Int64 { deleted.reduce(0) { $0 + $1.bytes } }
}

/// 执行删除。只处理 verdict 为 delete 的项，且每一项删除前都重新过一遍 PathGuard。
public struct Cleaner {
    let env: Env
    private static let prunedRules: Set<RuleID> = [.conversations, .claudeConversations, .artifacts]
    public init(env: Env) { self.env = env }

    /// progress 在每一项处理完且日志落盘后调用，防止中途终止丢失记录。
    public func run(_ candidates: [Candidate], dryRun: Bool, cache: DirCache? = nil,
                    progress: ((DeletedItem) -> Void)? = nil) -> RunReport {
        var report = RunReport(date: env.now, dryRun: dryRun)
        let fm = FileManager.default
        for c in candidates {
            guard case .delete(let reason) = c.verdict else { continue }
            let targets = [c.url] + c.extraURLs
            if let (url, rej) = targets.lazy.compactMap({ u in PathGuard.validate(u, root: c.root, minDepth: c.minDepth).map { (u, $0) } }).first {
                report.errors.append("\(url.path)：校验未通过（\(rej)）"); log("REFUSE", c, "\(rej)"); continue
            }
            if !dryRun {
                var removed: [String] = [], failure: String?
                for url in targets {
                    do { try fm.removeItem(at: url); removed.append(url.path) }
                    catch { failure = "\(url.path)：\(error.localizedDescription)"; break }
                }
                removed.forEach { cache?.invalidate(path: $0, recursive: true) }
                if let failure {
                    report.errors.append(failure)
                    log("ERROR", c, failure + (removed.isEmpty ? "" : "（此前已删除 \(removed.count) 个关联项）")); continue
                }
                if Self.prunedRules.contains(c.rule) { pruneEmptyParents(of: c.url, upTo: c.root) }
                if case .pruneWorktrees(let main)? = c.postDelete { _ = Git.output(["-C", main.path, "worktree", "prune"]) }
            }
            let item = DeletedItem(rule: c.rule, path: c.url.path, bytes: c.bytes, reason: reason)
            report.deleted.append(item)
            log(dryRun ? "DRYRUN" : "DELETE", c, reason + (c.extraURLs.isEmpty ? "" : "（含 \(c.extraURLs.count) 个关联项）"))
            progress?(item)
        }
        return report
    }

    private func pruneEmptyParents(of url: URL, upTo root: URL) {
        let prefix = root.standardizedFileURL.path + "/"
        var dir = url.deletingLastPathComponent().standardizedFileURL
        while dir.path.hasPrefix(prefix), rmdir(dir.path) == 0 { dir = dir.deletingLastPathComponent() }
    }

    private func log(_ action: String, _ c: Candidate, _ detail: String) {
        SweepLog.append("\(SweepLog.stamp(env.now)) \(action) \(c.rule.rawValue) \(Format.bytes(c.bytes)) \(c.url.path) — \(detail)", env: env)
    }
}

/// 清理日志。删文件和结束进程都写在这里，超过 5 MiB 自动轮转一份。
enum SweepLog {
    private static let maxBytes: Int64 = 5 << 20
    static func stamp(_ date: Date) -> String { let f = ISO8601DateFormatter(); f.timeZone = .current; return f.string(from: date) }

    static func append(_ line: String, env: Env) {
        let fm = FileManager.default
        try? fm.createDirectory(at: env.logDir, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: env.logFile.path))?[.size] as? Int64, size > maxBytes {
            let old = env.logFile.appendingPathExtension("1")
            try? fm.removeItem(at: old); try? fm.moveItem(at: env.logFile, to: old)
        }
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: env.logFile) {
            defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: data)
        } else { try? data.write(to: env.logFile) }
    }
}

public enum ZeroInt<T: FixedWidthInteger & Codable>: DefaultValue { public static var defaultValue: T { 0 } }
public struct RunRecord: Codable, Equatable { public var date: Date, kind: String, deletedCount: Int, freedBytes: Int64, errorCount: Int }

public struct SweepState: Codable, Equatable {
    @Default<False> public var armed = false
    public var lastRun: Date?, lastDailyRun: Date?, lastTightRun: Date?, lastLowSpaceNotice: Date?
    @Default<ZeroInt<Int64>> public var lastFreedBytes: Int64 = 0
    @Default<ZeroInt<Int>> public var lastDeletedCount = 0
    @Default<ZeroInt<Int>> public var lastErrorCount = 0
    @Default<ZeroInt<Int64>> public var totalFreedBytes: Int64 = 0
    @Default<EmptyArray<RunRecord>> public var history: [RunRecord] = []
    private static let historyLimit = 20
    public init() {}

    mutating func append(_ record: RunRecord) {
        history.append(record)
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }

    /// 读不出来就当作全新状态（armed 回到 false，需要重新确认）。
    public static func load(from url: URL) -> SweepState { (try? JSONFiles.read(SweepState.self, from: url)) ?? SweepState() }
    public func save(to url: URL) throws { try JSONFiles.write(self, to: url) }
}

public enum RunMode { case scheduled, manual }
public enum TickAction: Equatable { case none, pendingConfirmation, daily, emergency }

public struct RunOutcome {
    public var report: RunReport?, pendingBytes: Int64 = 0, pendingCount = 0, blocked: [Candidate] = []
}

public struct TickOutcome {
    public var action = TickAction.none, reports: [RunReport] = [], blocked: [Candidate] = []
    public var pendingBytes: Int64 = 0, pendingCount = 0, stillLow = false, freeAfter: Int64 = 0, processes: ProcessResult?
}

public struct Runner {
    let env: Env
    private static let cleanedRules = Set(RuleID.allCases).subtracting([.bigItems])
    private static let tightInterval: TimeInterval = 3600, noticeInterval: TimeInterval = 24 * 3600
    public init(env: Env) { self.env = env }

    private func scan(_ config: Config, tight: Bool, cache: DirCache?) -> [Candidate] {
        Scanner(config: config, env: env, pins: PinStore(file: env.pinsFile), tight: tight, mode: .cleanup, cache: cache).scan(rules: Self.cleanedRules)
    }

    private func execute(_ config: Config, tight: Bool, dryRun: Bool, cache: DirCache?) -> (RunReport, [Candidate]) {
        let candidates = scan(config, tight: tight, cache: cache)
        return (Cleaner(env: env).run(candidates, dryRun: dryRun, cache: cache), candidates.filter(\.blockedByProcess))
    }

    private func pending(_ candidates: [Candidate]) -> (Int, Int64) {
        let d = candidates.filter(\.isDelete); return (d.count, d.reduce(0) { $0 + $1.bytes })
    }

    /// 定时任务入口：按空间余量与每日计划决定是否执行清理，并视配置清理闲置进程。
    public func tick() throws -> TickOutcome {
        let config = try Config.load(from: env.configFile)
        var state = SweepState.load(from: env.stateFile), outcome = TickOutcome()
        if config.processes.enabled { outcome.processes = ProcessReaper(env: env).run(config.processes, end: true) }
        let since: (Date?) -> TimeInterval = { $0.map { env.now.timeIntervalSince($0) } ?? .infinity }
        let floor = Int64(config.lowSpaceGB * Format.gigabyte), target = Int64(config.targetFreeGB * Format.gigabyte)
        let dailyDue = state.lastDailyRun.map { $0 < lastDailyBoundary(hour: config.dailyHour) } ?? true
        outcome.freeAfter = env.freeBytes()

        guard state.armed else {
            guard dailyDue else { return outcome }
            let cache = env.loadDirCache(config: config); defer { cache?.save(to: env.dirCacheFile) }
            (outcome.pendingCount, outcome.pendingBytes) = pending(scan(config, tight: false, cache: cache))
            outcome.action = .pendingConfirmation; state.lastDailyRun = env.now.wholeSeconds
            try state.save(to: env.stateFile); return outcome
        }

        var passes: [Bool]
        if outcome.freeAfter < floor, since(state.lastTightRun) >= Self.tightInterval { outcome.action = .emergency; passes = [true] }
        else if dailyDue { outcome.action = .daily; passes = [false] }
        else { return outcome }

        let cache = env.loadDirCache(config: config); defer { cache?.save(to: env.dirCacheFile) }
        var i = 0
        while i < passes.count {
            let tight = passes[i]
            let (report, blocked) = execute(config, tight: tight, dryRun: false, cache: cache)
            outcome.reports.append(report); outcome.blocked = blocked
            if tight { state.lastTightRun = env.now.wholeSeconds } else {
                state.lastDailyRun = env.now.wholeSeconds
                if env.freeBytes() < target, since(state.lastTightRun) >= Self.tightInterval { passes.append(true) }
            }
            i += 1
        }
        record(outcome.reports, kind: outcome.action == .emergency ? "emergency" : "daily", in: &state)
        outcome.freeAfter = env.freeBytes()
        if outcome.freeAfter < floor, since(state.lastLowSpaceNotice) >= Self.noticeInterval {
            outcome.stillLow = true; state.lastLowSpaceNotice = env.now.wholeSeconds
        }
        try state.save(to: env.stateFile); return outcome
    }

    /// 单次清理。mode 为 scheduled 且未确认时仅扫描统计。
    public func run(mode: RunMode, dryRun: Bool = false, tight: Bool = false) throws -> RunOutcome {
        let config = try Config.load(from: env.configFile)
        var state = SweepState.load(from: env.stateFile), outcome = RunOutcome()
        let cache = env.loadDirCache(config: config); defer { cache?.save(to: env.dirCacheFile) }
        if mode == .scheduled, !state.armed {
            let candidates = scan(config, tight: tight, cache: cache)
            outcome.blocked = candidates.filter(\.blockedByProcess)
            (outcome.pendingCount, outcome.pendingBytes) = pending(candidates)
            return outcome
        }
        let (report, blocked) = execute(config, tight: tight, dryRun: dryRun, cache: cache)
        outcome.report = report; outcome.blocked = blocked
        if !dryRun { record([report], kind: mode == .manual ? "manual" : "daily", in: &state); try state.save(to: env.stateFile) }
        return outcome
    }

    private func lastDailyBoundary(hour: Int) -> Date {
        let cal = Calendar.current
        let today = cal.date(bySettingHour: min(max(hour, 0), 23), minute: 0, second: 0, of: env.now) ?? env.now
        return today <= env.now ? today : cal.date(byAdding: .day, value: -1, to: today) ?? today
    }

    private func record(_ reports: [RunReport], kind: String, in state: inout SweepState) {
        let freed = reports.reduce(Int64(0)) { $0 + $1.freedBytes }
        state.lastRun = env.now.wholeSeconds; state.lastFreedBytes = freed
        state.lastDeletedCount = reports.reduce(0) { $0 + $1.deleted.count }
        state.lastErrorCount = reports.reduce(0) { $0 + $1.errors.count }; state.totalFreedBytes += freed
        state.append(RunRecord(date: env.now.wholeSeconds, kind: kind, deletedCount: state.lastDeletedCount,
                               freedBytes: freed, errorCount: state.lastErrorCount))
    }
}
