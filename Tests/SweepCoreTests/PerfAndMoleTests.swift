import Darwin
import Foundation
import Testing
@testable import SweepCore

// MARK: - 共用测试辅助

private struct MockProbe: ProcessProbe {
    var inUse: (URL, CacheKind) -> Bool = { _, _ in false }
    var appRunning: ([String]) -> Bool = { _ in false }
    var processAlive: (Int32) -> Bool = { _ in false }
    var openHandle: (String) -> Bool? = { _ in false }
    var commands: () -> [String]? = { [] }

    func isInUse(projectDir: URL, kind: CacheKind) -> Bool { inUse(projectDir, kind) }
    func isAppRunning(keywords: [String]) -> Bool { appRunning(keywords) }
    func isProcessAlive(pid: Int32) -> Bool { processAlive(pid) }
    func hasOpenFileHandle(under pathPrefix: String) -> Bool? { openHandle(pathPrefix) }
    func runningCommands() -> [String]? { commands() }
}

private func makeEnv(_ h: TempHome, probe: ProcessProbe = MockProbe(),
                     tempCachesRoot: URL? = nil) -> Env {
    var env = Env(home: h.url, now: h.now, processProbe: probe)
    env.systemTempCachesRoot = tempCachesRoot
    return env
}

private func scanRules(_ h: TempHome, _ rules: Set<RuleID>, config: Config = Config(),
                       probe: ProcessProbe = MockProbe(), mode: ScanMode = .display,
                       includeDisabled: Bool = false, tempCachesRoot: URL? = nil) -> [Candidate] {
    let env = makeEnv(h, probe: probe, tempCachesRoot: tempCachesRoot)
    return Scanner(config: config, env: env, pins: PinStore(file: env.pinsFile),
                   includeDisabled: includeDisabled, mode: mode).scan(rules: rules)
}

private func symlink(_ link: URL, to destination: String) throws {
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
}

private func agePathNoFollow(_ url: URL, to date: Date) {
    let sec = Int(date.timeIntervalSince1970)
    var ts = [timespec(tv_sec: sec, tv_nsec: 0), timespec(tv_sec: sec, tv_nsec: 0)]
    _ = utimensat(AT_FDCWD, url.path, &ts, AT_SYMLINK_NOFOLLOW)
}

private func statOf(_ url: URL) throws -> stat {
    var st = stat()
    try #require(lstat(url.path, &st) == 0)
    return st
}

// MARK: - L1: Measure

@Suite struct MeasureL1Tests {
    @Test func testCrossSubdirHardLinksExternalLinksAndSymlinks() throws {
        let h = TempHome()
        h.file("tree/a/shared.bin", bytes: 200_000)
        h.dir("tree/b")
        try FileManager.default.linkItem(at: h.path("tree/a/shared.bin"), to: h.path("tree/b/shared.bin"))

        h.file("tree/ext.bin", bytes: 200_000)
        h.dir("outside")
        try FileManager.default.linkItem(at: h.path("tree/ext.bin"), to: h.path("outside/ext.bin"))

        h.file("tree/own.bin", bytes: 50_000)
        h.file("big/huge.bin", bytes: 500_000)
        try FileManager.default.createSymbolicLink(at: h.path("tree/link"), withDestinationURL: h.path("big"))

        let m = Measure.measure(h.path("tree"))
        // 仅计入 shared(200K 一次) + own(50K)；ext 不计入，symlink 不跟随
        XCTAssertGreaterThanOrEqual(m.bytes, 250_000)
        XCTAssertLessThan(m.bytes, 350_000)
        XCTAssertFalse(m.unreadable)
        XCTAssertFalse(m.containsKeypair)
    }

    @Test func testUnreadableDirectoryAndKeypairDetection() {
        let h = TempHome()
        h.file("locked/sub/secret.bin", bytes: 8_000)
        let sub = h.path("locked/sub")
        XCTAssertEqual(chmod(sub.path, 0), 0)
        defer { _ = chmod(sub.path, 0o755) }

        let unreadable = Measure.measure(h.path("locked"))
        XCTAssertTrue(unreadable.unreadable)

        h.file("with-key/nested/deploy-keypair.json", text: "[1,2,3]")
        h.file("plain/nested/config.json", text: "{}")
        XCTAssertTrue(Measure.measure(h.path("with-key")).containsKeypair)
        XCTAssertFalse(Measure.measure(h.path("plain")).containsKeypair)
    }

    @Test func testStopIfModifiedAfterCompleteAndFreshEarlyExit() {
        let h = TempHome()
        h.file("d/sub1/old1.bin", bytes: 16_000)
        h.file("d/sub2/old2.bin", bytes: 16_000)
        h.age("d", daysAgo: 10)
        let cutoff = h.now.addingTimeInterval(-5 * 86400)

        if case .complete(let m) = Measure.scan(h.path("d"), stopIfModifiedAfter: cutoff) {
            XCTAssertGreaterThanOrEqual(m.bytes, 32_000)
        } else {
            Issue.record("全部文件早于 cutoff 时应返回 .complete")
        }

        h.file("d/sub2/new.bin", bytes: 4_000)
        h.age("d/sub2/new.bin", daysAgo: 1)
        // 把根目录设回旧时间，确保早停是由深层新文件触发
        try! FileManager.default.setAttributes([.modificationDate: h.now.addingTimeInterval(-10 * 86400)], ofItemAtPath: h.path("d").path)

        if case .fresh(let latest) = Measure.scan(h.path("d"), stopIfModifiedAfter: cutoff) {
            XCTAssertGreaterThan(latest, cutoff)
        } else {
            Issue.record("遇到新文件时应早停返回 .fresh")
        }
    }
}

// MARK: - L2: ScanMode.cleanup

@Suite struct ScanModeCleanupL2Tests {
    @Test func testCleanupModeSkipsDisabledBigItemsKeepAIAndFreshAppCaches() {
        let h = TempHome()
        h.file(".codex/visualizations/old.png", bytes: 16_000)
        h.file(".codex/thread_history_1.sqlite", bytes: 16_000)
        h.file("Library/Caches/com.openai.chat/cache.bin", bytes: 16_000)
        h.file("Library/Caches/com.example.fresh/data.bin", bytes: 16_000)
        h.file("Library/Caches/com.example.stale/data.bin", bytes: 16_000)
        h.age(".codex", daysAgo: 40)
        h.age("Library/Caches/com.openai.chat", daysAgo: 10)
        h.age("Library/Caches/com.example.fresh", daysAgo: 1)
        h.age("Library/Caches/com.example.stale", daysAgo: 10)

        let rules: Set<RuleID> = [.artifacts, .bigItems, .appCaches]
        let displayed = scanRules(h, rules, mode: .display, includeDisabled: true)
        XCTAssertEqual(displayed.count, 5)

        let cleanup = scanRules(h, rules, mode: .cleanup, includeDisabled: true)
        XCTAssertEqual(cleanup.map(\.url.lastPathComponent), ["com.example.stale"])
        XCTAssertTrue(cleanup[0].isDelete)
    }

    @Test func testCleanupModePreservesBlockedByProcessWithNonZeroBytes() {
        let h = TempHome()
        h.file("Projects/app/package.json", text: "{}")
        h.file("Projects/app/.next/blob.bin", bytes: 32_000)
        h.age("Projects/app/.next", daysAgo: 10)

        h.file("Library/Caches/Codex/Default/Cache/data.bin", bytes: 32_000)
        h.age("Library/Caches/Codex", daysAgo: 10)

        let probe = MockProbe(inUse: { _, _ in true }, appRunning: { _ in true })
        let cleanup = scanRules(h, [.buildCaches, .appCaches], probe: probe, mode: .cleanup)

        XCTAssertEqual(Set(cleanup.map(\.url.lastPathComponent)), [".next", "Cache"])
        for c in cleanup {
            XCTAssertFalse(c.isDelete)
            XCTAssertTrue(c.blockedByProcess)
            XCTAssertGreaterThanOrEqual(c.bytes, 32_000)
        }
    }
}

// MARK: - L3: DirCache

@Suite struct DirCacheL3Tests {
    @Test func testSaveLoadRoundTripLookupAndMtimeMiss() throws {
        let h = TempHome()
        // 选用系统只读目录，确保测试期间无 FSEvents 写入干扰且无外部硬链接
        let target = URL(fileURLWithPath: "/usr/share/misc")
        let cacheFile = h.path("store/dir-cache.bin")

        let cache = DirCache.load(from: cacheFile, roots: [target])
        let measured = Measure.measure(target, cache: cache)
        XCTAssertGreaterThan(measured.bytes, 0)
        cache.save(to: cacheFile)

        let reloaded = DirCache.load(from: cacheFile, roots: [target])
        let st = try statOf(target)
        let mSec = Int64(st.st_mtimespec.tv_sec), mNsec = Int32(st.st_mtimespec.tv_nsec)

        let hit = try XCTUnwrap(reloaded.lookup(dev: st.st_dev, ino: st.st_ino, dirMtimeSec: mSec, dirMtimeNsec: mNsec, path: target.path))
        XCTAssertEqual(hit.bytes, measured.bytes)
        XCTAssertNil(reloaded.lookup(dev: st.st_dev, ino: st.st_ino, dirMtimeSec: mSec + 1, dirMtimeNsec: mNsec, path: target.path))
        XCTAssertNil(reloaded.lookup(dev: st.st_dev, ino: st.st_ino, dirMtimeSec: mSec, dirMtimeNsec: mNsec + 1, path: target.path))
    }

    @Test func testCorruptTruncatedAndBadMagicFallbackToEmpty() throws {
        let h = TempHome()
        let root = h.dir("target")
        let validFile = h.path("store/valid.bin")
        let cache = DirCache.load(from: validFile, roots: [root])
        cache.store(CachedDir(dev: 1, ino: 2, dirMtimeSec: 100, dirMtimeNsec: 0, bytes: 4096, latest: 100, flags: 0, path: root.path))
        cache.save(to: validFile)
        let validData = try Data(contentsOf: validFile)

        var badMagic = validData
        badMagic.replaceSubrange(0..<4, with: Data("XXXX".utf8))
        let truncated = Data(validData.prefix(20))
        var trailingGarbage = validData
        trailingGarbage.append(0xFF)

        for (i, payload) in [badMagic, truncated, trailingGarbage].enumerated() {
            let file = h.path("store/bad-\(i).bin")
            try payload.write(to: file)
            let loaded = DirCache.load(from: file, roots: [root])
            XCTAssertEqual(loaded.count, 0, "corrupt case \(i) should fall back to empty cache")
        }
    }

    @Test func testInvalidateSelfAncestorsExternalLinksAndRecursiveSubtree() {
        let cache = DirCache()
        func put(_ ino: ino_t, _ path: String, flags: UInt8 = 0) {
            cache.store(CachedDir(dev: 1, ino: ino, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: flags, path: path))
        }
        func exists(_ ino: ino_t, _ path: String) -> Bool {
            cache.lookup(dev: 1, ino: ino, dirMtimeSec: 10, dirMtimeNsec: 0, path: path) != nil
        }

        put(1, "/a")
        put(2, "/a/b")
        put(3, "/a/b/c")
        put(4, "/other")
        put(5, "/ext", flags: CachedDir.flagExternalLinks)
        put(6, "/tree")
        put(7, "/tree/sub")
        put(8, "/tree/sub/deep")
        put(9, "/tree-other")

        cache.invalidate(path: "/a/b/c")
        XCTAssertFalse(exists(1, "/a"))
        XCTAssertFalse(exists(2, "/a/b"))
        XCTAssertFalse(exists(3, "/a/b/c"))
        XCTAssertFalse(exists(5, "/ext"))
        XCTAssertTrue(exists(4, "/other"))
        XCTAssertTrue(exists(6, "/tree"))

        cache.invalidate(path: "/tree", recursive: true)
        XCTAssertFalse(exists(6, "/tree"))
        XCTAssertFalse(exists(7, "/tree/sub"))
        XCTAssertFalse(exists(8, "/tree/sub/deep"))
        XCTAssertTrue(exists(4, "/other"))
        XCTAssertTrue(exists(9, "/tree-other"))
    }

    @Test func testPathCheckUnreadableRejectRenameInvalidateAndRootPruning() {
        // 1) lookup 校验 path；store 拒绝 flagUnreadable；改名后递归失效原路径及子条目
        let cache = DirCache()
        cache.store(CachedDir(dev: 1, ino: 10, dirMtimeSec: 50, dirMtimeNsec: 7, bytes: 512, latest: 50, flags: 0, path: "/work/old"))
        cache.store(CachedDir(dev: 1, ino: 11, dirMtimeSec: 50, dirMtimeNsec: 7, bytes: 256, latest: 50, flags: 0, path: "/work/old/child"))
        cache.store(CachedDir(dev: 1, ino: 12, dirMtimeSec: 50, dirMtimeNsec: 7, bytes: 128, latest: 50, flags: 0, path: "/work/old-sibling"))
        cache.store(CachedDir(dev: 1, ino: 13, dirMtimeSec: 50, dirMtimeNsec: 7, bytes: 64, latest: 50, flags: CachedDir.flagUnreadable, path: "/work/locked"))

        XCTAssertNotNil(cache.lookup(dev: 1, ino: 10, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/old"))
        XCTAssertNil(cache.lookup(dev: 1, ino: 10, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/renamed"))
        XCTAssertNil(cache.lookup(dev: 1, ino: 13, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/locked"))

        cache.invalidate(path: "/work/old", recursive: true)
        XCTAssertNil(cache.lookup(dev: 1, ino: 10, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/old"))
        XCTAssertNil(cache.lookup(dev: 1, ino: 11, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/old/child"))
        XCTAssertNotNil(cache.lookup(dev: 1, ino: 12, dirMtimeSec: 50, dirMtimeNsec: 7, path: "/work/old-sibling"))

        // 2) DirCache.load 传入子集 roots 时自动裁剪不在监控根覆盖范围内或跨卷的旧条目
        let h = TempHome()
        let keptRoot = URL(fileURLWithPath: "/usr/share/misc")
        let droppedRoot = URL(fileURLWithPath: "/usr/share/tabset")
        var st = stat()
        XCTAssertEqual(lstat(keptRoot.path, &st), 0)
        let dev = st.st_dev
        let cacheFile = h.path("store/prune.bin")

        let writer = DirCache.load(from: cacheFile, roots: [keptRoot, droppedRoot])
        writer.store(CachedDir(dev: dev, ino: 21, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: 0, path: keptRoot.path))
        writer.store(CachedDir(dev: dev, ino: 22, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: 0, path: keptRoot.path + "/sub"))
        writer.store(CachedDir(dev: dev, ino: 23, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: 0, path: droppedRoot.path))
        writer.store(CachedDir(dev: dev, ino: 24, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: 0, path: keptRoot.path + "-other"))
        writer.store(CachedDir(dev: dev &+ 1, ino: 25, dirMtimeSec: 10, dirMtimeNsec: 0, bytes: 100, latest: 10, flags: 0, path: keptRoot.path + "/other-vol"))
        writer.save(to: cacheFile)

        let subset = DirCache.load(from: cacheFile, roots: [keptRoot])
        XCTAssertNotNil(subset.lookup(dev: dev, ino: 21, dirMtimeSec: 10, dirMtimeNsec: 0, path: keptRoot.path))
        XCTAssertNotNil(subset.lookup(dev: dev, ino: 22, dirMtimeSec: 10, dirMtimeNsec: 0, path: keptRoot.path + "/sub"))
        XCTAssertNil(subset.lookup(dev: dev, ino: 23, dirMtimeSec: 10, dirMtimeNsec: 0, path: droppedRoot.path))
        XCTAssertNil(subset.lookup(dev: dev, ino: 24, dirMtimeSec: 10, dirMtimeNsec: 0, path: keptRoot.path + "-other"))
        XCTAssertNil(subset.lookup(dev: dev &+ 1, ino: 25, dirMtimeSec: 10, dirMtimeNsec: 0, path: keptRoot.path + "/other-vol"))
    }
}

// MARK: - Mole P0 #1: AI 精准缓存叶 + SingletonLock

@Suite struct MoleAIToolLeafCacheTests {
    @Test func testCoversAllAIToolsAndExcludesSensitiveState() {
        let h = TempHome()
        let expectedLeaves = [
            "Library/Caches/Codex/Default/Cache",
            "Library/Caches/Codex/Default/Partitions/p1/Code Cache",
            "Library/Application Support/Antigravity/Cache",
            ".gemini/antigravity-browser-profile/Default/Cache",
            "Library/Application Support/Claude/GPUCache",
            ".cache/chrome-devtools-mcp/chrome-profile/Code Cache",
        ]
        for leaf in expectedLeaves {
            h.file("\(leaf)/blob.bin", bytes: 8_000)
            h.age(leaf, daysAgo: 5)
        }
        // 敏感登录态绝不可进入候选
        h.file("Library/Caches/Codex/Default/Cookies", bytes: 4_000)
        h.file("Library/Caches/Codex/Default/Local Storage/leveldb/001.ldb", bytes: 4_000)
        h.age("Library/Caches/Codex/Default/Cookies", daysAgo: 30)
        h.age("Library/Caches/Codex/Default/Local Storage", daysAgo: 30)

        let c = scanRules(h, [.appCaches])
        let paths = Set(c.map(\.url.path))
        for leaf in expectedLeaves {
            let item = c.first { $0.url.path == h.path(leaf).path }
            XCTAssertNotNil(item, "missing expected leaf: \(leaf)")
            XCTAssertTrue(item?.isDelete == true, "leaf should be deletable: \(leaf)")
            XCTAssertEqual(item?.category, "AI 应用精准缓存")
        }
        XCTAssertFalse(paths.contains { $0.contains("Cookies") || $0.contains("Local Storage") })
    }

    @Test func testProcessAndSingletonLockBlocking() throws {
        // 1) isAppRunning == true -> blockedByProcess
        do {
            let h = TempHome()
            h.file("Library/Caches/Codex/Default/Cache/a.bin", bytes: 8_000)
            h.age("Library/Caches/Codex", daysAgo: 5)
            let c = scanRules(h, [.appCaches], probe: MockProbe(appRunning: { _ in true }))
            XCTAssertEqual(c.count, 1)
            XCTAssertFalse(c[0].isDelete)
            XCTAssertTrue(c[0].blockedByProcess)
        }
        // 2) SingletonLock: 活 PID 阻断 / 死 PID 放行 / 畸形 fail-closed 阻断
        let cases: [(dest: String, alive: Bool, expectDelete: Bool)] = [
            ("myhost-12345", true, false),
            ("myhost-99999", false, true),
            ("malformed-no-pid", false, false),
        ]
        for tc in cases {
            let h = TempHome()
            h.file("Library/Caches/Codex/Default/Cache/a.bin", bytes: 8_000)
            h.age("Library/Caches/Codex", daysAgo: 5)
            try symlink(h.path("Library/Caches/Codex/SingletonLock"), to: tc.dest)
            let probe = MockProbe(processAlive: { _ in tc.alive })
            let c = scanRules(h, [.appCaches], probe: probe)
            XCTAssertEqual(c.count, 1)
            XCTAssertEqual(c[0].isDelete, tc.expectDelete, "lock dest=\(tc.dest)")
            XCTAssertEqual(c[0].blockedByProcess, !tc.expectDelete, "lock dest=\(tc.dest)")
        }
        // 3) SingletonLock 为普通非 symlink 文件 -> fail-closed 保留
        do {
            let h = TempHome()
            h.file("Library/Caches/Codex/Default/Cache/a.bin", bytes: 8_000)
            h.file("Library/Caches/Codex/SingletonLock", text: "regular-file-lock")
            h.age("Library/Caches/Codex", daysAgo: 5)
            let probe = MockProbe(processAlive: { _ in false })
            XCTAssertTrue(ChromiumGuard.hasLiveSingletonLock(in: h.path("Library/Caches/Codex"), probe: probe))
            let c = scanRules(h, [.appCaches], probe: probe)
            XCTAssertEqual(c.count, 1)
            XCTAssertFalse(c[0].isDelete)
            XCTAssertTrue(c[0].blockedByProcess)
        }
    }
}

// MARK: - Mole P0 #2: Chromium code_sign_clone 5 重守卫

@Suite struct MoleCodeSignCloneTests {
    @discardableResult
    private func makeClone(_ h: TempHome, outerBundleID: String = "com.google.Chrome",
                           appName: String = "Google Chrome.app.bundle",
                           plistBundleID: String = "com.google.Chrome",
                           execName: String = "Google Chrome",
                           execIsSymlink: Bool = false,
                           extraEntry: String? = nil,
                           ageHours: Double = 96) throws -> URL {
        let cloneRel = "varfolders/ab/cd/X/\(outerBundleID).code_sign_clone/code_sign_clone.xyz"
        let appRel = "\(cloneRel)/\(appName)"
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>\(plistBundleID)</string>
          <key>CFBundleExecutable</key><string>\(execName)</string>
        </dict></plist>
        """
        h.file("\(appRel)/Contents/Info.plist", text: plist)
        if execIsSymlink {
            h.file("outside-bin", bytes: 4_000)
            try symlink(h.path("\(appRel)/Contents/MacOS/\(execName)"), to: h.path("outside-bin").path)
        } else {
            h.file("\(appRel)/Contents/MacOS/\(execName)", bytes: 64_000)
        }
        if let extraEntry { h.file("\(cloneRel)/\(extraEntry)", bytes: 100) }
        h.age(cloneRel, daysAgo: ageHours / 24.0)
        return h.path(cloneRel)
    }

    @Test func testValidCodeSignClonePassesAllFiveGuards() throws {
        let h = TempHome()
        let clone = try makeClone(h)
        let probe = MockProbe(appRunning: { _ in false }, openHandle: { _ in false })
        let c = scanRules(h, [.appCaches], probe: probe, tempCachesRoot: h.path("varfolders"))
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c[0].url.path, clone.path)
        XCTAssertTrue(c[0].isDelete)
        XCTAssertEqual(c[0].minDepth, 4)
        XCTAssertEqual(c[0].category, "浏览器签名副本")
    }

    @Test func testCodeSignCloneFailClosedGuards() throws {
        // 1) 浏览器运行中
        do {
            let h = TempHome(); try makeClone(h)
            let c = scanRules(h, [.appCaches], probe: MockProbe(appRunning: { _ in true }), tempCachesRoot: h.path("varfolders"))
            XCTAssertEqual(c.count, 1); XCTAssertFalse(c[0].isDelete); XCTAssertTrue(c[0].blockedByProcess)
        }
        // 2) hasOpenFileHandle == nil (fail-closed)
        do {
            let h = TempHome(); try makeClone(h)
            let c = scanRules(h, [.appCaches], probe: MockProbe(openHandle: { _ in nil }), tempCachesRoot: h.path("varfolders"))
            XCTAssertEqual(c.count, 1); XCTAssertFalse(c[0].isDelete); XCTAssertFalse(c[0].blockedByProcess)
        }
        // 3) hasOpenFileHandle == true
        do {
            let h = TempHome(); try makeClone(h)
            let c = scanRules(h, [.appCaches], probe: MockProbe(openHandle: { _ in true }), tempCachesRoot: h.path("varfolders"))
            XCTAssertEqual(c.count, 1); XCTAssertFalse(c[0].isDelete); XCTAssertTrue(c[0].blockedByProcess)
        }
        // 4) 非白名单包名
        do {
            let h = TempHome(); try makeClone(h, outerBundleID: "com.evil.Browser", plistBundleID: "com.evil.Browser")
            let c = scanRules(h, [.appCaches], tempCachesRoot: h.path("varfolders"))
            XCTAssertEqual(c, [])
        }
        // 5) 目录内有多个子项
        do {
            let h = TempHome(); try makeClone(h, extraEntry: "unexpected.txt")
            let c = scanRules(h, [.appCaches], tempCachesRoot: h.path("varfolders"))
            XCTAssertEqual(c.deletable, [])
            XCTAssertEqual(scanRules(h, [.appCaches], mode: .cleanup, tempCachesRoot: h.path("varfolders")), [])
        }
        // 6) CFBundleIdentifier 与目录不匹配
        do {
            let h = TempHome(); try makeClone(h, plistBundleID: "com.brave.Browser")
            XCTAssertEqual(scanRules(h, [.appCaches], tempCachesRoot: h.path("varfolders")).deletable, [])
        }
        // 7) 可执行文件是 symlink
        do {
            let h = TempHome(); try makeClone(h, execIsSymlink: true)
            XCTAssertEqual(scanRules(h, [.appCaches], tempCachesRoot: h.path("varfolders")).deletable, [])
        }
        // 8) 未满 1 小时（即使 idleDays 配置极小，仍强制 >= 1 小时下限）
        do {
            let h = TempHome(); try makeClone(h, ageHours: 0.5)
            var config = Config(); config.idleDays = 0.01
            XCTAssertEqual(scanRules(h, [.appCaches], config: config, tempCachesRoot: h.path("varfolders")).deletable, [])
        }
    }
}

// MARK: - Mole P0 #3: Homebrew + appCaches 加固

@Suite struct MoleHomebrewAndAppCachesTests {
    @Test func testPackageCachesIncludesHomebrewDownloadsAndCaskNeverApi() {
        let h = TempHome()
        h.file("Library/Caches/Homebrew/downloads/a.tar.gz", bytes: 40_000)
        h.file("Library/Caches/Homebrew/Cask/app.dmg", bytes: 40_000)
        h.file("Library/Caches/Homebrew/api/formula.jws.json", bytes: 40_000)

        var config = Config()
        config.packageCaches.totalCapGB = 0.00001 // 10KB 触发删除
        let c = scanRules(h, [.packageCaches], config: config)
        let names = Set(c.deletable.map(\.url.lastPathComponent))
        XCTAssertEqual(names, ["downloads", "Cask"])
        XCTAssertFalse(c.contains { $0.url.path.contains("/Homebrew/api") })
    }

    @Test func testAppCachesSkipsExactDirsEDRPrefixesCaseInsensitivelyAndLiveLock() throws {
        let h = TempHome()
        let skipped = ["Homebrew", "Google", "Codex", "com.crowdstrike.falcon", "COM.JAMF.DAEMON"]
        for dir in skipped {
            h.file("Library/Caches/\(dir)/data.bin", bytes: 8_000)
            h.age("Library/Caches/\(dir)", daysAgo: 10)
        }
        h.file("Library/Caches/com.example.locked/data.bin", bytes: 8_000)
        h.age("Library/Caches/com.example.locked", daysAgo: 10)
        let lockURL = h.path("Library/Caches/com.example.locked/SingletonLock")
        try symlink(lockURL, to: "mac-5555")
        let oldDate = h.now.addingTimeInterval(-10 * 86400)
        agePathNoFollow(lockURL, to: oldDate)
        agePathNoFollow(h.path("Library/Caches/com.example.locked"), to: oldDate)

        h.file("Library/Caches/com.example.stale/data.bin", bytes: 8_000)
        h.age("Library/Caches/com.example.stale", daysAgo: 10)

        let probe = MockProbe(processAlive: { $0 == 5555 })
        let c = scanRules(h, [.appCaches], probe: probe)
        XCTAssertEqual(Set(c.map(\.url.lastPathComponent)), ["com.example.locked", "com.example.stale"])
        let locked = try XCTUnwrap(c.named("com.example.locked"))
        XCTAssertFalse(locked.isDelete)
        XCTAssertTrue(locked.blockedByProcess)
        XCTAssertTrue(c.named("com.example.stale")?.isDelete == true)
    }
}

// MARK: - Mole P0 #4: AI Agent 旧版本二进制修剪

@Suite struct MoleAgentVersionPruneTests {
    @Test func testClaudeDesktopPrunesOldVersionsProtectsSessionsAndFailClosed() {
        // 正常修剪 + 保护 claude-code-sessions + 应用运行中阻断
        let h = TempHome()
        let base = "Library/Application Support/Claude"
        h.file("\(base)/claude-code-vm/.sdk-version", text: "2.0.0\n")
        for v in ["2.0.0", "1.9.0", "1.8.0", "1.7.0"] {
            h.file("\(base)/claude-code/\(v)/claude", bytes: 8_000)
        }
        h.file("\(base)/claude-code-sessions/1.0.0/session.json", bytes: 8_000)

        let idle = scanRules(h, [.agentTemp])
        XCTAssertEqual(Set(idle.deletable.map(\.url.lastPathComponent)), ["1.8.0", "1.7.0"])
        XCTAssertEqual(Set(idle.filter { !$0.isDelete }.map(\.url.lastPathComponent)), ["2.0.0", "1.9.0"])
        XCTAssertFalse(idle.contains { $0.url.path.contains("claude-code-sessions") })

        let running = scanRules(h, [.agentTemp], probe: MockProbe(appRunning: { _ in true }))
        XCTAssertEqual(running.deletable, [])
        let blockedNames = Set(running.filter(\.blockedByProcess).map(\.url.lastPathComponent))
        XCTAssertEqual(blockedNames, ["1.8.0", "1.7.0"])

        // 缺失 .sdk-version 时 fail-closed 一个不删
        let hMissing = TempHome()
        for v in ["2.0.0", "1.9.0", "1.8.0"] {
            hMissing.file("\(base)/claude-code/\(v)/claude", bytes: 8_000)
        }
        XCTAssertEqual(scanRules(hMissing, [.agentTemp]), [])
    }

    @Test func testClaudeCLISymlinkAndRunningCommandProtection() throws {
        let h = TempHome()
        for v in ["2.1.0", "2.0.0", "1.5.0", "1.4.0"] {
            h.file(".local/share/claude/versions/\(v)", bytes: 8_000)
        }
        try symlink(h.path(".local/bin/claude"), to: h.path(".local/share/claude/versions/2.1.0").path)

        let probe = MockProbe(commands: { [h.path(".local/share/claude/versions/1.5.0").path + " --chat"] })
        let c = scanRules(h, [.agentTemp], probe: probe)
        XCTAssertEqual(c.deletable.map(\.url.lastPathComponent), ["1.4.0"])
        let inUse = try XCTUnwrap(c.named("1.5.0"))
        XCTAssertFalse(inUse.isDelete)
        XCTAssertTrue(inUse.blockedByProcess)

        // ~/.local/bin/claude 非 symlink 时 fail-closed
        let hPlain = TempHome()
        for v in ["2.1.0", "2.0.0", "1.4.0"] {
            hPlain.file(".local/share/claude/versions/\(v)", bytes: 8_000)
        }
        hPlain.file(".local/bin/claude", bytes: 1_000)
        XCTAssertEqual(scanRules(hPlain, [.agentTemp]), [])
    }

    @Test func testAgentBrowserKeepsNewestTwoChromeVersions() {
        let h = TempHome()
        for v in ["chrome-130.0.1", "chrome-129.0.1", "chrome-128.0.1", "chrome-127.0.1"] {
            h.file(".agent-browser/browsers/\(v)/bin", bytes: 8_000)
        }
        let c = scanRules(h, [.agentTemp])
        XCTAssertEqual(Set(c.deletable.map(\.url.lastPathComponent)), ["chrome-128.0.1", "chrome-127.0.1"])
        XCTAssertEqual(Set(c.filter { !$0.isDelete }.map(\.url.lastPathComponent)), ["chrome-130.0.1", "chrome-129.0.1"])
    }

    @Test func testOldAgentVersionsNilCommandsBrokenSymlinkAndDualSymlinks() throws {
        // 1) runningCommands() == nil -> fail-closed 全部阻断不删
        do {
            let h = TempHome()
            for v in ["2.1.0", "2.0.0", "1.4.0"] {
                h.file(".local/share/claude/versions/\(v)", bytes: 8_000)
            }
            try symlink(h.path(".local/bin/claude"), to: h.path(".local/share/claude/versions/2.1.0").path)
            let c = scanRules(h, [.agentTemp], probe: MockProbe(commands: { nil }))
            XCTAssertEqual(c.deletable, [])
            let blocked = try XCTUnwrap(c.named("1.4.0"))
            XCTAssertFalse(blocked.isDelete)
            XCTAssertTrue(blocked.blockedByProcess)
        }

        // 2) cursor-agent 断裂软链 -> fail-closed 一个不删
        do {
            let h = TempHome()
            for v in ["2.1.0", "2.0.0", "1.9.0"] {
                h.file(".local/share/cursor-agent/versions/\(v)/agent", bytes: 8_000)
            }
            try symlink(h.path(".local/bin/cursor-agent"), to: h.path(".local/share/cursor-agent/versions/9.9.9").path)
            XCTAssertEqual(scanRules(h, [.agentTemp]), [])
        }

        // 3) cursor-agent 双软链指向两个不同版本 -> 两个激活版本全部保护
        do {
            let h = TempHome()
            for v in ["2.3.0", "2.2.0", "2.1.0", "1.8.0"] {
                h.file(".local/share/cursor-agent/versions/\(v)/agent", bytes: 8_000)
            }
            try symlink(h.path(".local/bin/cursor-agent"), to: h.path(".local/share/cursor-agent/versions/2.3.0").path)
            try symlink(h.path(".local/share/cursor-agent/current"), to: h.path(".local/share/cursor-agent/versions/2.1.0").path)
            let c = scanRules(h, [.agentTemp])
            XCTAssertEqual(c.named("2.3.0")?.isDelete, false)
            XCTAssertEqual(c.named("2.1.0")?.isDelete, false)
            XCTAssertEqual(c.named("1.8.0")?.isDelete, true)
        }
    }
}

// MARK: - Mole P0 #5: 多项目根 + 现代安全构建缓存 + keypair 保护 + Claude worktrees

@Suite struct MoleProjectRootsAndBuildCacheTests {
    @Test func testEffectiveProjectRootsAutoDiscoveryAndStorageNoDoubleCount() {
        let h = TempHome()
        h.file("Projects/a/main.swift", bytes: 100_000)
        h.file("Documents/Projects/b/package.json", text: "{}")
        h.file("Documents/Projects/b/.next/blob.bin", bytes: 200_000)
        h.file("Documents/Codex/c/package.json", text: "{}")
        h.file("Documents/Codex/c/.turbo/blob.bin", bytes: 150_000)
        h.file("Documents/notes.pdf", bytes: 80_000)
        h.age("Documents", daysAgo: 10)

        let defaultCfg = Config()
        XCTAssertEqual(defaultCfg.effectiveProjectRoots(env: h.env()),
                       ["~/Projects", "~/Documents/Projects", "~/Documents/Codex"])
        XCTAssertEqual(Set(scanRules(h, [.buildCaches], config: defaultCfg).deletable.map(\.url.lastPathComponent)),
                       [".next", ".turbo"])

        var customCfg = Config()
        customCfg.projectRoots = ["~/Code"]
        XCTAssertEqual(customCfg.effectiveProjectRoots(env: h.env()), ["~/Code"])
        XCTAssertEqual(scanRules(h, [.buildCaches], config: customCfg), [])

        let volumes = VolumeUsage(total: 10_000_000, dataUsed: 5_000_000, system: 0, preboot: 0, recovery: 0, vm: 0)
        let report = StorageReport.build(env: h.env(), candidates: [], volumes: volumes,
                                         applications: [], systemPaths: [], tempDirs: [], config: defaultCfg)
        let projects = report.areas.first { $0.id == "projects" }!
        let personal = report.areas.first { $0.id == "personal" }!
        XCTAssertGreaterThanOrEqual(projects.bytes, 450_000)
        XCTAssertGreaterThanOrEqual(personal.bytes, 80_000)
        XCTAssertLessThan(personal.bytes, 150_000) // 不重复计入 Documents/Projects 与 Documents/Codex
    }

    @Test func testModernJSCachesAndSwiftPMBuildSubdirs() {
        let h = TempHome()
        // 有 package.json 的现代 JS 缓存可清
        h.file("Projects/web/package.json", text: "{}")
        for dir in [".turbo", ".nuxt", ".expo"] {
            h.file("Projects/web/\(dir)/artifact.bin", bytes: 8_000)
        }
        // 无 package.json 的同名目录不碰
        h.file("Projects/plain/.turbo/artifact.bin", bytes: 8_000)
        h.file("Projects/plain/.expo/artifact.bin", bytes: 8_000)

        // SwiftPM: 仅清理构建产物，绝不动 checkouts / repositories
        h.file("Projects/pkg/Package.swift", text: "// swift-tools-version: 5.9")
        h.file("Projects/pkg/.build/out/o.bin", bytes: 8_000)
        h.file("Projects/pkg/.build/arm64-apple-macosx/debug/app", bytes: 8_000)
        h.file("Projects/pkg/.build/checkouts/dep/src.swift", bytes: 8_000)
        h.file("Projects/pkg/.build/repositories/dep.git/HEAD", bytes: 8_000)

        h.age("Projects", daysAgo: 10)
        let c = scanRules(h, [.buildCaches])
        let deletableNames = Set(c.deletable.map(\.url.lastPathComponent))
        XCTAssertEqual(deletableNames, [".turbo", ".nuxt", ".expo", "out", "arm64-apple-macosx"])
        XCTAssertFalse(c.contains { $0.url.path.contains("/plain/") })
        XCTAssertFalse(c.contains { $0.url.path.contains("/checkouts") || $0.url.path.contains("/repositories") })
    }

    @Test func testKeypairInBuildCacheIsProtected() {
        let h = TempHome()
        h.file("Projects/wallet/package.json", text: "{}")
        h.file("Projects/wallet/.next/deploy-keypair.json", text: "[1,2,3]")
        h.age("Projects/wallet/.next", daysAgo: 30)

        let c = scanRules(h, [.buildCaches])
        XCTAssertEqual(c.count, 1)
        XCTAssertFalse(c[0].isDelete)
        XCTAssertTrue(c[0].reason.contains("keypair"))
    }

    @Test func testClaudeWorktreesIncludedInWorkCopies() {
        let h = TempHome()
        h.file("Projects/repo/README.md", text: "hi\n")
        h.git("init", "-q", in: "Projects/repo")
        h.git("add", "README.md", in: "Projects/repo")
        h.git("commit", "-q", "-m", "init", in: "Projects/repo")

        h.dir(".claude/worktrees/repo")
        let wt = h.path(".claude/worktrees/repo/wt1")
        h.git("worktree", "add", "-q", "-b", "feat", wt.path, in: "Projects/repo")
        h.age(".claude/worktrees/repo/wt1", daysAgo: 20)

        var config = Config()
        config.workCopies.enabled = true
        let c = scanRules(h, [.workCopies], config: config)
        XCTAssertEqual(c.deletable.map(\.url.path), [wt.path])
        XCTAssertEqual(c.deletable.first?.postDelete, .pruneWorktrees(mainRepository: h.path("Projects/repo")))
    }
}

// MARK: - 额外边界：@Default Codable & LiveProcessSystem.openFilesHolding

@Suite struct ConfigDefaultCodableTests {
    @Test func testNullFallsBackToDefaultAndWrongTypeThrows() throws {
        let h = TempHome()
        let defaults = Config()

        let partialNull = h.file("null-config.json", text: """
        {"idleDays": null, "lowSpaceGB": 150, "appCaches": {"keepAITools": null, "enabled": false}, "buildCaches": null}
        """)
        let loaded = try Config.load(from: partialNull)
        XCTAssertEqual(loaded.idleDays, defaults.idleDays)
        XCTAssertEqual(loaded.lowSpaceGB, 150)
        XCTAssertEqual(loaded.appCaches.keepAITools, defaults.appCaches.keepAITools)
        XCTAssertFalse(loaded.appCaches.enabled)
        XCTAssertEqual(loaded.buildCaches, defaults.buildCaches)

        let badPayloads = [
            #"{"idleDays": "bad"}"#,
            #"{"appCaches": {"keepAITools": "yes"}}"#,
            #"{"projectRoots": "not-an-array"}"#,
        ]
        for (i, raw) in badPayloads.enumerated() {
            let file = h.file("bad-\(i).json", text: raw)
            XCTAssertThrowsError(try Config.load(from: file), "bad payload \(i) should throw")
        }
    }
}

@Suite struct LiveProcessOpenFilesTests {
    @Test func testOpenFilesHoldingDetectsOpenFDAndClearsAfterClose() throws {
        let h = TempHome()
        let dir = h.dir("held")
        let file = h.file("held/payload.bin", bytes: 1024)

        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: dir.path), false)
        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: file.path), false)

        let fd = open(file.path, O_RDONLY)
        try #require(fd >= 0)
        var closed = false
        defer { if !closed { close(fd) } }

        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: dir.path), true)
        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: file.path), true)

        XCTAssertEqual(close(fd), 0)
        closed = true

        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: dir.path), false)
        XCTAssertEqual(LiveProcessSystem.openFilesHolding(prefix: file.path), false)
    }
}
