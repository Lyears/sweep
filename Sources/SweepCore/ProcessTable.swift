import Darwin
import Foundation

/// 用 libproc 直接读进程表。不用 ps：它是 setuid 程序，有的环境里不让执行。
public struct LiveProcessSystem: ProcessSystem {
    let grace: TimeInterval, canEnd: Bool
    public init(grace: TimeInterval = 5, canEnd: Bool = true) { self.grace = grace; self.canEnd = canEnd }

    private static let secondsPerTick: Double = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return Double(tb.numer) / Double(tb.denom) / 1e9 }()
    private static let argumentLimit: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX], value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctl(&mib, 2, &value, &size, nil, 0) == 0 && value > 0 ? Int(value) : 1 << 20
    }()

    private static func allPIDs() -> [pid_t]? {
        let count = proc_listallpids(nil, 0); guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return listed > 0 ? pids.prefix(Int(listed)).filter { $0 > 0 } : nil
    }
    private static func userPIDs() -> [pid_t]? { let uid = getuid(); return allPIDs()?.filter { bsdInfo($0)?.pbi_uid == uid } }

    static func commandList() -> [(pid: pid_t, command: String)]? {
        guard let pids = userPIDs() else { return nil }
        var buffer = [UInt8](repeating: 0, count: argumentLimit)
        return pids.compactMap { pid in
            guard let (exe, args) = arguments(pid, buffer: &buffer) else { return nil }
            let joined = args.joined(separator: " ")
            let cmd = args.isEmpty ? exe : (!exe.isEmpty && args.first != exe ? exe + " " + joined : joined)
            return cmd.isEmpty ? nil : (pid, cmd)
        }
    }

    /// 检查本用户是否有进程打开了位于 prefix 下的文件句柄；无法列出用户进程时返回 nil（fail-closed）。
    public static func openFilesHolding(prefix: String) -> Bool? {
        guard let pids = userPIDs() else { return nil }
        let norm = Scanner.plainPath(URL(fileURLWithPath: realPath(URL(fileURLWithPath: prefix)) ?? prefix)).lowercased()
        let slash = norm == "/" ? "/" : norm + "/"
        let fdSize = MemoryLayout<proc_fdinfo>.size, vnodeSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for pid in pids {
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0); guard bytes > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / fdSize + 8)
            let actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize)); guard actual > 0 else { continue }
            for fd in fds.prefix(Int(actual) / fdSize) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                var vnode = vnode_fdinfowithpath()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeSize) == vnodeSize else { continue }
                let path = text(vnode.pvip.vip_path).lowercased()
                if path == norm || path.hasPrefix(slash) { return true }
            }
        }
        return false
    }

    public func snapshot() -> ProcessSnapshot? {
        guard let pids = Self.allPIDs() else { return nil }
        let uid = getuid(); var buffer = [UInt8](repeating: 0, count: Self.argumentLimit)
        let processes: [ProcessEntry] = pids.compactMap { pid in
            guard let info = Self.bsdInfo(pid) else { return nil }
            let rawName = Self.text(info.pbi_name)
            var entry = ProcessEntry(pid: pid, ppid: Int32(info.pbi_ppid), uid: info.pbi_uid,
                                     name: rawName.isEmpty ? Self.text(info.pbi_comm) : rawName, executable: "", arguments: [],
                                     startMicros: Self.startMicros(info), cpuSeconds: 0, memory: 0, tty: Self.terminal(info))
            if info.pbi_uid == uid {
                if let (exe, args) = Self.arguments(pid, buffer: &buffer) { entry.executable = exe; entry.arguments = args }
                if let u = Self.usage(pid) { entry.cpuSeconds = Double(u.ri_user_time + u.ri_system_time) * Self.secondsPerTick; entry.memory = Int64(u.ri_phys_footprint) }
                entry.cwd = LiveProcessProbe.workingDirectory(of: pid)
            }
            return entry
        }
        let ttyInput: [String: Date] = Dictionary(uniqueKeysWithValues: Set(processes.compactMap(\.tty)).compactMap { tty in
            var st = stat(); return stat("/dev/\(tty)", &st) == 0 ? (tty, Date(timeIntervalSince1970: Measure.ts(st.st_atimespec))) : nil
        })
        return ProcessSnapshot(processes: processes, userID: uid, selfPID: getpid(), launchdPIDs: Self.launchdPIDs(uid: uid),
                               underMemoryPressure: Self.memoryPressure(), ttyInput: ttyInput)
    }

    public func end(_ processes: [ProcessEntry]) -> [ProcessEntry] {
        guard canEnd else { return [] }
        let targets = processes.filter(Self.isAlive)
        targets.forEach { kill($0.pid, SIGTERM) }; Self.wait(for: targets, upTo: grace)
        targets.filter(Self.isAlive).forEach { kill($0.pid, SIGKILL) }; Self.wait(for: targets, upTo: 2)
        return targets.filter { !Self.isAlive($0) }
    }

    private static func wait(for targets: [ProcessEntry], upTo seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds); while Date() < deadline, targets.contains(where: isAlive) { usleep(100_000) }
    }
    static func isAlive(_ p: ProcessEntry) -> Bool { bsdInfo(p.pid).map { startMicros($0) == p.startMicros && $0.pbi_status != 5 } ?? false }
    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo(); let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
    private static func startMicros(_ info: proc_bsdinfo) -> Int64 { Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec) }
    private static func usage(_ pid: pid_t) -> rusage_info_v2? {
        var info = rusage_info_v2()
        return withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) } } == 0 ? info : nil
    }
    private static func terminal(_ info: proc_bsdinfo) -> String? {
        guard info.e_tdev != UInt32.max, let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return nil }
        let tty = String(cString: name); return tty.isEmpty || tty == "??" ? nil : tty
    }
    private static func text<T>(_ tuple: T) -> String { withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }

    private static func arguments(_ pid: pid_t, buffer: inout [UInt8]) -> (String, [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        func nextString(from start: Int) -> (String, Int) { let end = buffer[start..<size].firstIndex(of: 0) ?? size; return (String(decoding: buffer[start..<end], as: UTF8.self), end) }
        var (exe, i) = nextString(from: 4), args: [String] = []
        while i < size, buffer[i] == 0 { i += 1 }
        while args.count < argc, i < size { let (a, end) = nextString(from: i); args.append(a); i = end + 1 }
        return (exe, args)
    }

    static func launchdPIDs(uid: uid_t) -> Set<Int32>? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = ["print", "gui/\(uid)"]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let pids = parseLaunchdServices(String(decoding: data, as: UTF8.self)); return pids.isEmpty ? nil : pids
    }
    static func parseLaunchdServices(_ output: String) -> Set<Int32> {
        var pids: Set<Int32> = [], inServices = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("\tservices = {") { inServices = true; continue }
            guard inServices else { continue }
            if line.hasPrefix("\t}") { break }
            if let first = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first, let pid = Int32(first), pid > 0 { pids.insert(pid) }
        }
        return pids
    }
    static func memoryPressure() -> Bool {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 2
    }
}
