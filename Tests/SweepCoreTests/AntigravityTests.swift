import Foundation
import Testing
@testable import SweepCore

/// 在假 home 里搭一个 Antigravity（agy）数据目录：conversations/、brain/、annotations/ 和索引库。
struct AntigravityFixture {
    let h: TempHome
    let rootRel: String

    static func id(_ n: Int) -> String { String(format: "0327c3ba-aa61-4dde-bc64-%012d", n) }

    init(_ h: TempHome, rootRel: String = ".gemini/antigravity", database: Bool = true) {
        self.h = h
        self.rootRel = rootRel
        guard database else { return }
        h.sqlite("\(rootRel)/conversation_summaries.db", """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'CASCADE_RUN_STATUS_IDLE',
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0,
            agent_name TEXT NOT NULL DEFAULT '',
            not_fully_idle INTEGER NOT NULL DEFAULT 0,
            last_modified_time TEXT NOT NULL DEFAULT '',
            last_user_input_time TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE conversation_parents (
            conversation_id TEXT PRIMARY KEY,
            parent_id TEXT NOT NULL
        );
        CREATE TABLE conversations_fts (
            conversation_id TEXT,
            archived INTEGER NOT NULL DEFAULT 0
        );
        """)
    }

    private func sqlDate(_ daysAgo: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = h.now.addingTimeInterval(-daysAgo * 86400)
        return formatter.string(from: date).replacingOccurrences(of: "T", with: " ")
    }

    @discardableResult
    func session(
        _ n: Int,
        daysAgo: Double,
        status: String = "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: Bool = false,
        parent: Int? = nil,
        agentName: String = "",
        inDatabase: Bool = true,
        databaseDaysAgo: Double? = nil,
        archivedInFTS: Bool = false,
        archivedInDir: Bool = false,
        withBrain: Bool = true,
        brainDaysAgo: Double? = nil,
        withAnnotation: Bool = true,
        annotationText: String? = nil,
        withEmptyWal: Bool = false,
        walBytes: Int = 0,
        pbFormat: Bool = false
    ) -> String {
        let id = Self.id(n)
        let dir = archivedInDir ? "conversations_archive" : "conversations"
        let convRel = "\(rootRel)/\(dir)/\(id).\(pbFormat ? "pb" : "db")"
        h.file(convRel, bytes: 20_000)
        h.age(convRel, daysAgo: daysAgo)

        if withEmptyWal || walBytes > 0 {
            h.file("\(rootRel)/\(dir)/\(id).db-wal", bytes: walBytes)
            h.file("\(rootRel)/\(dir)/\(id).db-shm", bytes: 4096)
        }

        if withBrain {
            h.file("\(rootRel)/brain/\(id)/.system_generated/logs/transcript.jsonl", text: "{\"step\":0}\n")
            h.file("\(rootRel)/brain/\(id)/scratch/output.bin", bytes: 15_000)
            h.age("\(rootRel)/brain/\(id)", daysAgo: brainDaysAgo ?? daysAgo)
        }

        if withAnnotation || annotationText != nil {
            let text = annotationText ?? "title:\"Conversation \(n)\""
            h.file("\(rootRel)/annotations/\(id).pbtxt", text: text)
            h.age("\(rootRel)/annotations/\(id).pbtxt", daysAgo: daysAgo)
        }

        if inDatabase {
            let modified = sqlDate(databaseDaysAgo ?? daysAgo)
            let parentID = parent.map(Self.id) ?? ""
            let depth = parent == nil ? 0 : 1
            h.sqlite("\(rootRel)/conversation_summaries.db", """
            INSERT INTO conversation_summaries
              (conversation_id, status, parent_conversation_id, nesting_depth, agent_name, not_fully_idle, last_modified_time, last_user_input_time)
            VALUES ('\(id)', '\(status)', '\(parentID)', \(depth), '\(agentName)', \(notFullyIdle ? 1 : 0), '\(modified)', '0001-01-01 00:00:00+00:00');
            """)
            if archivedInFTS {
                h.sqlite("\(rootRel)/conversation_summaries.db",
                         "INSERT INTO conversations_fts (conversation_id, archived) VALUES ('\(id)', 1);")
            }
        }
        return convRel
    }

    func linkParent(child: Int, parent: Int) {
        h.sqlite("\(rootRel)/conversation_summaries.db",
                 "INSERT INTO conversation_parents (conversation_id, parent_id) VALUES ('\(Self.id(child))', '\(Self.id(parent))');")
    }
}

@Suite struct AntigravityConversationTests {
    private func scan(_ h: TempHome, config: Config = Config(), tight: Bool = false) -> [Candidate] {
        let env = h.env()
        return Scanner(config: config, env: env, pins: PinStore(file: env.pinsFile), tight: tight)
            .scan(rules: [.antigravityConversations])
    }

    private func find(_ list: [Candidate], _ n: Int) -> Candidate? {
        let id = AntigravityFixture.id(n)
        return list.first { $0.url.path.contains(id) }
    }

    @Test func idleConversationIsDeletableWithAllCompanionFiles() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        agy.session(1, daysAgo: 12, withEmptyWal: true)
        agy.session(2, daysAgo: 45)
        agy.session(3, daysAgo: 120)

        let c = scan(h)
        #expect(c.deletable.count == 3)
        let first = try #require(find(c, 1))
        #expect(first.category == "7–30 天没更新")
        #expect(first.minDepth == 2)
        #expect(first.root.path == h.path(".gemini/antigravity").path)
        let allNames = ([first.url] + first.extraURLs).map(\.lastPathComponent)
        #expect(allNames.contains("\(AntigravityFixture.id(1)).db"))
        #expect(allNames.contains("\(AntigravityFixture.id(1)).db-wal"))
        #expect(allNames.contains("\(AntigravityFixture.id(1)).db-shm"))
        #expect(allNames.contains(AntigravityFixture.id(1)))
        #expect(allNames.contains("\(AntigravityFixture.id(1)).pbtxt"))
        #expect(find(c, 2)?.category == "30–90 天没更新")
        #expect(find(c, 3)?.category == "90 天以上没更新")

        // 真正清理后，主库、wal/shm、brain 和 annotation 全部一并删除，目录本身保留
        let report = Cleaner(env: h.env()).run(c, dryRun: false)
        #expect(report.errors.isEmpty)
        #expect(!h.exists(".gemini/antigravity/conversations/\(AntigravityFixture.id(1)).db"))
        #expect(!h.exists(".gemini/antigravity/conversations/\(AntigravityFixture.id(1)).db-wal"))
        #expect(!h.exists(".gemini/antigravity/conversations/\(AntigravityFixture.id(1)).db-shm"))
        #expect(!h.exists(".gemini/antigravity/brain/\(AntigravityFixture.id(1))"))
        #expect(!h.exists(".gemini/antigravity/annotations/\(AntigravityFixture.id(1)).pbtxt"))
        #expect(h.exists(".gemini/antigravity/conversations"))
        #expect(h.exists(".gemini/antigravity/brain"))
    }

    @Test func emptyWalAndShmFromReadOnlyOpenDoNotResetIdleClock() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        // 主库 20 天没动，但 .db-shm 和 0 字节 .db-wal 是刚刚只读打开生成的
        agy.session(1, daysAgo: 20, withEmptyWal: true)
        // 主库 20 天没动，但 .db-wal 有真实写入数据（刚刚写的）
        agy.session(2, daysAgo: 20, walBytes: 4096)

        let c = scan(h)
        #expect(try #require(find(c, 1)).isDelete)
        #expect(!(try #require(find(c, 2)).isDelete))
    }

    @Test func runningPinnedAndStarredConversationsAreKept() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        agy.session(1, daysAgo: 90, status: "CASCADE_RUN_STATUS_RUNNING")
        agy.session(2, daysAgo: 90, notFullyIdle: true)
        agy.session(3, daysAgo: 90, annotationText: "title:\"Important\" pinned: true")
        agy.session(4, daysAgo: 90, annotationText: "title:\"Star\" starred:true")
        // 标题里出现 "pinned: true" 不能误判为置顶
        agy.session(5, daysAgo: 90, annotationText: "title:\"Fix pinned: true bug\"")

        let c = scan(h)
        #expect(try #require(find(c, 1)).category == "正在运行")
        #expect(try #require(find(c, 2)).category == "正在运行")
        #expect(try #require(find(c, 3)).category == "Antigravity 里置顶的")
        #expect(try #require(find(c, 4)).category == "Antigravity 里标星的")
        #expect(try #require(find(c, 5)).isDelete)
        #expect(c.deletable.count == 1)
    }

    @Test func archivedConversationIsDeletedAfterQuietPeriod() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        agy.session(1, daysAgo: 4, annotationText: "title:\"Old\" archived: true")
        agy.session(2, daysAgo: 1, annotationText: "title:\"Fresh\" archived: true")
        agy.session(3, daysAgo: 4, archivedInFTS: true)
        agy.session(4, daysAgo: 4, inDatabase: false, archivedInDir: true, pbFormat: true)

        let c = scan(h)
        #expect(try #require(find(c, 1)).isDelete)
        #expect(find(c, 1)?.category == "已归档")
        #expect(!(try #require(find(c, 2)).isDelete))
        #expect(try #require(find(c, 3)).isDelete)
        #expect(try #require(find(c, 4)).isDelete)
    }

    @Test func recentViewTimeInAnnotationKeepsConversation() {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        let recentSecs = Int(h.now.addingTimeInterval(-3600).timeIntervalSince1970)
        agy.session(1, daysAgo: 30, annotationText: "title:\"Viewed\" last_user_view_time:{seconds:\(recentSecs) nanos:0}")
        #expect(scan(h).deletable.isEmpty)
    }

    @Test func subagentsAndSideQuestionsFollowRootConversation() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        // 活跃根对话 + 老旧子 agent + 侧栏分支问题
        agy.session(1, daysAgo: 1, annotationText: "title:\"Main\" side_question_cascade_ids:\"\(AntigravityFixture.id(3))\"")
        agy.session(2, daysAgo: 60, parent: 1, agentName: "browser")
        agy.session(3, daysAgo: 60)
        // 可删根对话 + 子 agent
        agy.session(4, daysAgo: 30)
        agy.session(5, daysAgo: 30, parent: 4, agentName: "research")
        agy.linkParent(child: 5, parent: 4)

        let c = scan(h)
        #expect(!(try #require(find(c, 1)).isDelete))
        #expect(!(try #require(find(c, 2)).isDelete))
        #expect(find(c, 2)?.category == "子 agent（所属对话保留）")
        #expect(!(try #require(find(c, 3)).isDelete))
        #expect(try #require(find(c, 4)).isDelete)
        #expect(try #require(find(c, 5)).isDelete)
        #expect(find(c, 5)?.category == "子 agent 的会话")
    }

    @Test func sweepKeepProtectsBySessionIDAndTranscriptToken() throws {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        let store = PinStore(file: h.env().pinsFile)
        try store.add(label: "按 ID 标记", sessionID: AntigravityFixture.id(1), agent: "antigravity", cwd: nil, now: h.now)
        let tokenPin = try store.add(label: "按标记串标记", sessionID: nil, agent: "antigravity", cwd: nil, now: h.now.addingTimeInterval(-30 * 86400))

        agy.session(1, daysAgo: 40)
        agy.session(2, daysAgo: 20)
        h.file(".gemini/antigravity/brain/\(AntigravityFixture.id(2))/.system_generated/logs/transcript.jsonl",
               text: "{\"out\":\"\(tokenPin.token)\"}\n")
        h.age(".gemini/antigravity/brain/\(AntigravityFixture.id(2))", daysAgo: 20)

        let c = scan(h)
        #expect(c.deletable.isEmpty)
        #expect(find(c, 1)?.category == "已标记")
        #expect(find(c, 2)?.category == "已标记")
        // 标记串被自动绑定回 sessionID
        let bound = try store.all().first { $0.token == tokenPin.token }
        #expect(bound?.sessionID == AntigravityFixture.id(2))
    }

    @Test func corruptDatabaseKeepsEveryAntigravityConversation() {
        let h = TempHome()
        let agy = AntigravityFixture(h, database: false)
        agy.session(1, daysAgo: 200, inDatabase: false)
        h.file(".gemini/antigravity/conversation_summaries.db", text: "corrupt sqlite")

        let c = scan(h)
        #expect(c.count == 1)
        #expect(c.deletable.isEmpty)
        #expect(c[0].category == "无法判断")
    }

    @Test func nonConversationDirectoriesAreNeverTouched() {
        let h = TempHome()
        _ = AntigravityFixture(h)
        h.file(".gemini/antigravity/knowledge/notes.md")
        h.file(".gemini/antigravity/scratch/my-project/main.swift")
        h.file(".gemini/antigravity/builtin/skills/demo/SKILL.md")
        h.file(".gemini/antigravity/conversations_archive/.last-catalog-index.json")
        h.file(".gemini/antigravity/brain/not-a-uuid/data.bin")
        h.age(".gemini/antigravity", daysAgo: 200)

        #expect(scan(h).isEmpty)
    }

    @Test func tightModeNeverSpeedsUpAntigravityConversationDeletion() {
        let h = TempHome()
        let agy = AntigravityFixture(h)
        agy.session(1, daysAgo: 2)
        #expect(scan(h, tight: true).deletable.isEmpty)
    }

    @Test func parsesAntigravitySQLiteDateFormats() {
        #expect(AntigravityIndex.parseDate("2026-11-28 03:10:11.474489+00:00") != nil)
        #expect(AntigravityIndex.parseDate("2026-12-01T13:56:56Z") != nil)
        #expect(AntigravityIndex.parseDate("0001-01-01 00:00:00+00:00") == nil)
        #expect(AntigravityIndex.parseDate("") == nil)
    }

    @Test func antigravityCachesCrashesArtifactsAndSkillsAreRecognized() {
        let h = TempHome()
        h.file("Library/Caches/com.google.antigravity/update.zip", bytes: 40_000)
        h.file("Library/Caches/com.google.antigravity.ShipIt/data.bin", bytes: 4_000)
        h.age("Library/Caches", daysAgo: 30)
        let appCaches = Scanner(config: Config(), env: h.env(), pins: PinStore(file: h.env().pinsFile)).scan(rules: [.appCaches])
        #expect(appCaches.count == 2)
        #expect(appCaches.deletable.isEmpty)
        #expect(appCaches.allSatisfy { $0.reason.contains("AI") })

        h.file(".gemini/antigravity/crashes/dump-1.dmp", bytes: 20_000)
        h.age(".gemini/antigravity/crashes", daysAgo: 10)
        let temp = Scanner(config: Config(), env: h.env(), pins: PinStore(file: h.env().pinsFile)).scan(rules: [.agentTemp])
        #expect(temp.deletable.map(\.url.lastPathComponent) == ["dump-1.dmp"])

        h.file(".gemini/antigravity/browser_recordings/rec.webm", bytes: 30_000)
        h.age(".gemini/antigravity/browser_recordings", daysAgo: 45)
        var config = Config()
        config.artifacts.enabled = true
        let artifacts = Scanner(config: config, env: h.env(), pins: PinStore(file: h.env().pinsFile)).scan(rules: [.artifacts])
        #expect(artifacts.deletable.map(\.url.lastPathComponent) == ["rec.webm"])
    }
}

@Suite struct AntigravityProcessAndOptimizationTests {
    private let me: UInt32 = 501

    private func proc(_ pid: Int32, parent: Int32 = 1, _ command: String, name: String? = nil, exe: String? = nil,
                      tty: String? = nil) -> ProcessEntry {
        let args = command.split(separator: " ").map(String.init)
        let executable = exe ?? args.first ?? ""
        return ProcessEntry(pid: pid, ppid: parent, uid: me, name: name ?? URL(fileURLWithPath: executable).lastPathComponent,
                            executable: executable, arguments: args, startMicros: Int64(pid) * 1000,
                            cpuSeconds: 0, memory: 100 << 20, tty: tty)
    }

    @Test func recognisesAgyCLIAndAntigravityLanguageServerAsAgents() {
        #expect(ProcessSignature.isAgent(proc(10, "/opt/homebrew/bin/agy", tty: "ttys001")))
        #expect(ProcessSignature.isAgent(proc(11, "/Applications/Antigravity.app/Contents/Resources/bin/language_server", name: "language_server")))
        #expect(!ProcessSignature.isAgent(proc(12, "/usr/local/bin/language_server", name: "language_server")))
    }

    @Test func devServerUnderAntigravityLanguageServerIsManaged() {
        let t0 = Date()
        let tree = [
            proc(100, "/Applications/Antigravity.app/Contents/MacOS/Antigravity"),
            proc(101, parent: 100, "/Applications/Antigravity.app/Contents/Resources/bin/language_server", name: "language_server"),
            proc(102, parent: 101, "npm run dev"),
            proc(103, parent: 102, "next-server (v16.0.0)"),
        ]
        var watch = ProcessWatch()
        let snap = ProcessSnapshot(processes: tree, userID: me, selfPID: 99999, launchdPIDs: [], underMemoryPressure: false, ttyInput: [:])
        watch.observe(snap, now: t0)
        let later = t0 + 4 * 3600
        watch.observe(snap, now: later)
        let planned = ProcessPlanner(config: .allOn, now: later).plan(snap, watch: watch)
        #expect(planned.filter(\.isEnd).map(\.root.pid) == [102])
    }

    @Test func orphanReferencingActiveAntigravityBrainIsKept() {
        let t0 = Date()
        let sid = AntigravityFixture.id(7)
        let orphan = proc(200, "bun test /Users/x/.gemini/antigravity/brain/\(sid)/scratch/test.ts")
        var watch = ProcessWatch()
        let snap = ProcessSnapshot(processes: [orphan], userID: me, selfPID: 99999, launchdPIDs: [], underMemoryPressure: false, ttyInput: [:])
        watch.observe(snap, now: t0)
        let later = t0 + 4 * 3600
        watch.observe(snap, now: later)
        let kept = ProcessPlanner(config: .allOn, now: later, antigravityActivity: { root, id in
            #expect(root == "antigravity")
            #expect(id == sid)
            return later - 1800
        }).plan(snap, watch: watch)
        #expect(kept.filter(\.isEnd).isEmpty)
        #expect(kept.first?.reason.contains("Antigravity 会话") == true)
    }

    @Test func gitWorktreeActivityReadsRealGitDir() {
        let h = TempHome()
        h.file("Projects/main/README.md", text: "init")
        h.git("init", "-q", "-b", "main", in: "Projects/main")
        h.git("add", ".", in: "Projects/main")
        h.git("commit", "-q", "-m", "init", in: "Projects/main")
        h.dir("Projects/main-worktrees")
        h.git("worktree", "add", "-q", "-b", "feat", h.path("Projects/main-worktrees/wt1").path, in: "Projects/main")
        h.file("Projects/main-worktrees/wt1/package.json", text: "{}")
        h.file("Projects/main-worktrees/wt1/node_modules/pkg/index.js", bytes: 20_000)
        // 把整个目录（包括工作树和主仓库）老化到 30 天前
        h.age("Projects", daysAgo: 30)
        // 然后只更新真实 gitdir 里的 HEAD（模拟切分支/提交，工作树里的 .git 文件本身不改）
        let head = h.path("Projects/main/.git/worktrees/wt1/HEAD")
        try! FileManager.default.setAttributes([.modificationDate: h.now], ofItemAtPath: head.path)

        let c = Scanner(config: Config(), env: h.env(), pins: PinStore(file: h.env().pinsFile)).scan(rules: [.dependencies])
        #expect(c.deletable.isEmpty)
    }
}
