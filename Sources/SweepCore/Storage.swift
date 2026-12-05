import Foundation

public struct StorageItem: Codable, Equatable {
    public var path: String
    public var bytes: Int64
}

/// 硬盘占用的一块区域，以及其中 Sweep 能清掉多少。
public struct StorageArea: Codable, Equatable {
    public var id: String, title: String
    public var bytes: Int64, cleanable: Int64
    public var note: String
    public var largest: [StorageItem]
}

/// APFS 容器里各个卷的占用。
public struct VolumeUsage: Equatable {
    public var total: Int64, dataUsed: Int64, system: Int64, preboot: Int64, recovery: Int64, vm: Int64

    public init(total: Int64, dataUsed: Int64, system: Int64, preboot: Int64, recovery: Int64, vm: Int64) {
        self.total = total; self.dataUsed = dataUsed; self.system = system
        self.preboot = preboot; self.recovery = recovery; self.vm = vm
    }

    public static func parse(_ data: Data) -> VolumeUsage? {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let containers = root["Containers"] as? [[String: Any]] else { return nil }
        for c in containers {
            let vols = c["Volumes"] as? [[String: Any]] ?? []
            let used: (String) -> Int64? = { role in
                vols.first { ($0["Roles"] as? [String] ?? []).contains(role) }.flatMap { ($0["CapacityInUse"] as? NSNumber)?.int64Value }
            }
            guard let data = used("Data") else { continue }
            return VolumeUsage(total: (c["CapacityCeiling"] as? NSNumber)?.int64Value ?? 0, dataUsed: data,
                               system: used("System") ?? 0, preboot: used("Preboot") ?? 0,
                               recovery: used("Recovery") ?? 0, vm: used("VM") ?? 0)
        }
        return nil
    }

    public static func current() -> VolumeUsage? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil"); p.arguments = ["apfs", "list", "-plist"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? parse(data) : nil
    }
}

/// 整块硬盘的占用，按区域划分，说明每块能不能删。
public struct StorageReport: Codable, Equatable {
    public var date: Date
    public var total: Int64, used: Int64
    public var areas: [StorageArea]

    public static let defaultApplications = [URL(fileURLWithPath: "/Applications")]
    public static let defaultSystemPaths = ["/private/var/db", "/private/var/vm", "/private/var/log", "/Library",
                                            "/opt/homebrew", "/usr/local", "/System/Volumes/Data/System"].map { URL(fileURLWithPath: $0) }
    public static var defaultTempDirs: [URL] { [URL(fileURLWithPath: NSTemporaryDirectory()).deletingLastPathComponent()] }

    public static func build(env: Env, candidates: [Candidate], volumes: VolumeUsage,
                             applications: [URL] = defaultApplications, systemPaths: [URL] = defaultSystemPaths,
                             tempDirs: [URL] = defaultTempDirs, cache: DirCache? = nil, config: Config = Config()) -> StorageReport {
        func children(_ dir: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0 != ".DS_Store" }
                .map { dir.appendingPathComponent($0) }.filter { FileKind.of($0) == .directory || FileKind.of($0) == .file }
        }
        let home = env.home, library = home.appendingPathComponent("Library"), homeEntries = children(home)
        let librarySplit: Set<String> = ["Caches", "Application Support", "Containers", "Group Containers"]
        let projectRoots = config.effectiveProjectRoots(env: env).map(env.expand)
        let projectPaths = Set(projectRoots.map(Scanner.plainPath))
        func excludingProjects(_ url: URL) -> [URL] {
            let p = Scanner.plainPath(url)
            if projectPaths.contains(p) { return [] }
            if projectPaths.contains(where: { $0.hasPrefix(p + "/") }) { return children(url).flatMap(excludingProjects) }
            return [url]
        }

        let defs: [(id: String, title: String, note: String, entries: [URL])] = [
            ("projects", "项目代码", "源码和 git 历史是你的工作成果，Sweep 不会删；能清的是里面的构建缓存、闲置依赖和旧工作树。",
             projectRoots.flatMap(children)),
            ("agentData", "Agent 与开发工具", "Codex、Claude 等 agent 的对话和缓存，以及 node、rust 等工具链。对话和缓存按规则清；工具链删了需要重装。",
             homeEntries.filter { $0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != ".Trash" }),
            ("caches", "缓存", "缓存，大多可以删，应用会自己重建。agent 的构建副本也在这里；AI 工具的缓存默认保留。",
             children(library.appendingPathComponent("Caches"))),
            ("appSupport", "应用数据", "各应用自己的数据：设置、登录状态、下载的内容。一般不要删；其中的缓存子目录可在退出应用后清理。",
             children(library.appendingPathComponent("Application Support"))),
            ("containers", "应用容器", "沙盒应用的数据。Docker 的虚拟磁盘在这里，要在 Docker 里清理，不能直接删文件。",
             children(library.appendingPathComponent("Containers")) + children(library.appendingPathComponent("Group Containers"))),
            ("libraryOther", "资源库其他", "日志、iCloud 文稿等。日志可以删，其余一般不动。",
             children(library).filter { !librarySplit.contains($0.lastPathComponent) }),
            ("personal", "你的文件", "你自己的文件。Sweep 不会删；照片、录像可以挪到移动硬盘。",
             homeEntries.filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "Library" }.flatMap(excludingProjects)),
            ("applications", "应用程序", "卸载不用的应用可以腾出空间。", applications.flatMap(children)),
            ("temp", "临时文件", "应用和 agent 的临时文件。Chrome 每次启动会在这里复制一份自己（code_sign_clone），被强制结束时就留了下来，没在运行的可以删；这些副本共享磁盘块，实际占用可能远小于显示值。",
             tempDirs.flatMap(children)),
        ]

        let all = defs.flatMap { d in d.entries.map { (d.id, $0) } }
        let sizes = all.parallelMap { Measure.measure($0.1, cache: cache).bytes }
        var byArea: [String: [StorageItem]] = [:], areaOf: [String: String] = [:]
        for ((id, url), bytes) in zip(all, sizes) {
            byArea[id, default: []].append(StorageItem(path: url.path, bytes: bytes)); areaOf[url.path] = id
        }
        let cleanable = attribute(candidates, to: areaOf)
        var areas = defs.map { d -> StorageArea in
            let items = byArea[d.id] ?? []
            return StorageArea(id: d.id, title: d.title, bytes: items.reduce(0) { $0 + $1.bytes },
                               cleanable: cleanable[d.id] ?? 0, note: d.note,
                               largest: Array(items.sorted { $0.bytes > $1.bytes }.prefix(5)))
        }
        let systemExtra = systemPaths.parallelMap { Measure.measure($0, cache: cache).bytes }.reduce(0, +)
        areas.append(StorageArea(id: "system", title: "系统",
                                 bytes: volumes.system + volumes.preboot + volumes.recovery + volumes.vm + systemExtra,
                                 cleanable: 0, note: "macOS 本身、虚拟内存、Homebrew 等系统和开发环境，不能删。", largest: []))
        let measured = areas.filter { $0.id != "system" }.reduce(Int64(0)) { $0 + $1.bytes } + systemExtra
        areas.append(StorageArea(id: "protected", title: "读不到的部分", bytes: max(0, volumes.dataUsed - measured), cleanable: 0,
                                 note: "微信、浏览器、邮件、照片图库、废纸篓等受系统保护的数据，Sweep 读不到。给终端开「完全磁盘访问权限」后才能细看；微信可以在它自己的存储管理里清理。",
                                 largest: []))
        return StorageReport(date: env.now, total: volumes.total,
                             used: volumes.dataUsed + volumes.system + volumes.preboot + volumes.recovery + volumes.vm, areas: areas)
    }

    private static func attribute(_ candidates: [Candidate], to areaOf: [String: String]) -> [String: Int64] {
        var taken: [String] = [], out: [String: Int64] = [:]
        for c in candidates.filter(\.isDelete).sorted(by: { $0.url.path.count < $1.url.path.count }) {
            let path = c.url.path
            if taken.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            taken.append(path)
            var probe = URL(fileURLWithPath: path)
            while probe.path != "/" {
                if let id = areaOf[probe.path] { out[id, default: 0] += c.bytes; break }
                probe.deleteLastPathComponent()
            }
        }
        return out
    }

    public static func load(from url: URL) -> StorageReport? { (try? JSONFiles.read(StorageReport.self, from: url)) ?? nil }
    public func save(to url: URL) throws { try JSONFiles.write(self, to: url) }
}

extension Env {
    public var storageFile: URL { supportDir.appendingPathComponent("storage.json") }
}
