import CoreServices
import Darwin
import Foundation

public struct CachedDir: Equatable {
    public static let flagUnreadable: UInt8 = 1 << 0, flagKeypair: UInt8 = 1 << 1
    public static let flagMultiLink: UInt8 = 1 << 2, flagExternalLinks: UInt8 = 1 << 3
    public var dev: dev_t, ino: ino_t, dirMtimeSec: Int64, dirMtimeNsec: Int32
    public var bytes: Int64, latest: Double, flags: UInt8, path: String
    public init(dev: dev_t, ino: ino_t, dirMtimeSec: Int64, dirMtimeNsec: Int32, bytes: Int64, latest: Double, flags: UInt8, path: String) {
        self.dev = dev; self.ino = ino; self.dirMtimeSec = dirMtimeSec; self.dirMtimeNsec = dirMtimeNsec
        self.bytes = bytes; self.latest = latest; self.flags = flags; self.path = path
    }
    public var unreadable: Bool { (flags & Self.flagUnreadable) != 0 }
    public var containsKeypair: Bool { (flags & Self.flagKeypair) != 0 }
    public var hasMultiLink: Bool { (flags & Self.flagMultiLink) != 0 }
    public var hasExternalLinks: Bool { (flags & Self.flagExternalLinks) != 0 }
}

/// 持久化目录测量缓存，借 FSEvents 增量失效已变更目录及其祖先。
public final class DirCache {
    private struct DirKey: Hashable { let dev: dev_t; let ino: ino_t }
    private static let magic: [UInt8] = [0x53, 0x57, 0x44, 0x43], version: UInt32 = 1, zeroUUID = Data(repeating: 0, count: 16)
    private let lock = NSLock()
    private var byKey: [DirKey: CachedDir] = [:], pathToKey: [String: DirKey] = [:]
    private var uuid: Data, lastEventId: FSEventStreamEventId, rootDev: dev_t, dirty = false

    public init() { let dev = Self.deviceID(for: "/"); rootDev = dev; uuid = Self.volumeUUID(for: dev); lastEventId = FSEventsGetCurrentEventId() }
    private init(uuid: Data, rootDev: dev_t, lastEventId: FSEventStreamEventId) { self.uuid = uuid; self.rootDev = rootDev; self.lastEventId = lastEventId }
    public var count: Int { lock.withLock { byKey.count } }
    public func lookup(dev: dev_t, ino: ino_t, dirMtimeSec: Int64, dirMtimeNsec: Int32, path: String) -> CachedDir? {
        let norm = Self.normalize(path)
        return lock.withLock {
            guard let item = byKey[DirKey(dev: dev, ino: ino)], !item.unreadable,
                  item.dirMtimeSec == dirMtimeSec, item.dirMtimeNsec == dirMtimeNsec, item.path == norm else { return nil }
            return item
        }
    }
    public func store(_ entry: CachedDir) {
        guard !entry.unreadable else { return }
        var item = entry; item.path = Self.normalize(entry.path); let key = DirKey(dev: item.dev, ino: item.ino)
        lock.withLock {
            if let old = byKey[key], old.path != item.path { pathToKey.removeValue(forKey: old.path) }
            if let oldKey = pathToKey[item.path], oldKey != key { byKey.removeValue(forKey: oldKey) }
            byKey[key] = item; pathToKey[item.path] = key; dirty = true
        }
    }

    public func invalidate(path: String, recursive: Bool = false) {
        let norm = Self.normalize(path)
        lock.withLock {
            var removed = false
            func drop(_ p: String, _ k: DirKey) { pathToKey.removeValue(forKey: p); byKey.removeValue(forKey: k); removed = true }
            if recursive {
                let prefix = norm == "/" ? "/" : norm + "/"
                for (p, k) in pathToKey where p == norm || p.hasPrefix(prefix) { drop(p, k) }
            }
            var cur = norm
            while !cur.isEmpty {
                if let k = pathToKey[cur] { drop(cur, k) }
                let parent = cur == "/" ? cur : (cur as NSString).deletingLastPathComponent
                if parent == cur { break }
                cur = parent
            }
            for (k, v) in byKey where v.hasExternalLinks { drop(v.path, k) }
            if removed { dirty = true }
        }
    }

    public func clear() { lock.withLock { guard !byKey.isEmpty else { return }; byKey.removeAll(); pathToKey.removeAll(); dirty = true } }

    public static func load(from url: URL, roots: [URL]) -> DirCache {
        let rawWatches = watchPaths(from: roots)
        let rootDev = deviceID(for: rawWatches.first ?? roots.first?.path ?? "/"), currentUUID = volumeUUID(for: rootDev), scanStart = FSEventsGetCurrentEventId()
        let cache = DirCache(uuid: currentUUID, rootDev: rootDev, lastEventId: scanStart)
        guard currentUUID != zeroUUID, let data = try? Data(contentsOf: url), let d = decode(data),
              d.uuid == currentUUID, d.rootDev == rootDev, d.eventId <= scanStart else { return cache }
        let normWatches = rawWatches.map(normalize)
        let covered: (String) -> Bool = { p in normWatches.contains { w in w == "/" ? p.hasPrefix("/") : (p == w || p.hasPrefix(w + "/")) } }
        var pruned = false
        for item in d.entries {
            guard !item.unreadable, item.dev == rootDev, covered(item.path) else { pruned = true; continue }
            let k = DirKey(dev: item.dev, ino: item.ino)
            if let oldKey = cache.pathToKey[item.path], oldKey != k { cache.byKey.removeValue(forKey: oldKey) }
            cache.byKey[k] = item; cache.pathToKey[item.path] = k
        }
        if !cache.byKey.isEmpty, d.eventId < scanStart { cache.replayFSEvents(since: d.eventId, watchPaths: rawWatches) }
        if d.eventId != scanStart || pruned { cache.dirty = true }
        return cache
    }

    public func save(to url: URL) {
        let snap: (Data, FSEventStreamEventId, dev_t, [CachedDir])? = lock.withLock {
            guard dirty || !FileManager.default.fileExists(atPath: url.path) else { return nil }
            dirty = false; return (uuid, lastEventId, rootDev, Array(byKey.values))
        }
        guard let (uuid, eventId, rootDev, entries) = snap else { return }
        let valid = entries.filter { $0.path.utf8.count <= Int(UInt16.max) }
        var out = Data(); out.reserveCapacity(40 + valid.count * 96)
        out.append(contentsOf: Self.magic); appendLE(&out, Self.version)
        out.append(uuid.count == 16 ? uuid : Self.zeroUUID)
        appendLE(&out, eventId); appendLE(&out, rootDev); appendLE(&out, UInt32(valid.count))
        for e in valid {
            let utf8 = Array(e.path.utf8)
            appendLE(&out, e.dev); appendLE(&out, e.ino); appendLE(&out, e.dirMtimeSec); appendLE(&out, e.dirMtimeNsec)
            appendLE(&out, e.bytes); appendLE(&out, e.latest.bitPattern); out.append(e.flags)
            appendLE(&out, UInt16(utf8.count)); out.append(contentsOf: utf8)
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? out.write(to: url, options: .atomic)
    }

    private final class ReplayState { let cache: DirCache, done = DispatchSemaphore(value: 0); var signaled = false, invalidateAll = false; init(_ c: DirCache) { cache = c } }

    private func replayFSEvents(since eventId: FSEventStreamEventId, watchPaths: [String]) {
        let state = ReplayState(self)
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(state).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf | kFSEventStreamCreateFlagUseCFTypes)
        let cb: FSEventStreamCallback = { _, info, count, rawPaths, eventFlags, _ in
            guard let info else { return }
            let st = Unmanaged<ReplayState>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(rawPaths).takeUnretainedValue() as? [String] ?? []
            let dropMask = UInt32(kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagRootChanged)
            let recursiveMask = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            for i in 0..<count {
                let f = eventFlags[i]
                if (f & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0 { if !st.signaled { st.signaled = true; st.done.signal() } }
                else if (f & dropMask) != 0 { st.invalidateAll = true }
                else if !st.invalidateAll, i < paths.count { st.cache.invalidate(path: paths[i], recursive: (f & recursiveMask) != 0) }
            }
        }
        guard let stream = FSEventStreamCreate(nil, cb, &ctx, watchPaths as CFArray, eventId, 0, flags) else { clear(); return }
        let q = DispatchQueue(label: "sweep.dircache.fsevents")
        FSEventStreamSetDispatchQueue(stream, q)
        guard FSEventStreamStart(stream) else { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); clear(); return }
        let timedOut = state.done.wait(timeout: .now() + .seconds(1)) == .timedOut
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); q.sync {}
        if timedOut || state.invalidateAll { clear() }
    }

    private static func watchPaths(from roots: [URL]) -> [String] {
        var unique: [String] = []
        for u in roots {
            let p = u.standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: p) else { continue }
            let resolved = realPath(URL(fileURLWithPath: p)) ?? p
            if !unique.contains(resolved) { unique.append(resolved) }
        }
        return unique
    }

    private static func decode(_ data: Data) -> (uuid: Data, eventId: FSEventStreamEventId, rootDev: dev_t, entries: [CachedDir])? {
        guard data.count >= 40, Array(data.prefix(4)) == magic else { return nil }
        return data.withUnsafeBytes { raw in
            var off = 4
            func read<T: FixedWidthInteger>(_ t: T.Type) -> T? {
                let sz = MemoryLayout<T>.size; guard off + sz <= raw.count else { return nil }
                defer { off += sz }; return T(littleEndian: raw.loadUnaligned(fromByteOffset: off, as: T.self))
            }
            guard read(UInt32.self) == version else { return nil }
            let uuid = Data(raw[off..<(off + 16)]); off += 16
            guard let eventId = read(UInt64.self), eventId > 0, let rootDev = read(dev_t.self), let count = read(UInt32.self) else { return nil }
            var entries: [CachedDir] = []; entries.reserveCapacity(min(Int(count), 65_536))
            for _ in 0..<count {
                guard let dev = read(dev_t.self), let ino = read(ino_t.self), let mSec = read(Int64.self), let mNsec = read(Int32.self),
                      let bytes = read(Int64.self), let latestBits = read(UInt64.self), let flags = read(UInt8.self),
                      let pathLen = read(UInt16.self), off + Int(pathLen) <= raw.count else { return nil }
                let latest = Double(bitPattern: latestBits)
                guard bytes >= 0, latest.isFinite else { return nil }
                let path = normalize(String(decoding: raw[off..<(off + Int(pathLen))], as: UTF8.self)); off += Int(pathLen)
                entries.append(CachedDir(dev: dev, ino: ino, dirMtimeSec: mSec, dirMtimeNsec: mNsec, bytes: bytes, latest: latest, flags: flags, path: path))
            }
            return off == raw.count ? (uuid, eventId, rootDev, entries) : nil
        }
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ v: T) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    static func normalize(_ path: String) -> String {
        var p = path; while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p.hasPrefix("/") {
            var cur = p, tail: [String] = []
            while true {
                if let r = realPath(URL(fileURLWithPath: cur)) {
                    p = tail.reversed().reduce(r) { $0 == "/" ? "/" + $1 : $0 + "/" + $1 }; break
                }
                guard cur != "/" else { break }
                let ns = cur as NSString, parent = ns.deletingLastPathComponent
                if parent == cur { break }
                tail.append(ns.lastPathComponent); cur = parent
            }
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        }
        return ["/private/var", "/private/tmp"].contains { p == $0 || p.hasPrefix($0 + "/") } ? String(p.dropFirst(8)) : p
    }
    private static func deviceID(for path: String) -> dev_t { var st = stat(); return stat(path, &st) == 0 ? st.st_dev : (stat("/", &st) == 0 ? st.st_dev : 0) }
    private static func volumeUUID(for dev: dev_t) -> Data {
        guard let cf = FSEventsCopyUUIDForDevice(dev) else { return zeroUUID }
        var bytes = CFUUIDGetUUIDBytes(cf); return withUnsafeBytes(of: &bytes) { Data($0) }
    }
}
