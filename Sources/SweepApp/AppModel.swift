import AppKit
import ServiceManagement
import SweepCore
import SwiftUI

/// 面板里可以展开的区块。同一时间只展开一个。
enum PanelSection: Hashable { case rule(RuleID), storage, pins, history, settings }

@MainActor
final class AppModel: ObservableObject {
    enum Busy { case idle, scanning, cleaning }

    @Published var free: Int64 = 0
    @Published var total: Int64 = 0
    @Published var state = SweepState()
    @Published var config = Config()
    @Published var configError: String?
    @Published var summary: ScanSummary?
    @Published var blocked: [String] = []
    @Published var pins: [Pin] = []
    @Published var pinsError = false
    @Published var busy = Busy.idle
    @Published var confirming = false
    @Published var message: String?
    @Published var launchAtLogin = false
    @Published var storage: StorageReport?
    @Published var measuringStorage = false
    @Published var setupNotice: String?
    @Published var panelHeight: CGFloat = 0
    /// 当前展开的区块（集中由 AppModel 的 @Published 管理面板展开态，避免依赖 Xcode 宏/预览扩展）。
    @Published var openSection: PanelSection?
    private var timer: Timer?
    private var cacheEpoch: Int = 0

    deinit { timer?.invalidate() }

    /// live 为 false 时不注册登录项、不启动定时器（用于离屏渲染界面截图）。
    init(live: Bool = true, initiallyOpen: PanelSection? = nil) {
        openSection = initiallyOpen
        let env = Env.live()
        summary = ScanSummary.load(from: env.scanFile)
        storage = StorageReport.load(from: env.storageFile)
        refresh()
        guard live else { return }
        if !UserDefaults.standard.bool(forKey: "didConfigureLoginItem") {
            UserDefaults.standard.set(true, forKey: "didConfigureLoginItem"); setLaunchAtLogin(true)
        }
        scanIfStale()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }

    var menuTitle: String { total > 0 ? "\(free / Int64(Format.gigabyte))G" : "Sweep" }
    /// 开着的规则合计能清多少。关着的规则虽然也量了，但不计入。
    var cleanable: (count: Int, bytes: Int64) { summary?.deletable(in: Set(RuleID.allCases).subtracting(config.disabledRules)) ?? (0, 0) }

    func refresh() {
        let env = Env.live()
        (free, total) = Disk.usage(at: env.home)
        state = SweepState.load(from: env.stateFile)
        do { config = try Config.load(from: env.configFile); configError = nil } catch { configError = "配置文件无法读取，清理已暂停。" }
        do { pins = try PinStore(file: env.pinsFile).all(); pinsError = false } catch { pinsError = true }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func scan(then completion: (() -> Void)? = nil) {
        guard busy == .idle, configError == nil else { return }
        busy = .scanning; message = nil; let cfg = config
        Task.detached(priority: .utility) {
            let env = Env.live(), cache = Self.openCache(env: env, config: cfg)
            // 关着的规则也量出来，只用于展示；真正清理时 Runner 会按开关重新扫描
            let candidates = Scanner(config: cfg, env: env, pins: PinStore(file: env.pinsFile), includeDisabled: true, cache: cache).scan()
            cache?.save(to: env.dirCacheFile)
            let summary = ScanSummary.make(from: candidates, date: env.now)
            try? summary.save(to: env.scanFile)
            try? ReportText.scan(candidates, limitPerRule: nil, disabled: cfg.disabledRules)
                .write(to: env.previewFile, atomically: true, encoding: .utf8)
            let blocked = candidates.filter(\.blockedByProcess).map {
                "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.url.lastPathComponent) 已有 \(Format.bytes($0.bytes))，相关进程停掉后会清理"
            }
            await MainActor.run {
                self.summary = summary; self.blocked = blocked; self.busy = .idle; completion?()
                self.measureStorage(with: candidates, cache: cache)
            }
        }
    }

    /// 占用超过 6 小时没测过（或用户要求刷新）时，在后台重新测量整块硬盘。
    func measureStorage(with candidates: [Candidate], force: Bool = false, cache: DirCache? = nil) {
        guard !measuringStorage else { return }
        if !force, let storage, Date().timeIntervalSince(storage.date) < 6 * 3600 { return }
        measuringStorage = true; let cfg = config, epoch = cacheEpoch
        Task.detached(priority: .utility) {
            let env = Env.live(), dirCache = cache ?? Self.openCache(env: env, config: cfg)
            let report = VolumeUsage.current().map { StorageReport.build(env: env, candidates: candidates, volumes: $0, cache: dirCache, config: cfg) }
            await MainActor.run {
                if self.cacheEpoch == epoch {
                    dirCache?.save(to: env.dirCacheFile)
                    if let report { try? report.save(to: env.storageFile); self.storage = report }
                }
                self.measuringStorage = false
            }
        }
    }

    func refreshStorage() {
        guard busy == .idle else { return }
        storage = storage.map { var s = $0; s.date = .distantPast; return s }; scan()
    }
    func scanIfStale(maxAge: TimeInterval = 600) { if busy == .idle, !isSummaryFresh(maxAge) { scan() } }
    func requestClean() { if isSummaryFresh() { confirming = true } else { scan { self.confirming = true } } }

    func confirmClean() {
        guard busy == .idle else { return }
        confirming = false; busy = .cleaning; cacheEpoch += 1
        Task.detached(priority: .utility) {
            let env = Env.live(), text: String
            do {
                let r = try Runner(env: env).run(mode: .manual).report
                let failed = (r?.errors.isEmpty ?? true) ? "" : "，\(r?.errors.count ?? 0) 项失败（见日志）"
                text = "已清理 \(r?.deleted.count ?? 0) 项，回收 \(Format.bytes(r?.freedBytes ?? 0))\(failed)。"
                _ = Self.persistArmed(true, env: env, onlyIfUnarmed: true)
            } catch { text = "清理失败：\(error.localizedDescription)" }
            await MainActor.run { self.busy = .idle; self.refresh(); self.scan { self.message = text }; self.message = text }
        }
    }

    func saveConfig() { do { try config.save(to: Env.live().configFile) } catch { message = "保存设置失败：\(error.localizedDescription)" } }
    func isEnabled(_ rule: RuleID) -> Bool { config.isEnabled(rule) }
    func setEnabled(_ rule: RuleID, _ on: Bool) {
        guard let kp = Config.ruleToggles.first(where: { $0.0 == rule })?.1 else { return }
        config[keyPath: kp] = on; saveConfig()
    }
    func setArmed(_ on: Bool) { state = Self.persistArmed(on, env: Env.live()) }
    func unpin(_ pin: Pin) { _ = try? PinStore(file: Env.live().pinsFile).remove(matching: pin.token); refresh() }
    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { message = "设置开机启动失败：\(error.localizedDescription)" }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
    func openPreview() { openFile(Env.live().previewFile) { scan { NSWorkspace.shared.open(Env.live().previewFile) } } }
    func openLog() { openFile(Env.live().logFile) { message = "还没有清理记录。" } }

    private func isSummaryFresh(_ maxAge: TimeInterval = 600) -> Bool { summary.map { Date().timeIntervalSince($0.date) < maxAge } ?? false }
    private func openFile(_ url: URL, missing: () -> Void) { if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) } else { missing() } }
    private nonisolated static func openCache(env: Env, config: Config) -> DirCache? {
        env.loadDirCache(config: config, extraRoots: StorageReport.defaultApplications + StorageReport.defaultSystemPaths + StorageReport.defaultTempDirs)
    }
    private nonisolated static func persistArmed(_ on: Bool, env: Env, onlyIfUnarmed: Bool = false) -> SweepState {
        var s = SweepState.load(from: env.stateFile)
        if !onlyIfUnarmed || !s.armed { s.armed = on; try? s.save(to: env.stateFile) }
        return s
    }
}
