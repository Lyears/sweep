import Darwin
import Foundation

public enum CacheKind: Equatable {
    case next, cargoTarget, bunBuild, dependencies, modernJS, swiftBuild
}

/// 判断项目构建缓存或应用目录是否正被运行中的进程使用。
public protocol ProcessProbe {
    func isInUse(projectDir: URL, kind: CacheKind) -> Bool
    func isAppRunning(keywords: [String]) -> Bool
    func isProcessAlive(pid: Int32) -> Bool
    func hasOpenFileHandle(under pathPrefix: String) -> Bool?
    func runningCommands() -> [String]?
}

public extension ProcessProbe {
    func isAppRunning(keywords: [String]) -> Bool { false }
    func isProcessAlive(pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }
    func hasOpenFileHandle(under pathPrefix: String) -> Bool? { false }
    func runningCommands() -> [String]? { [] }
}

/// 运行环境。所有路径都从 home 派生，测试时注入假 home。
public struct Env {
    public var home: URL
    public var now: Date
    public var processProbe: ProcessProbe
    public var freeBytes: () -> Int64
    public var externalReferences: () -> [String] = { [] }
    public var processSystem: ProcessSystem = NoProcessSystem()
    public var systemTempCachesRoot: URL? = nil
    public var usePersistentDirCache: Bool = false

    public init(home: URL, now: Date, processProbe: ProcessProbe, freeBytes: @escaping () -> Int64 = { .max }) {
        self.home = home; self.now = now; self.processProbe = processProbe; self.freeBytes = freeBytes
    }

    public var supportDir: URL { home.appendingPathComponent("Library/Application Support/Sweep") }
    public var logDir: URL { home.appendingPathComponent("Library/Logs/Sweep") }
    public var configFile: URL { supportDir.appendingPathComponent("config.json") }
    public var pinsFile: URL { supportDir.appendingPathComponent("pins.json") }
    public var stateFile: URL { supportDir.appendingPathComponent("state.json") }
    public var logFile: URL { logDir.appendingPathComponent("sweep.log") }
    public var processesFile: URL { supportDir.appendingPathComponent("processes.json") }
    public var dirCacheFile: URL { supportDir.appendingPathComponent("dir-cache.bin") }

    public func expand(_ path: String) -> URL {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
        return URL(fileURLWithPath: path)
    }
}
