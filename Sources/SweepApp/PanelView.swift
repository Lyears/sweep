import SweepCore
import SwiftUI

struct PanelView: View {
    typealias Section = PanelSection
    @EnvironmentObject private var model: AppModel

    private static let rules: [RuleID] = [.buildCaches, .dependencies, .workCopies, .packageCaches, .appCaches, .agentTemp,
                                          .conversations, .claudeConversations, .antigravityConversations, .artifacts, .recordings, .bigItems]
    private static let areaColors: [String: Color] = [
        "projects": .blue, "agentData": .purple, "caches": .orange, "appSupport": .teal, "containers": .cyan,
        "libraryOther": .mint, "personal": .green, "applications": .indigo, "temp": .yellow, "system": .gray, "protected": .brown,
    ]
    private static let relFormatter: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "zh_CN"); return f }()
    private static let scanDateFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M 月 d 日 HH:mm"; return f }()

    var body: some View {
        ScrollView {
            col(10) {
                header; Divider(); scanTotals
                col(5) { ForEach(Self.rules, id: \.self) { ruleRow($0) } }
                notices; Divider()
                disclosure("完整占用", section: .storage) { storageList }
                disclosure("已标记的对话", count: model.pins.count, section: .pins) { pinList }
                disclosure("清理记录", count: model.state.history.count, section: .history) { historyList }
                disclosure("设置", section: .settings) { settings }
                Divider(); footer
            }.padding(14)
        }
        .frame(width: 420).frame(maxHeight: max(480, (NSScreen.main?.visibleFrame.height ?? 900) - 40)).fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { Color.clear.preference(key: PanelHeightKey.self, value: $0.size.height) })
        .onPreferenceChange(PanelHeightKey.self) { model.panelHeight = $0 }.onAppear { model.refresh() }
    }

    private var header: some View {
        let lowBytes = Int64(model.config.lowSpaceGB * Format.gigabyte), targetBytes = Int64(model.config.targetFreeGB * Format.gigabyte)
        let color: Color = model.free < lowBytes ? .red : (model.free < targetBytes ? .orange : .accentColor)
        let low = Format.number(model.config.lowSpaceGB), target = Format.number(model.config.targetFreeGB)
        let spaceNote = model.free < lowBytes ? "已低于 \(low) GB 警戒线，会立即按收紧规则清理"
            : (model.free < targetBytes ? "低于 \(target) GB 的目标余量，每日清理会收紧规则；低于 \(low) GB 立即清理" : "目标余量 \(target) GB · 低于 \(low) GB 立即清理")
        let lastRun = model.state.lastRun.map {
            "\(Self.relFormatter.localizedString(for: $0, relativeTo: Date())) · \(model.state.lastDeletedCount) 项 · 回收 \(Format.bytes(model.state.lastFreedBytes))"
        } ?? "还没有清理过"
        let auto = model.state.armed ? String(format: "每天 %02d:00 之后一次，另每 10 分钟查空间", model.config.dailyHour) : "未开启，首次清理确认后生效"
        return col(6) {
            HStack {
                Text("Sweep").font(.headline); Spacer()
                if model.busy != .idle { ProgressView().controlSize(.small) }
                Button(model.busy == .scanning ? "扫描中…" : "重新扫描") { model.scan() }.glassButton().disabled(model.busy != .idle || model.configError != nil)
            }
            ProgressView(value: model.total > 0 ? Double(model.total - model.free) / Double(model.total) : 0).tint(color)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("可用 \(Format.bytes(model.free))").font(.title3.weight(.semibold)).monospacedDigit()
                Text("/ \(Format.bytes(model.total))").foregroundStyle(.secondary).monospacedDigit(); Spacer()
                if model.cleanable.bytes >= Int64(Format.gigabyte) { Text("清理后约 \(Format.bytes(model.free + model.cleanable.bytes))").foregroundStyle(.secondary).monospacedDigit() }
            }
            cap(spaceNote, color == .accentColor ? .secondary : color)
            infoRow("上次清理", lastRun); infoRow("自动清理", auto)
            if let error = model.configError { cap(error, .red) }
        }
    }

    @ViewBuilder private var scanTotals: some View {
        if let summary = model.summary {
            let t = summary.totals(disabled: model.config.disabledRules)
            col(5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("已扫描 \(Format.bytes(t.scanned))").font(.callout.weight(.semibold)).monospacedDigit(); Spacer()
                    cap((model.busy == .scanning ? "正在重新扫描 · 上次 " : "扫描于 ") + Self.scanDateFormatter.string(from: summary.date))
                }
                segmentedBar([(t.cleanable, .orange), (t.switchedOff, .orange.opacity(0.35)), (t.kept, .secondary.opacity(0.45))], total: t.scanned, height: 6)
                HStack(spacing: 12) {
                    legend(.orange, "可清理", t.cleanable); legend(.orange.opacity(0.35), "规则关着", t.switchedOff)
                    legend(.secondary.opacity(0.45), "保留", t.kept); Spacer(minLength: 0)
                }.font(.caption)
            }.padding(.bottom, 2)
        } else { cap("还没有扫描过，点右上角「重新扫描」查看可清理的内容。") }
    }

    @ViewBuilder private var notices: some View {
        if let text = model.setupNotice { noticeLabel(text, icon: "gearshape.2", color: .orange) }
        ForEach(model.blocked, id: \.self) { noticeLabel($0, icon: "exclamationmark.triangle", color: .orange) }
        if model.pinsError { noticeLabel("标记名单文件损坏。修复之前不会删除任何对话。", icon: "exclamationmark.triangle", color: .red) }
    }

    private func ruleRow(_ rule: RuleID) -> some View {
        let s = model.summary?[rule], on = model.isEnabled(rule), listed = on || rule == .workCopies || rule == .bigItems
        let countText = s.map {
            rule == .bigItems ? "\($0.keptCount) 项，仅展示"
                : (on ? "清 \($0.deletableCount)\($0.keptCount > 0 ? " · 留 \($0.keptCount)" : "")" : "已关闭 · 打开可清 \($0.deletableCount)")
        } ?? (model.summary == nil ? "未扫描" : (on ? "无" : "已关闭"))
        let sizeText = s.map { Format.bytes(rule == .bigItems ? $0.keptBytes : $0.deletableBytes) } ?? (model.summary == nil ? "—" : "0 B")
        return col(3) {
            HStack(spacing: 6) {
                if rule == .bigItems { Image(systemName: "eye").font(.caption).foregroundStyle(.secondary).frame(width: 16) }
                else { Toggle("", isOn: Binding(get: { on }, set: { model.setEnabled(rule, $0) })).toggleStyle(.checkbox).labelsHidden() }
                Button { model.openSection = model.openSection == .rule(rule) ? nil : .rule(rule) } label: {
                    HStack(spacing: 6) {
                        Text(rule.title).foregroundStyle(listed ? Color.primary : Color.secondary).layoutPriority(2)
                        cap(countText).lineLimit(1); Spacer(minLength: 4)
                        Text(sizeText).monospacedDigit().layoutPriority(1)
                            .foregroundStyle(on && (s?.deletableBytes ?? 0) > 0 ? Color.primary : Color.secondary)
                            .strikethrough(!on && rule != .bigItems && (s?.deletableBytes ?? 0) > 0, color: .secondary)
                        Image(systemName: model.openSection == .rule(rule) ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.tertiary).frame(width: 10)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.font(.callout)
            if model.openSection == .rule(rule) { ruleDetail(rule, s).padding(.leading, 22).padding(.bottom, 4) }
        }
    }

    private func ruleDetail(_ rule: RuleID, _ summary: RuleSummary?) -> some View {
        col(4) {
            noteText(rule.detail(model.config))
            if let summary {
                ForEach(summary.groups, id: \.self) { g in
                    HStack(spacing: 6) {
                        Text(g.deletable ? "清" : "留").font(.caption2.weight(.semibold)).foregroundStyle(g.deletable ? Color.orange : Color.secondary).frame(width: 14)
                        Text(g.label).lineLimit(1).truncationMode(.tail); Spacer(minLength: 4)
                        Text("\(g.count) 项").foregroundStyle(.secondary).monospacedDigit(); bytesCol(g.bytes, width: 62)
                    }.font(.caption)
                }
                if !summary.top.isEmpty {
                    Text("其中最大的").font(.caption2).foregroundStyle(.tertiary).padding(.top, 2)
                    ForEach(summary.top.prefix(5), id: \.path) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            bytesCol(item.bytes, width: 58)
                            Text(shortPath(item.path)).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            Text(item.reason).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).frame(width: 92, alignment: .trailing)
                        }.font(.caption)
                    }
                    if summary.deletableCount > 5 { Text("… 共 \(summary.deletableCount) 项，点下方「清单」看全部").font(.caption).foregroundStyle(.tertiary) }
                }
            }
        }
    }

    private func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"
        var t = path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
        if t.hasPrefix("Projects/") { t = String(t.dropFirst("Projects/".count)) }
        let p = t.split(separator: "/"); return p.count > 4 ? "\(p[0])/…/\(p.suffix(2).joined(separator: "/"))" : t
    }

    private var storageList: some View {
        col(7) {
            if let s = model.storage {
                let areas = s.areas.sorted { $0.bytes > $1.bytes }
                HStack {
                    Text("已用 \(Format.bytes(s.used)) / \(Format.bytes(s.total))").monospacedDigit(); Spacer()
                    cap(model.measuringStorage ? "正在重新测量…" : "测量于 \(s.date.formatted(date: .omitted, time: .shortened))")
                    Button("刷新") { model.refreshStorage() }.controlSize(.small).glassButton().disabled(model.measuringStorage || model.busy != .idle)
                }
                segmentedBar(areas.map { ($0.bytes, Self.areaColors[$0.id, default: .secondary]) }, total: s.used, height: 8)
                ForEach(areas, id: \.id) { a in
                    col(2) {
                        HStack(spacing: 6) {
                            Circle().fill(Self.areaColors[a.id, default: .secondary]).frame(width: 7, height: 7); Text(a.title); Spacer()
                            if a.cleanable > 0 { cap("可清 \(Format.bytes(a.cleanable))", .orange).monospacedDigit() }
                            bytesCol(a.bytes, width: 66)
                        }; noteText(a.note).padding(.leading, 13)
                    }
                }
                Text("「可清」包括关着的规则打开后能清的部分。").font(.caption2).foregroundStyle(.tertiary)
            } else {
                cap(model.measuringStorage ? "正在测量整块硬盘，需要几分钟…" : "还没有测量过。")
                if !model.measuringStorage { Button("开始测量") { model.refreshStorage() }.controlSize(.small).glassButton() }
            }
        }
    }

    private var pinList: some View {
        col(6) {
            noteText("这里是用 sweep keep 标记的对话。你在 Codex 里 pin 的、或在 Antigravity 里置顶/标星的对话也会自动保留。")
            ForEach(model.pins, id: \.token) { pin in
                HStack { col(1) { Text(pin.label).lineLimit(1); cap("\(pin.agent ?? "agent") · \(pin.createdAt.formatted(date: .numeric, time: .shortened))") }; Spacer(); Button("取消标记") { model.unpin(pin) }.controlSize(.small) }
            }
        }
    }

    private var historyList: some View {
        let recent = Array(model.state.history.suffix(6).reversed().enumerated())
        return col(4) {
            if recent.isEmpty { cap("还没有通过 Sweep 清理过。") }
            ForEach(recent, id: \.offset) { _, r in
                HStack(spacing: 6) {
                    Text(r.date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())).monospacedDigit()
                    Text(r.kind == "manual" ? "手动" : (r.kind == "emergency" ? "空间不足" : "每日")).foregroundStyle(.secondary); Spacer()
                    Text("\(r.deletedCount) 项 · \(Format.bytes(r.freedBytes))" + (r.errorCount > 0 ? " · \(r.errorCount) 项失败" : "")).monospacedDigit()
                }.font(.caption)
            }
            cap("累计回收 \(Format.bytes(model.state.totalFreedBytes))")
        }
    }

    private var settings: some View {
        let c = model.config, p = c.processes
        return col(6) {
            stepper("缓存闲置 \(Format.number(c.idleDays)) 天后清理", \.idleDays, in: 1...30)
            stepper("对话闲置 \(Format.number(c.conversations.idleDays)) 天后删除", \.conversations.idleDays, \.claudeConversations.idleDays, \.antigravityConversations.idleDays, in: 3...90)
            stepper("项目或工作树闲置 \(Format.number(c.dependencies.idleDays)) 天后清理", \.dependencies.idleDays, \.workCopies.idleDays, in: 3...90)
            stepper("单个构建缓存上限 \(Format.number(c.buildCaches.sizeCapGB)) GB", \.buildCaches.sizeCapGB, in: 1...100)
            stepper("包缓存合计上限 \(Format.number(c.packageCaches.totalCapGB)) GB", \.packageCaches.totalCapGB, in: 5...200, step: 5)
            stepper("可用空间低于 \(Format.number(c.lowSpaceGB)) GB 时立即清理", \.lowSpaceGB, in: 0...500, step: 10)
            stepper("每日清理的目标余量 \(Format.number(c.targetFreeGB)) GB", \.targetFreeGB, in: 0...800, step: 50)
            Toggle("保留 AI 工具的缓存", isOn: configBinding(\.appCaches.keepAITools))
            Toggle("自动清理", isOn: Binding(get: { model.state.armed }, set: { model.setArmed($0) }))
            Toggle("自动结束 agent 留下的闲置进程", isOn: configBinding(\.processes.enabled))
            if p.enabled {
                col(4) {
                    Toggle("孤儿残留进程（闲置 \(Format.number(p.orphanIdleHours)) 小时）", isOn: configBinding(\.processes.orphans))
                    Toggle("Codex 积压的工具进程（闲置 \(Format.number(p.codexToolIdleHours)) 小时）", isOn: configBinding(\.processes.codexTools))
                    Toggle("agent 遗留的 dev server 和构建（闲置 \(Format.number(p.devServerIdleHours)) 小时）", isOn: configBinding(\.processes.devServers))
                    Toggle("闲置的 agent 终端会话（仅内存吃紧时）", isOn: configBinding(\.processes.idleSessions))
                    stepper(p.devServerMemoryCapGB > 0 ? "dev server 超过 \(Format.number(p.devServerMemoryCapGB)) GB 即使在用也结束" : "dev server 内存上限：不限", \.processes.devServerMemoryCapGB, in: 0...32)
                }.padding(.leading, 16)
            }
            Toggle("开机时启动", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
        }
    }

    @ViewBuilder private var footer: some View {
        if model.confirming {
            let total = model.cleanable
            col(8) {
                Text("将清理 \(total.count) 项，共 \(Format.bytes(total.bytes))。删除后无法恢复。" + (model.state.armed ? "" : "确认后同时开启自动清理。")).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack { Button("查看清单") { model.openPreview() }.glassButton(); Spacer(); Button("取消") { model.confirming = false }.glassButton(); Button("确认清理") { model.confirmClean() }.glassButton(prominent: true).disabled(total.count == 0) }
            }
        } else {
            col(8) {
                if let msg = model.message { noteText(msg) }
                HStack {
                    Button(model.busy == .cleaning ? "清理中…" : "立即清理") { model.requestClean() }.glassButton(prominent: true).disabled(model.busy != .idle || model.configError != nil)
                    Button("清单") { model.openPreview() }.glassButton().disabled(model.busy != .idle)
                    Button("日志") { model.openLog() }.glassButton(); Spacer(); Button("退出") { NSApplication.shared.terminate(nil) }.glassButton()
                }
            }
        }
    }

    private func col<C: View>(_ s: CGFloat, @ViewBuilder _ c: () -> C) -> some View { VStack(alignment: .leading, spacing: s, content: c) }
    private func cap(_ t: String, _ color: Color = .secondary) -> some View { Text(t).font(.caption).foregroundStyle(color) }
    private func noteText(_ t: String) -> some View { cap(t).fixedSize(horizontal: false, vertical: true) }
    private func infoRow(_ t: String, _ v: String) -> some View { HStack { Text(t).foregroundStyle(.secondary); Spacer(); Text(v).monospacedDigit() }.font(.callout) }
    private func bytesCol(_ b: Int64, width: CGFloat) -> some View { Text(Format.bytes(b)).monospacedDigit().frame(width: width, alignment: .trailing) }
    private func noticeLabel(_ t: String, icon: String, color: Color) -> some View { Label(t, systemImage: icon).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
    private func legend(_ c: Color, _ t: String, _ b: Int64) -> some View { HStack(spacing: 4) { Circle().fill(c).frame(width: 7, height: 7); Text(t).foregroundStyle(.secondary); Text(Format.bytes(b)).monospacedDigit() } }
    private func segmentedBar(_ parts: [(Int64, Color)], total: Int64, height: CGFloat) -> some View {
        GeometryReader { p in HStack(spacing: 1) { ForEach(Array(parts.enumerated()), id: \.offset) { _, x in x.1.frame(width: total > 0 ? max(x.0 > 0 ? 2 : 0, p.size.width * CGFloat(x.0) / CGFloat(total)) : 0) } } }.frame(height: height).clipShape(Capsule())
    }
    @ViewBuilder private func disclosure<C: View>(_ t: String, count: Int? = nil, section: Section, @ViewBuilder content: () -> C) -> some View {
        Button { model.openSection = model.openSection == section ? nil : section } label: {
            HStack { Image(systemName: model.openSection == section ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.secondary).frame(width: 10); Text(t); if let count { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }; Spacer() }.font(.callout).contentShape(Rectangle())
        }.buttonStyle(.plain)
        if model.openSection == section { content().font(.callout).padding(.leading, 16).frame(maxWidth: .infinity, alignment: .leading) }
    }
    private func stepper(_ t: String, _ kps: WritableKeyPath<Config, Double>..., in r: ClosedRange<Double>, step: Double = 1) -> some View { Stepper(t, value: configBinding(kps), in: r, step: step) }
    private func configBinding<V>(_ kp: WritableKeyPath<Config, V>) -> Binding<V> { configBinding([kp]) }
    private func configBinding<V>(_ kps: [WritableKeyPath<Config, V>]) -> Binding<V> { Binding(get: { model.config[keyPath: kps[0]] }, set: { v in for kp in kps { model.config[keyPath: kp] = v }; model.saveConfig() }) }
}

struct PanelHeightKey: PreferenceKey { static var defaultValue: CGFloat = 0; static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) } }

extension View {
    /// macOS 26 起用液态玻璃样式的按钮，更早的系统退回普通的带边框按钮。
    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) { if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) } }
        else { if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) } }
    }
}
