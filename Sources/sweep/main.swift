import Foundation
import SweepCore

let usage = """
sweep — 定时清理构建缓存、依赖、应用缓存和 agent 对话

  sweep scan [--all] [--tight] [--rule <规则>]  只扫描，列出会清理什么（不删除）
  sweep run [--dry-run] [--tight] 立即清理；--tight 按空间不足时的收紧规则
  sweep run --scheduled           定时任务入口，自行判断是否该清理
  sweep keep <标签>               标记当前 agent 对话，不被清理
  sweep unkeep <标签|标记串>      取消标记
  sweep pins                      列出已标记的对话
  sweep status                    查看状态
  sweep refs                      列出被全局命令、技能、定时任务引用的项目路径
  sweep storage                   整块硬盘的占用，以及每块能不能删（需要几分钟）
  sweep arm | disarm              开启 / 关闭自动清理
  sweep procs [--all]             列出 agent 留下的进程，以及会不会被结束
  sweep procs --end               立即结束已经闲置够久的进程
  sweep procs on | off            开启 / 关闭自动结束闲置进程
"""

let args = Array(CommandLine.arguments.dropFirst())
let env = Env.live()
let pins = PinStore(file: env.pinsFile)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func stamp(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: date)
}

func parseRules(from args: [String]) -> Set<RuleID>? {
    var selected: Set<RuleID> = []
    var i = 1
    while i < args.count {
        if args[i] == "--rule" {
            guard i + 1 < args.count else { fail("用法：--rule <规则名>，可选：\(RuleID.allCases.map(\.rawValue).joined(separator: ", "))") }
            guard let id = RuleID(rawValue: args[i + 1]) else {
                fail("未知规则「\(args[i + 1])」。可选：\(RuleID.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            selected.insert(id)
            i += 2
        } else {
            i += 1
        }
    }
    return selected.isEmpty ? nil : selected
}

func scan() throws {
    let config = try Config.load(from: env.configFile)
    let tight = args.contains("--tight")
    let filterRules = parseRules(from: args)
    // 关着的规则也量出来（只展示，不会清理），这样菜单栏面板每一行都有真实数据
    let scanner = Scanner(config: config, env: env, pins: pins, tight: tight, includeDisabled: true)
    if args.contains("--timing") {
        let targets = filterRules.map { set in RuleID.allCases.filter { set.contains($0) } } ?? RuleID.allCases
        for rule in targets {
            let start = Date()
            let count = scanner.scan(rules: [rule]).count
            print(String(format: "%6.1fs  %@（%d 项）", Date().timeIntervalSince(start), rule.title, count))
        }
        return
    }
    let candidates = filterRules.map { scanner.scan(rules: $0) } ?? scanner.scan()
    // 存一份摘要和完整清单，菜单栏 app 会直接读取（收紧模式或单规则过滤不覆盖全量缓存）
    if !tight && filterRules == nil {
        try? ScanSummary.make(from: candidates, date: env.now).save(to: env.scanFile)
        try? ReportText.scan(candidates, limitPerRule: nil, disabled: config.disabledRules)
            .write(to: env.previewFile, atomically: true, encoding: .utf8)
    }
    print(ReportText.scan(candidates, limitPerRule: args.contains("--all") ? nil : 15, disabled: config.disabledRules))
}

func run() throws {
    if args.contains("--scheduled") { return try scheduledTick() }

    let outcome = try Runner(env: env).run(mode: .manual, dryRun: args.contains("--dry-run"), tight: args.contains("--tight"))
    if let report = outcome.report {
        let verb = report.dryRun ? "将清理" : "已清理"
        print("\(verb) \(report.deleted.count) 项，\(Format.bytes(report.freedBytes))。可用空间 \(Format.bytes(env.freeBytes()))。")
        for error in report.errors { print("  失败：\(error)") }
    }
    for item in outcome.blocked {
        print("  暂未清理：\(item.url.path)（\(Format.bytes(item.bytes))，\(item.reason)）")
    }
}

/// 定时任务每隔几分钟调用一次。绝大多数时候什么都不做，此时也不输出，免得日志空转。
func scheduledTick() throws {
    let outcome: TickOutcome
    do {
        outcome = try Runner(env: env).tick()
    } catch {
        // 配置坏掉时每次都会失败，提醒一天一次就够了
        let marker = env.supportDir.appendingPathComponent(".config-error-notified")
        let last = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
        if last.map({ env.now.timeIntervalSince($0) > 24 * 3600 }) ?? true {
            try? Data().write(to: marker)
            Notifier.post(title: "Sweep 清理失败", body: "配置文件无法读取，清理已暂停，没有删除任何东西。")
        }
        throw error
    }

    if let processes = outcome.processes, !processes.ended.isEmpty || !processes.failed.isEmpty {
        let freed = Format.bytes(processes.freedBytes)
        print("\(stamp(env.now)) 结束闲置进程：\(ProcessText.summary(processes.ended))，释放约 \(freed) 内存"
              + (processes.failed.isEmpty ? "" : "，\(processes.failed.count) 组没能结束"))
        if processes.freedBytes >= 500_000_000 {
            Notifier.post(title: "Sweep 结束了闲置进程",
                          body: "\(ProcessText.summary(processes.ended))，释放约 \(freed) 内存。明细见日志。")
        }
    }

    let free = Format.bytes(outcome.freeAfter)
    switch outcome.action {
    case .none:
        return
    case .pendingConfirmation:
        print("\(stamp(env.now)) 等待确认：有 \(outcome.pendingCount) 项、\(Format.bytes(outcome.pendingBytes)) 可清理")
        // 只有值得一清的时候才打扰
        if outcome.pendingBytes >= Int64(Format.gigabyte) {
            Notifier.post(title: "Sweep 等待确认",
                          body: "有 \(Format.bytes(outcome.pendingBytes)) 可以清理。在菜单栏的 Sweep 里查看清单并确认后，才会开始自动清理。")
        }
    case .daily, .emergency:
        let emergency = outcome.action == .emergency
        let deleted = outcome.reports.reduce(0) { $0 + $1.deleted.count }
        let freed = outcome.reports.reduce(Int64(0)) { $0 + $1.freedBytes }
        let errors = outcome.reports.flatMap(\.errors)
        print("\(stamp(env.now)) \(emergency ? "空间不足，立即清理" : "每日清理")：\(deleted) 项，回收 \(Format.bytes(freed))，可用 \(free)")
        for error in errors { print("  失败：\(error)") }

        if emergency || freed >= 100_000_000 || !errors.isEmpty {
            let failed = errors.isEmpty ? "" : "，\(errors.count) 项失败，详见日志"
            Notifier.post(title: emergency ? "Sweep：空间不足，已立即清理" : "Sweep 清理完成",
                          body: "清理 \(deleted) 项，回收 \(Format.bytes(freed))\(failed)。可用空间 \(free)。")
        }
        if outcome.stillLow {
            Notifier.post(title: "Sweep：空间仍然不足",
                          body: "清理后可用空间只有 \(free)，仍低于警戒线。能自动清的已经清完，剩下的需要手动处理。")
        }
        // 「正在使用」的提醒只在每日清理时发，紧急清理可能一小时一次，太吵
        if !emergency {
            for item in outcome.blocked {
                let project = item.url.deletingLastPathComponent().lastPathComponent
                Notifier.post(title: "Sweep：缓存过大但正在使用",
                              body: "\(project) 的 \(item.url.lastPathComponent) 已有 \(Format.bytes(item.bytes))，相关进程停掉后会自动清理。")
            }
        }
    }
}

func keep() throws {
    var label = args.dropFirst().filter { !$0.hasPrefix("--") }.joined(separator: " ")
    if label.isEmpty { label = "未命名 \(stamp(env.now))" }

    let vars = ProcessInfo.processInfo.environment
    let sessionID = vars["CLAUDE_CODE_SESSION_ID"] ?? vars["ANTIGRAVITY_CONVERSATION_ID"]
    let agent: String?
    if vars["CLAUDE_CODE_SESSION_ID"] != nil || vars["CLAUDECODE"] != nil {
        agent = "claude"
    } else if vars["ANTIGRAVITY_CONVERSATION_ID"] != nil || vars["ANTIGRAVITY_AGENT"] != nil {
        agent = "antigravity"
    } else if vars.keys.contains(where: { $0.hasPrefix("CODEX_") }) {
        agent = "codex"
    } else {
        agent = nil
    }

    let pin = try pins.add(label: label, sessionID: sessionID, agent: agent,
                           cwd: FileManager.default.currentDirectoryPath, now: env.now)
    // 标记串必须出现在输出里：它会被记入会话文件，清理时靠它认出这个对话
    print("已标记「\(pin.label)」，这个对话不会被 Sweep 自动清理。")
    print("标记串：\(pin.token)")
    print("取消标记：sweep unkeep \"\(pin.label)\"")
}

func unkeep() throws {
    guard args.count >= 2 else { fail("用法：sweep unkeep <标签|标记串>") }
    let removed = try pins.remove(matching: args.dropFirst().joined(separator: " "))
    guard !removed.isEmpty else { fail("没有找到匹配的标记。用 sweep pins 查看全部。") }
    for pin in removed { print("已取消标记「\(pin.label)」") }
}

func listPins() throws {
    let all = try pins.all()
    guard !all.isEmpty else { return print("还没有标记任何对话。") }
    for pin in all {
        print("\(stamp(pin.createdAt))  \(pin.agent ?? "-")  \(pin.label)")
        if let cwd = pin.cwd { print("    目录：\(cwd)") }
        print("    \(pin.token)")
    }
}

func status() throws {
    let state = SweepState.load(from: env.stateFile)
    let config = try? Config.load(from: env.configFile)
    let disk = Disk.usage(at: env.home)
    print("自动清理：\(state.armed ? "已开启" : "未开启（等待首次确认）")")
    if let config {
        print("闲置进程：\(config.processes.enabled ? "已开启" : "未开启（sweep procs on 开启）")")
    }
    if let last = state.lastRun {
        print("上次清理：\(stamp(last))，\(state.lastDeletedCount) 项，回收 \(Format.bytes(state.lastFreedBytes))"
              + (state.lastErrorCount > 0 ? "，\(state.lastErrorCount) 项失败" : ""))
    } else {
        print("上次清理：还没有运行过")
    }
    print("累计回收：\(Format.bytes(state.totalFreedBytes))")
    print("可用空间：\(Format.bytes(disk.free)) / \(Format.bytes(disk.total))")
    print("已标记对话：\((try? pins.all().count) ?? 0) 个")
}

/// 整块硬盘的占用，按区域列出，并说明每块能不能删。要测量整个主目录，需要几分钟。
func storage() throws {
    let config = try Config.load(from: env.configFile)
    guard let volumes = VolumeUsage.current() else { fail("读不到磁盘卷的信息") }
    let candidates = Scanner(config: config, env: env, pins: pins, includeDisabled: true).scan()
    let report = StorageReport.build(env: env, candidates: candidates, volumes: volumes)
    try? report.save(to: env.storageFile)
    print("已用 \(Format.bytes(report.used)) / 总 \(Format.bytes(report.total))\n")
    for area in report.areas.sorted(by: { $0.bytes > $1.bytes }) {
        let clean = area.cleanable > 0 ? "，其中 Sweep 可清 \(Format.bytes(area.cleanable))" : ""
        print("\(Format.bytes(area.bytes).padding(toLength: 9, withPad: " ", startingAt: 0)) \(area.title)\(clean)")
        print("          \(area.note)")
        for item in area.largest.prefix(3) where item.bytes >= 1_000_000_000 {
            print("          · \(Format.bytes(item.bytes))  \(item.path.replacingOccurrences(of: env.home.path, with: "~"))")
        }
    }
}

/// 列出项目目录之外指向项目内部的引用。被引用的项目，依赖不会被清理。
func listReferences() {
    let config = (try? Config.load(from: env.configFile)) ?? Config()
    let roots = config.projectRoots.map { env.expand($0).path.lowercased() + "/" }
    let inside = Set(env.externalReferences().filter { ref in roots.contains { ref.lowercased().hasPrefix($0) } })
    guard !inside.isEmpty else { return print("没有发现指向项目目录的外部引用。") }
    for ref in inside.sorted() { print(ref) }
}

/// agent 留下的进程。闲置时长靠定时任务连续观察得出，刚开启时所有进程都从 0 算起。
func processes() throws {
    var config = try Config.load(from: env.configFile)
    if let toggle = args.dropFirst().first, toggle == "on" || toggle == "off" {
        config.processes.enabled = toggle == "on"
        try config.save(to: env.configFile)
        return print(toggle == "on"
                     ? "已开启：定时任务每 10 分钟观察一次，结束闲置够久的 agent 进程。闲置时长从现在开始算。"
                     : "已关闭自动结束闲置进程。")
    }
    let end = args.contains("--end")
    let result = ProcessReaper(env: env).run(config.processes, end: end)
    if let error = result.error { fail(error) }
    print("自动结束闲置进程：\(config.processes.enabled ? "已开启" : "未开启（sweep procs on 开启）")\n")
    print(ProcessText.list(result, home: env.home.path, limitPerRule: args.contains("--all") ? nil : 15))
    if end {
        print("已结束 \(result.ended.count) 组，释放约 \(Format.bytes(result.freedBytes)) 内存。")
        for item in result.failed { print("  没能结束：pid \(item.root.pid) \(item.root.name)") }
    }
}

func setArmed(_ armed: Bool) throws {
    var state = SweepState.load(from: env.stateFile)
    state.armed = armed
    try state.save(to: env.stateFile)
    print(armed ? "已开启自动清理。" : "已关闭自动清理，定时任务将只扫描不删除。")
}

do {
    switch args.first {
    case "scan": try scan()
    case "run": try run()
    case "keep": try keep()
    case "unkeep": try unkeep()
    case "pins": try listPins()
    case "status": try status()
    case "refs": listReferences()
    case "storage": try storage()
    case "procs": try processes()
    case "arm": try setArmed(true)
    case "disarm": try setArmed(false)
    default: print(usage)
    }
} catch {
    fail("出错：\(error.localizedDescription)")
}
