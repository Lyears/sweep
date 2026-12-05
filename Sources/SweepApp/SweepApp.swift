import AppKit
import Combine
import ServiceManagement
import SweepCore
import SwiftUI

@main
enum Main {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        // 调试入口：Sweep --snapshot <png 路径> [--open <规则名|storage|pins|history|settings>] [--confirming]
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshot.render(to: args[i + 1], open: section(from: args), confirming: args.contains("--confirming")); return
        }
        if args.contains("--login-status") {
            let names: [SMAppService.Status: String] = [.enabled: "enabled", .notRegistered: "notRegistered",
                                                        .requiresApproval: "requiresApproval", .notFound: "notFound"]
            print(names[SMAppService.mainApp.status] ?? "unknown"); return
        }
        let app = NSApplication.shared, delegate = AppDelegate(initiallyOpen: section(from: args), showOnLaunch: args.contains("--show-panel"))
        app.delegate = delegate; app.setActivationPolicy(.accessory); app.run()
    }

    private static func section(from args: [String]) -> PanelView.Section? {
        guard let i = args.firstIndex(of: "--open"), i + 1 < args.count else { return nil }
        let named: [String: PanelView.Section] = ["pins": .pins, "history": .history, "settings": .settings, "storage": .storage]
        return named[args[i + 1]] ?? RuleID(rawValue: args[i + 1]).map { .rule($0) }
    }
}

/// 菜单栏图标与液态玻璃无边框面板。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private final class FloatingPanel: NSPanel { override var canBecomeKey: Bool { true } }
    private static let cornerRadius: CGFloat = 26, gap: CGFloat = 6, agentPlist = "com.jacklee.sweep.daily.plist"

    private let model: AppModel
    private let showOnLaunch: Bool
    private var statusItem: NSStatusItem!, panel: NSPanel!, host: NSHostingView<AnyView>!, clickMonitor: Any?
    private var subscriptions: Set<AnyCancellable> = [], anchorTop: CGFloat = 0

    init(initiallyOpen: PanelView.Section?, showOnLaunch: Bool) { model = AppModel(initiallyOpen: initiallyOpen); self.showOnLaunch = showOnLaunch }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "Sweep")
            btn.imagePosition = .imageLeading; btn.target = self; btn.action = #selector(togglePanel)
        }
        panel = makePanel()
        setupBundledServices()
        model.$free.combineLatest(model.$total).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.statusItem.button?.title = " \(self?.model.menuTitle ?? "")" }.store(in: &subscriptions)
        model.$panelHeight.removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.fitPanelToContent() }.store(in: &subscriptions)
        if showOnLaunch { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.showPanel() } }
    }

    private func makePanel() -> NSPanel {
        let p = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]; p.isMovable = false; p.hidesOnDeactivate = false
        host = NSHostingView(rootView: AnyView(PanelView().environmentObject(model)))
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(); glass.cornerRadius = Self.cornerRadius; glass.contentView = host; p.contentView = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover; blur.blendingMode = .behindWindow; blur.state = .active
            blur.wantsLayer = true; blur.layer?.cornerRadius = 16; blur.layer?.masksToBounds = true
            host.frame = blur.bounds; host.autoresizingMask = [.width, .height]; blur.addSubview(host); p.contentView = blur
        }
        return p
    }

    private func setupBundledServices() {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser, bundle = Bundle.main.bundleURL
        let hasUserAgent = fm.fileExists(atPath: home.appendingPathComponent("Library/LaunchAgents/\(Self.agentPlist)").path)
        if !hasUserAgent, fm.fileExists(atPath: bundle.appendingPathComponent("Contents/Library/LaunchAgents/\(Self.agentPlist)").path) {
            let service = SMAppService.agent(plistName: Self.agentPlist)
            if service.status != .enabled { try? service.register() }
            if service.status == .requiresApproval { model.setupNotice = "定时清理需要你在「系统设置 › 通用 › 登录项与扩展」里允许 Sweep 在后台运行。" }
        }
        let cli = bundle.appendingPathComponent("Contents/Helpers/sweep")
        if fm.isExecutableFile(atPath: cli.path) { _ = CommandLineLink.install(target: cli, at: home.appendingPathComponent(".local/bin/sweep")) }
    }

    @objc private func togglePanel() { panel.isVisible ? hidePanel() : showPanel() }

    private func showPanel() {
        model.refresh(); model.scanIfStale()
        let screen = NSScreen.main?.visibleFrame ?? .zero, size = host.fittingSize
        var x = screen.maxX - size.width - 8; anchorTop = screen.maxY - Self.gap
        if let btn = statusItem.button, let win = btn.window {
            let anchor = win.convertToScreen(btn.convert(btn.bounds, to: nil))
            if let visible = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
                anchorTop = anchor.minY - Self.gap
                x = min(max(anchor.midX - size.width / 2, visible.visibleFrame.minX + 8), visible.visibleFrame.maxX - size.width - 8)
            }
        }
        applyFrame(NSRect(x: x, y: anchorTop - size.height, width: size.width, height: size.height))
        panel.makeKeyAndOrderFront(nil)
        guard !showOnLaunch else { return }
        if let old = clickMonitor { NSEvent.removeMonitor(old); clickMonitor = nil }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in Task { @MainActor in self?.hidePanel() } }
    }

    private func hidePanel() { panel.orderOut(nil); if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }; clickMonitor = nil }

    private func fitPanelToContent() {
        guard panel.isVisible else { return }; let s = host.fittingSize
        applyFrame(NSRect(x: panel.frame.minX, y: anchorTop - s.height, width: s.width, height: s.height))
    }

    private func applyFrame(_ frame: NSRect) {
        panel.setFrame(frame, display: true, animate: false)
        guard showOnLaunch, let path = ProcessInfo.processInfo.environment["SWEEP_DEBUG_FRAME"] else { return }
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - frame.maxY
        try? "\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height)) \(panel.windowNumber)".write(toFile: path, atomically: true, encoding: .utf8)
    }
}

@MainActor
enum Snapshot {
    static func render(to path: String, open: PanelView.Section?, confirming: Bool) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let model = AppModel(live: false, initiallyOpen: open); model.confirming = confirming
        let host = NSHostingView(rootView: PanelView().environmentObject(model).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap); try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
