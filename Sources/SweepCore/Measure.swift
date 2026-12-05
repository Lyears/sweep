import Darwin
import Foundation

public struct Measurement: Equatable {
    public var bytes: Int64, latest: Date?, unreadable: Bool, containsKeypair: Bool
    public init(bytes: Int64, latest: Date?, unreadable: Bool = false, containsKeypair: Bool = false) {
        self.bytes = bytes; self.latest = latest; self.unreadable = unreadable; self.containsKeypair = containsKeypair
    }
}

public enum MeasureResult: Equatable { case complete(Measurement), fresh(latest: Date) }

public enum Measure {
    private struct Inode: Hashable { let device: dev_t; let number: ino_t }
    private struct Links { var seen = 0; let total: Int; let bytes: Int64 }
    private struct Subdir { let path: String; let dev: dev_t; let ino: ino_t; let sec: Int64; let nsec: Int32 }
    private struct WalkAcc {
        var bytes: Int64, latest: Double, unreadable = false, containsKeypair = false, hasMultiLink = false
        var shared: [Inode: Links] = [:]
        mutating func merge(_ o: WalkAcc) {
            bytes += o.bytes; latest = max(latest, o.latest)
            unreadable = unreadable || o.unreadable; containsKeypair = containsKeypair || o.containsKeypair; hasMultiLink = hasMultiLink || o.hasMultiLink
            for (k, v) in o.shared { shared[k, default: Links(total: v.total, bytes: v.bytes)].seen += v.seen }
        }
    }
    private final class CancelBox {
        let cutoff: Double?; private let lock = NSLock(); private var fresh: Double?
        init(cutoff: Double?) { self.cutoff = cutoff }
        var isCancelled: Bool { cutoff != nil && lock.withLock { fresh != nil } }
        var freshLatest: Double? { lock.withLock { fresh } }
        func check(_ mtime: Double) -> Bool {
            guard let cutoff, mtime > cutoff else { return false }
            lock.withLock { fresh = max(fresh ?? -.infinity, mtime) }; return true
        }
    }

    private static let sem = DispatchSemaphore(value: max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8)))
    private static let queue = DispatchQueue(label: "sweep.measure", qos: .userInitiated, attributes: .concurrent)
    private static let cmnAttrs = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FILEID | ATTR_CMN_ERROR)
    private static let listCmnAttrs = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME)
    private static let fileAttrs = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
    private static let bulkOpts = UInt64(FSOPT_NOFOLLOW)

    static func ts(_ sec: Int64, _ nsec: Int32) -> Double { Double(sec) + Double(nsec) / 1e9 }
    static func ts(_ t: timespec) -> Double { ts(Int64(t.tv_sec), Int32(t.tv_nsec)) }
    public static func measure(_ url: URL, cache: DirCache? = nil) -> Measurement {
        if case .complete(let m) = scan(url, stopIfModifiedAfter: nil, cache: cache) { return m }
        return Measurement(bytes: 0, latest: nil)
    }
    static func measure(_ url: URL, cutoff: Date?, mode: ScanMode, cache: DirCache?) -> Measurement? {
        guard mode == .cleanup, let cutoff else { return measure(url, cache: cache) }
        guard case .complete(let m) = scan(url, stopIfModifiedAfter: cutoff, cache: cache) else { return nil }
        return m
    }

    /// 遍历 url；提供 cutoff 时遇到晚于 cutoff 的条目立即早停返回 .fresh。
    public static func scan(_ url: URL, stopIfModifiedAfter cutoff: Date? = nil, cache: DirCache? = nil) -> MeasureResult {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return .complete(Measurement(bytes: 0, latest: nil, unreadable: errno == EACCES || errno == EPERM)) }
        let mSec = Int64(st.st_mtimespec.tv_sec), mNsec = Int32(st.st_mtimespec.tv_nsec)
        let rootMtime = ts(mSec, mNsec), cutoffSec = cutoff?.timeIntervalSince1970
        if let cutoffSec, rootMtime > cutoffSec { return .fresh(latest: Date(timeIntervalSince1970: rootMtime)) }
        let mode = st.st_mode & S_IFMT
        if mode != S_IFDIR {
            let bytes: Int64 = (mode == S_IFREG && st.st_nlink > 1) ? 0 : Int64(st.st_blocks) * 512
            return .complete(Measurement(bytes: bytes, latest: Date(timeIntervalSince1970: rootMtime), containsKeypair: url.lastPathComponent.hasSuffix("-keypair.json")))
        }
        if cutoffSec == nil, let hit = cache?.lookup(dev: st.st_dev, ino: st.st_ino, dirMtimeSec: mSec, dirMtimeNsec: mNsec, path: url.path) {
            return .complete(Measurement(bytes: hit.bytes, latest: hit.latest < 0 ? nil : Date(timeIntervalSince1970: hit.latest), unreadable: hit.unreadable, containsKeypair: hit.containsKeypair))
        }
        let cancel = CancelBox(cutoff: cutoffSec)
        let acc = walkDir(Subdir(path: url.path, dev: st.st_dev, ino: st.st_ino, sec: mSec, nsec: mNsec),
                          rootDev: st.st_dev, initialBytes: Int64(st.st_blocks) * 512, cancel: cancel)
        if let fresh = cancel.freshLatest { return .fresh(latest: Date(timeIntervalSince1970: fresh)) }
        var totalBytes = acc.bytes, hasExternal = false
        for l in acc.shared.values { if l.seen >= l.total { totalBytes += l.bytes } else { hasExternal = true } }
        let m = Measurement(bytes: totalBytes, latest: acc.latest < 0 ? nil : Date(timeIntervalSince1970: acc.latest), unreadable: acc.unreadable, containsKeypair: acc.containsKeypair)
        if !m.unreadable {
            cache?.store(CachedDir(dev: st.st_dev, ino: st.st_ino, dirMtimeSec: mSec, dirMtimeNsec: mNsec, bytes: totalBytes,
                                   latest: acc.latest, flags: flags(false, m.containsKeypair, acc.hasMultiLink, hasExternal), path: url.path))
        }
        return .complete(m)
    }

    static func listDir(_ dir: String) -> [(name: String, kind: FileKind, mtime: Double)]? {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var al = attrlist(); al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT); al.commonattr = listCmnAttrs
        var buf = [UInt8](repeating: 0, count: 65_536)
        var out: [(name: String, kind: FileKind, mtime: Double)] = []
        while true {
            let count = getattrlistbulk(fd, &al, &buf, buf.count, bulkOpts)
            if count == 0 { break }
            if count < 0 { return nil }
            buf.withUnsafeBytes { raw in
                var off = 0
                for _ in 0..<Int(count) {
                    if off + 4 > raw.count { break }
                    let len = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)), end = off + len
                    guard len >= 4 + MemoryLayout<attribute_set_t>.size, end <= raw.count else { break }
                    var cur = off + 4
                    func pull<T>(_ mask: attrgroup_t, _ bit: Int32, _ type: T.Type) -> T? {
                        guard (mask & attrgroup_t(bit)) != 0, cur + MemoryLayout<T>.size <= end else { return nil }
                        defer { cur += MemoryLayout<T>.size }; return raw.loadUnaligned(fromByteOffset: cur, as: T.self)
                    }
                    let ret = raw.loadUnaligned(fromByteOffset: cur, as: attribute_set_t.self); cur += MemoryLayout<attribute_set_t>.size
                    var name = ""; let nameRefOff = cur
                    if let nref = pull(ret.commonattr, ATTR_CMN_NAME, attrreference_t.self) {
                        let start = nameRefOff + Int(nref.attr_dataoffset), stop = min(start + Int(nref.attr_length), end)
                        if start >= off && start < stop { name = String(decoding: raw[start..<stop].prefix { $0 != 0 }, as: UTF8.self) }
                    }
                    defer { off = end }
                    if name.isEmpty || name == "." || name == ".." || name == ".DS_Store" { continue }
                    let objType = pull(ret.commonattr, ATTR_CMN_OBJTYPE, fsobj_type_t.self) ?? 0
                    let mt = pull(ret.commonattr, ATTR_CMN_MODTIME, timespec.self)
                    let kind: FileKind = objType == VREG.rawValue ? .file : objType == VDIR.rawValue ? .directory : objType == VLNK.rawValue ? .symlink : .other
                    out.append((name, kind, mt.map(ts) ?? 0))
                }
            }
        }
        return out
    }

    private static func walkDir(_ dir: Subdir, rootDev: dev_t, initialBytes: Int64, cancel: CancelBox) -> WalkAcc {
        var (acc, subdirs) = readEntries(path: dir.path, rootDev: rootDev, initialBytes: initialBytes, dirMtime: ts(dir.sec, dir.nsec), cancel: cancel)
        let visit: (Subdir) -> WalkAcc = { walkDir($0, rootDev: rootDev, initialBytes: 0, cancel: cancel) }
        if !cancel.isCancelled, !subdirs.isEmpty {
            if subdirs.count == 1 { acc.merge(visit(subdirs[0])) } else {
                let group = DispatchGroup(), mergeLock = NSLock(); var partials: [WalkAcc] = []
                for s in subdirs where !cancel.isCancelled {
                    if sem.wait(timeout: .now()) == .success {
                        group.enter()
                        queue.async {
                            defer { sem.signal(); group.leave() }
                            guard !cancel.isCancelled else { return }
                            let sub = visit(s); mergeLock.withLock { partials.append(sub) }
                        }
                    } else { acc.merge(visit(s)) }
                }
                group.wait(); partials.forEach { acc.merge($0) }
            }
        }
        return acc
    }

    private static func readEntries(path: String, rootDev: dev_t, initialBytes: Int64, dirMtime: Double, cancel: CancelBox) -> (WalkAcc, [Subdir]) {
        var acc = WalkAcc(bytes: initialBytes, latest: dirMtime), subdirs: [Subdir] = []
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { acc.unreadable = true; return (acc, []) }
        defer { close(fd) }
        var al = attrlist(); al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT); al.commonattr = cmnAttrs; al.fileattr = fileAttrs
        var buf = [UInt8](repeating: 0, count: 65_536); let prefix = path == "/" ? "/" : path + "/"
        while !cancel.isCancelled {
            let count = getattrlistbulk(fd, &al, &buf, buf.count, bulkOpts)
            if count <= 0 { if count < 0 { acc.unreadable = true }; break }
            buf.withUnsafeBytes { raw in
                var off = 0
                for _ in 0..<Int(count) {
                    if cancel.isCancelled || off + 4 > raw.count { break }
                    let len = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)), end = off + len
                    guard len >= 4 + MemoryLayout<attribute_set_t>.size, end <= raw.count else { break }
                    var cur = off + 4
                    func pull<T>(_ mask: attrgroup_t, _ bit: Int32, _ type: T.Type) -> T? {
                        guard (mask & attrgroup_t(bit)) != 0, cur + MemoryLayout<T>.size <= end else { return nil }
                        defer { cur += MemoryLayout<T>.size }; return raw.loadUnaligned(fromByteOffset: cur, as: T.self)
                    }
                    let ret = raw.loadUnaligned(fromByteOffset: cur, as: attribute_set_t.self); cur += MemoryLayout<attribute_set_t>.size
                    let entryErr = pull(ret.commonattr, ATTR_CMN_ERROR, UInt32.self) ?? 0
                    var name = ""; let nameRefOff = cur
                    if let nref = pull(ret.commonattr, ATTR_CMN_NAME, attrreference_t.self) {
                        let start = nameRefOff + Int(nref.attr_dataoffset), stop = min(start + Int(nref.attr_length), end)
                        if start >= off && start < stop { name = String(decoding: raw[start..<stop].prefix { $0 != 0 }, as: UTF8.self) }
                    }
                    defer { off = end }
                    if entryErr != 0 { acc.unreadable = true; continue }
                    if name.isEmpty || name == "." || name == ".." { continue }
                    let entryDev = pull(ret.commonattr, ATTR_CMN_DEVID, dev_t.self) ?? rootDev
                    let objType = pull(ret.commonattr, ATTR_CMN_OBJTYPE, fsobj_type_t.self) ?? 0
                    let mt = pull(ret.commonattr, ATTR_CMN_MODTIME, timespec.self)
                    let fileId = pull(ret.commonattr, ATTR_CMN_FILEID, UInt64.self) ?? 0
                    let linkCount = pull(ret.fileattr, ATTR_FILE_LINKCOUNT, UInt32.self) ?? 1
                    let allocSize = pull(ret.fileattr, ATTR_FILE_ALLOCSIZE, off_t.self) ?? 0
                    if name.hasSuffix("-keypair.json") { acc.containsKeypair = true }
                    if let mt { let t = ts(mt); acc.latest = max(acc.latest, t); if cancel.check(t) { break } }
                    if objType == VDIR.rawValue {
                        if entryDev == rootDev { subdirs.append(Subdir(path: prefix + name, dev: entryDev, ino: ino_t(fileId), sec: Int64(mt?.tv_sec ?? 0), nsec: Int32(mt?.tv_nsec ?? 0))) }
                    } else if objType == VREG.rawValue, linkCount > 1 {
                        acc.hasMultiLink = true
                        acc.shared[Inode(device: entryDev, number: ino_t(fileId)), default: Links(total: Int(linkCount), bytes: Int64(allocSize))].seen += 1
                    } else { acc.bytes += Int64(allocSize) }
                }
            }
        }
        return (acc, subdirs)
    }

    private static func flags(_ u: Bool, _ k: Bool, _ m: Bool, _ e: Bool) -> UInt8 {
        (u ? CachedDir.flagUnreadable : 0) | (k ? CachedDir.flagKeypair : 0) | (m ? CachedDir.flagMultiLink : 0) | (e ? CachedDir.flagExternalLinks : 0)
    }
}
