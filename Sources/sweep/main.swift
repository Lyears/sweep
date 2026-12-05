import Foundation
import SweepCore

let usage = """
sweep — 定时清理构建缓存、依赖、应用缓存和 agent 对话

  sweep scan [--all] [--tight] [--rule <规则>] [--timing]  只扫描，列出会清理什么（不删除）
  sweep run [--dry-run] [--tight] | --scheduled            立即清理或定时任务入口
  sweep keep <标签> | unkeep <标签|标记串> | pins           标记 / 取消 / 列出保留对话
  sweep status | refs | storage [--refresh]                查看状态 / 外部引用 / 整盘占用
  sweep arm | disarm                                       开启 / 关闭自动清理
  sweep procs [--all] [--end] | on | off                   查看、结束或开关闲置进程清理
"""

let args = Array(CommandLine.arguments.dropFirst()), env = Env.live(), pins = PinStore(file: env.pinsFile)
func has(_ flag: String) -> Bool { args.contains(flag) }
func fail(_ msg: String) -> Never { FileHandle.standardError.write(Data((msg + "\n").utf8)); exit(1) }
func stamp(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f.string(from: d) }

func parseRules() -> Set<RuleID>? {
    let valid = RuleID.allCases.map(\.rawValue).joined(separator: ", ")
    var out: Set<RuleID> = [], i = 1
    while i < args.count {
        guard args[i] == "--rule" else { i += 1; continue }
        guard i + 1 < args.count else { fail("用法：--rule <规则名>，可选：\(valid)") }
        guard let id = RuleID(rawValue: args[i + 1]) else { fail("未知规则「\(args[i + 1])」。可选：\(valid)") }
        out.insert(id); i += 2
    }
    return out.isEmpty ? nil : out
}

func scan() throws {
    let config = try Config.load(from: env.configFile), tight = has("--tight"), filter = parseRules()
    let cache = env.loadDirCache(config: config); defer { cache?.save(to: env.dirCacheFile) }
    let scanner = Scanner(config: config, env: env, pins: pins, tight: tight, includeDisabled: true, cache: cache)
    if has("--timing") {
        for rule in filter.map({ s in RuleID.allCases.filter(s.contains) }) ?? RuleID.allCases {
            let t0 = Date(), count = scanner.scan(rules: [rule]).count
            print(String(format: "%6.1fs  %@（%d 项）", Date().timeIntervalSince(t0), rule.title, count))
        }
        return
    }
    let candidates = filter.map { scanner.scan(rules: $0) } ?? scanner.scan()
    if !tight && filter == nil {
        try? ScanSummary.make(from: candidates, date: env.now).save(to: env.scanFile)
        try? ReportText.scan(candidates, limitPerRule: nil, disabled: config.disabledRules).write(to: env.previewFile, atomically: true, encoding: .utf8)
    }
    print(ReportText.scan(candidates, limitPerRule: has("--all") ? nil : 15, disabled: config.disabledRules))
}

func run() throws {
    if has("--scheduled") { return try scheduledTick() }
    let outcome = try Runner(env: env).run(mode: .manual, dryRun: has("--dry-run"), tight: has("--tight"))
    if let r = outcome.report {
        print("\(r.dryRun ? "将清理" : "已清理") \(r.deleted.count) 项，\(Format.bytes(r.freedBytes))。可用空间 \(Format.bytes(env.freeBytes()))。")
        r.errors.forEach { print("  失败：\($0)") }
    }
    outcome.blocked.forEach { print("  暂未清理：\($0.url.path)（\(Format.bytes($0.bytes))，\($0.reason)）") }
}

func scheduledTick() throws {
    let outcome: TickOutcome
    do { outcome = try Runner(env: env).tick() } catch {
        let marker = env.supportDir.appendingPathComponent(".config-error-notified")
        let last = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
        if last.map({ env.now.timeIntervalSince($0) > 24 * 3600 }) ?? true {
            try? Data().write(to: marker); Notifier.post(title: "Sweep 清理失败", body: "配置文件无法读取，清理已暂停，没有删除任何东西。")
        }
        throw error
    }
    if let p = outcome.processes, !p.ended.isEmpty || !p.failed.isEmpty {
        let freed = Format.bytes(p.freedBytes)
        print("\(stamp(env.now)) 结束闲置进程：\(ProcessText.summary(p.ended))，释放约 \(freed) 内存\(p.failed.isEmpty ? "" : "，\(p.failed.count) 组没能结束")")
        if p.freedBytes >= 500_000_000 { Notifier.post(title: "Sweep 结束了闲置进程", body: "\(ProcessText.summary(p.ended))，释放约 \(freed) 内存。明细见日志。") }
    }
    let free = Format.bytes(outcome.freeAfter)
    switch outcome.action {
    case .none: return
    case .pendingConfirmation:
        print("\(stamp(env.now)) 等待确认：有 \(outcome.pendingCount) 项、\(Format.bytes(outcome.pendingBytes)) 可清理")
        if outcome.pendingBytes >= Int64(Format.gigabyte) {
            Notifier.post(title: "Sweep 等待确认", body: "有 \(Format.bytes(outcome.pendingBytes)) 可以清理。在菜单栏的 Sweep 里查看清单并确认后，才会开始自动清理。")
        }
    case .daily, .emergency:
        let emergency = outcome.action == .emergency, deleted = outcome.reports.reduce(0) { $0 + $1.deleted.count }
        let freed = outcome.reports.reduce(Int64(0)) { $0 + $1.freedBytes }, errors = outcome.reports.flatMap(\.errors)
        print("\(stamp(env.now)) \(emergency ? "空间不足，立即清理" : "每日清理")：\(deleted) 项，回收 \(Format.bytes(freed))，可用 \(free)")
        errors.forEach { print("  失败：\($0)") }
        if emergency || freed >= 100_000_000 || !errors.isEmpty {
            Notifier.post(title: emergency ? "Sweep：空间不足，已立即清理" : "Sweep 清理完成",
                          body: "清理 \(deleted) 项，回收 \(Format.bytes(freed))\(errors.isEmpty ? "" : "，\(errors.count) 项失败，详见日志")。可用空间 \(free)。")
        }
        if outcome.stillLow { Notifier.post(title: "Sweep：空间仍然不足", body: "清理后可用空间只有 \(free)，仍低于警戒线。能自动清的已经清完，剩下的需要手动处理。") }
        if !emergency {
            for item in outcome.blocked {
                Notifier.post(title: "Sweep：缓存过大但正在使用", body: "\(item.url.deletingLastPathComponent().lastPathComponent) 的 \(item.url.lastPathComponent) 已有 \(Format.bytes(item.bytes))，相关进程停掉后会自动清理。")
            }
        }
    }
}

func keep() throws {
    let raw = args.dropFirst().filter { !$0.hasPrefix("--") }.joined(separator: " "), v = ProcessInfo.processInfo.environment
    let agent: String? = (v["CLAUDE_CODE_SESSION_ID"] != nil || v["CLAUDECODE"] != nil) ? "claude"
        : (v["ANTIGRAVITY_CONVERSATION_ID"] != nil || v["ANTIGRAVITY_AGENT"] != nil) ? "antigravity"
        : v.keys.contains(where: { $0.hasPrefix("CODEX_") }) ? "codex" : nil
    let pin = try pins.add(label: raw.isEmpty ? "未命名 \(stamp(env.now))" : raw, sessionID: v["CLAUDE_CODE_SESSION_ID"] ?? v["ANTIGRAVITY_CONVERSATION_ID"],
                           agent: agent, cwd: FileManager.default.currentDirectoryPath, now: env.now)
    print("已标记「\(pin.label)」，这个对话不会被 Sweep 自动清理。\n标记串：\(pin.token)\n取消标记：sweep unkeep \"\(pin.label)\"")
}

func unkeep() throws {
    guard args.count >= 2 else { fail("用法：sweep unkeep <标签|标记串>") }
    let removed = try pins.remove(matching: args.dropFirst().joined(separator: " "))
    guard !removed.isEmpty else { fail("没有找到匹配的标记。用 sweep pins 查看全部。") }
    removed.forEach { print("已取消标记「\($0.label)」") }
}

func listPins() throws {
    let all = try pins.all(); guard !all.isEmpty else { return print("还没有标记任何对话。") }
    all.forEach { print("\(stamp($0.createdAt))  \($0.agent ?? "-")  \($0.label)" + ($0.cwd.map { "\n    目录：\($0)" } ?? "") + "\n    \($0.token)") }
}

func status() {
    let s = SweepState.load(from: env.stateFile), c = try? Config.load(from: env.configFile), d = Disk.usage(at: env.home)
    print("自动清理：\(s.armed ? "已开启" : "未开启（等待首次确认）")")
    if let c { print("闲置进程：\(c.processes.enabled ? "已开启" : "未开启（sweep procs on 开启）")") }
    print(s.lastRun.map { "上次清理：\(stamp($0))，\(s.lastDeletedCount) 项，回收 \(Format.bytes(s.lastFreedBytes))\(s.lastErrorCount > 0 ? "，\(s.lastErrorCount) 项失败" : "")" } ?? "上次清理：还没有运行过")
    print("累计回收：\(Format.bytes(s.totalFreedBytes))\n可用空间：\(Format.bytes(d.free)) / \(Format.bytes(d.total))\n已标记对话：\((try? pins.all().count) ?? 0) 个")
}

func storage() throws {
    let config = try Config.load(from: env.configFile)
    guard let volumes = VolumeUsage.current() else { fail("读不到磁盘卷的信息") }
    let cache = env.loadDirCache(config: config, extraRoots: StorageReport.defaultApplications + StorageReport.defaultSystemPaths + StorageReport.defaultTempDirs)
    if has("--refresh") { cache?.clear() }
    defer { cache?.save(to: env.dirCacheFile) }
    let candidates = Scanner(config: config, env: env, pins: pins, includeDisabled: true, cache: cache).scan()
    let report = StorageReport.build(env: env, candidates: candidates, volumes: volumes, cache: cache, config: config)
    try? report.save(to: env.storageFile)
    print("已用 \(Format.bytes(report.used)) / 总 \(Format.bytes(report.total))\n")
    for area in report.areas.sorted(by: { $0.bytes > $1.bytes }) {
        let clean = area.cleanable > 0 ? "，其中 Sweep 可清 \(Format.bytes(area.cleanable))" : ""
        print("\(Format.bytes(area.bytes).padding(toLength: 9, withPad: " ", startingAt: 0)) \(area.title)\(clean)\n          \(area.note)")
        for item in area.largest.prefix(3) where item.bytes >= 1_000_000_000 {
            print("          · \(Format.bytes(item.bytes))  \(item.path.replacingOccurrences(of: env.home.path, with: "~"))")
        }
    }
}

func processes() throws {
    var config = try Config.load(from: env.configFile)
    if let t = args.dropFirst().first, t == "on" || t == "off" {
        config.processes.enabled = t == "on"; try config.save(to: env.configFile)
        return print(t == "on" ? "已开启：定时任务每 10 分钟观察一次，结束闲置够久的 agent 进程。闲置时长从现在开始算。" : "已关闭自动结束闲置进程。")
    }
    let end = has("--end"), result = ProcessReaper(env: env).run(config.processes, end: end)
    if let err = result.error { fail(err) }
    print("自动结束闲置进程：\(config.processes.enabled ? "已开启" : "未开启（sweep procs on 开启）")\n")
    print(ProcessText.list(result, home: env.home.path, limitPerRule: has("--all") ? nil : 15))
    if end {
        print("已结束 \(result.ended.count) 组，释放约 \(Format.bytes(result.freedBytes)) 内存。")
        result.failed.forEach { print("  没能结束：pid \($0.root.pid) \($0.root.name)") }
    }
}

func setArmed(_ armed: Bool) throws {
    var s = SweepState.load(from: env.stateFile); s.armed = armed; try s.save(to: env.stateFile)
    print(armed ? "已开启自动清理。" : "已关闭自动清理，定时任务将只扫描不删除。")
}

do {
    switch args.first {
    case "scan": try scan(); case "run": try run(); case "keep": try keep(); case "unkeep": try unkeep()
    case "pins": try listPins(); case "status": status(); case "storage": try storage()
    case "refs":
        let refs = ExternalReferences.scan(env: env, config: (try? Config.load(from: env.configFile)) ?? Config())
        if refs.isEmpty { print("没有发现指向项目目录的外部引用。") } else { refs.forEach { print($0) } }
    case "procs", "processes": try processes(); case "arm": try setArmed(true); case "disarm": try setArmed(false)
    default: print(usage)
    }
} catch { fail("出错：\(error.localizedDescription)") }
