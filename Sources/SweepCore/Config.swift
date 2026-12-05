import Foundation

public enum Days3: DefaultValue { public static let defaultValue: Double = 3 }; public enum Days7: DefaultValue { public static let defaultValue: Double = 7 }; public enum Days14: DefaultValue { public static let defaultValue: Double = 14 }; public enum Days30: DefaultValue { public static let defaultValue: Double = 30 }
public enum Hours1: DefaultValue { public static let defaultValue: Double = 1 }; public enum Hours3: DefaultValue { public static let defaultValue: Double = 3 }; public enum Hours24: DefaultValue { public static let defaultValue: Double = 24 }; public enum Mins30: DefaultValue { public static let defaultValue: Double = 30 }
public enum GB10: DefaultValue { public static let defaultValue: Double = 10 }; public enum GB20: DefaultValue { public static let defaultValue: Double = 20 }; public enum GB100: DefaultValue { public static let defaultValue: Double = 100 }; public enum GB300: DefaultValue { public static let defaultValue: Double = 300 }
public enum Hour3: DefaultValue { public static let defaultValue = 3 }; public enum DefaultProjectRoots: DefaultValue { public static let defaultValue = ["~/Projects"] }

/// 用户配置。内置路径写在代码里（`builtin…`），配置文件只保存用户额外添加项（`extra…`）。
public struct Config: Codable, Equatable { public init() {}
    public struct BuildCaches: DefaultInitCodable { public init() {}
        @Default<True> public var enabled = true
        @Default<GB10> public var sizeCapGB: Double = 10
    }
    public struct Dependencies: DefaultInitCodable { public init() {}
        @Default<True> public var enabled = true
        @Default<Days14> public var idleDays: Double = 14
    }
    public struct AgentTemp: DefaultInitCodable { public init() {}
        public static let builtinGlobs = ["~/.cache/bnbot-*", "~/Library/Caches/bnbot-*", "~/.gemini/antigravity/crashes/*"]
        @Default<True> public var enabled = true
        @Default<True> public var pruneOldVersions = true
        @Default<EmptyArray<String>> public var extraGlobs: [String] = []
        public var globs: [String] { Self.builtinGlobs + extraGlobs }
    }
    public struct Conversations: DefaultInitCodable { public init() {}
        public static let builtinCodexRoots = ["~/.codex/sessions", "~/.codex/archived_sessions"]
        @Default<True> public var enabled = true
        @Default<Days7> public var idleDays: Double = 7
        @Default<EmptyArray<String>> public var extraCodexRoots: [String] = []
        public var codexRoots: [String] { Self.builtinCodexRoots + extraCodexRoots }
    }
    public struct ClaudeConversations: DefaultInitCodable { public init() {}
        public static let builtinClaudeRoots = ["~/.claude/projects"]
        @Default<True> public var enabled = true
        @Default<Days7> public var idleDays: Double = 7
        @Default<EmptyArray<String>> public var extraClaudeRoots: [String] = []
        public var claudeRoots: [String] { Self.builtinClaudeRoots + extraClaudeRoots }
    }
    public struct AntigravityConversations: DefaultInitCodable { public init() {}
        public static let builtinRoots = ["~/.gemini/antigravity", "~/.gemini/antigravity-ide", "~/.gemini/antigravity-cli"]
        @Default<True> public var enabled = true
        @Default<Days7> public var idleDays: Double = 7
        @Default<EmptyArray<String>> public var extraRoots: [String] = []
        public var roots: [String] { Self.builtinRoots + extraRoots }
    }
    public struct Recordings: DefaultInitCodable { public init() {}
        public static let builtinPaths = ["~/Library/Application Support/Shandianshuo/workspace/history/recordings"]
        @Default<True> public var enabled = true
        @Default<Days7> public var idleDays: Double = 7
        @Default<EmptyArray<String>> public var extraPaths: [String] = []
        public var paths: [String] { Self.builtinPaths + extraPaths }
    }
    public struct PackageCaches: DefaultInitCodable { public init() {}
        // 注意：~/.npm/_npx 与 ~/Library/Caches/Homebrew/api 绝不列进来
        public static let builtinPaths = [
            "~/Library/Caches/Yarn", "~/.npm/_cacache", "~/.cache/uv", "~/Library/Caches/pip", "~/Library/pnpm/store",
            "~/Library/Caches/pnpm", "~/.bun/install/cache", "~/.yarn/berry/cache", "~/.docker/scout",
            "~/Library/Caches/Homebrew/downloads", "~/Library/Caches/Homebrew/Cask",
        ]
        @Default<True> public var enabled = true
        @Default<GB20> public var totalCapGB: Double = 20
        @Default<EmptyArray<String>> public var extraPaths: [String] = []
        public var paths: [String] { Self.builtinPaths + extraPaths }
    }
    public struct AppCaches: DefaultInitCodable { public init() {}
        public static let builtinRoots = ["~/Library/Caches"]
        public static let builtinSkipPrefixes = [
            "com.apple.", "ms-playwright", "Cypress", "com.crowdstrike.", "com.sentinelone.", "com.sentinel-labs.",
            "com.eset.", "com.jamf.", "com.jamfsoftware.", "com.paloaltonetworks.", "com.cisco.anyconnect", "com.cisco.secureclient", "com.alibaba.security.",
        ]
        public static let builtinSkipExact: Set<String> = ["Homebrew", "Google", "Codex"]
        public static let aiToolKeywords = [
            "openai", "chatgpt", "codex", "claude", "anthropic", "bnbot", "clawmoney", "spareai", "manus", "trae", "windsurf", "exafunction", "cursor",
            "todesktop.230313mzl4w4u92", "mmx-agent", "matrix", "gemini", "goose", "opencode", "kimi", "bloop", "codewhisperer", "ccswitch", "superwhisper",
            "wispr", "dayflow", "comet", "doubao", "copilot", "perplexity", "ollama", "lmstudio", "huggingface", "qoder", "grok", "minimax", "deepseek",
            "zoe-desktop", "neo-cli", "beads", "com.meta.endo", "conversationcache", "antigravity", "agy",
        ]
        @Default<True> public var enabled = true
        @Default<True> public var keepAITools = true
        @Default<EmptyArray<String>> public var extraSkipPrefixes: [String] = []
        public var roots: [String] { Self.builtinRoots }
        public var skipPrefixes: [String] { Self.builtinSkipPrefixes + extraSkipPrefixes }
    }
    public struct Artifacts: DefaultInitCodable { public init() {}
        public static let builtinPaths = ["~/.codex/visualizations", "~/.codex/generated_images", "~/.gemini/antigravity/browser_recordings"]
        @Default<False> public var enabled = false
        @Default<Days30> public var idleDays: Double = 30
        @Default<EmptyArray<String>> public var extraPaths: [String] = []
        public var paths: [String] { Self.builtinPaths + extraPaths }
    }
    public struct WorkCopies: DefaultInitCodable { public init() {}
        public static let builtinGlobs = ["~/Projects/*-worktrees/*", "~/Projects/*-build*", "~/.codex/worktrees/*/*", "~/.claude/worktrees/*/*"]
        @Default<False> public var enabled = false
        @Default<Days14> public var idleDays: Double = 14
        @Default<EmptyArray<String>> public var extraGlobs: [String] = []
        public var globs: [String] { Self.builtinGlobs + extraGlobs }
    }
    public struct Processes: DefaultInitCodable { public init() {}
        @Default<False> public var enabled = false
        @Default<True> public var orphans = true
        @Default<True> public var codexTools = true
        @Default<True> public var devServers = true
        @Default<True> public var idleSessions = true
        @Default<Hours1> public var orphanIdleHours: Double = 1
        @Default<Hours3> public var codexToolIdleHours: Double = 3
        @Default<Hours3> public var devServerIdleHours: Double = 3
        @Default<Hours24> public var sessionIdleHours: Double = 24
        @Default<Zero> public var devServerMemoryCapGB: Double = 0
        @Default<Mins30> public var duplicateDevServerIdleMinutes: Double = 30
        @Default<EmptyArray<String>> public var excludes: [String] = []
        public func isEnabled(_ rule: ProcessRule) -> Bool { switch rule { case .orphans: orphans; case .codexTools: codexTools; case .devServers: devServers; case .idleSessions: idleSessions } }
        public func idleHours(_ rule: ProcessRule) -> Double { switch rule { case .orphans: orphanIdleHours; case .codexTools: codexToolIdleHours; case .devServers: devServerIdleHours; case .idleSessions: sessionIdleHours } }
    }
    public enum BigItems { public static let builtin: [(path: String, note: String)] = [
        ("~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", "Docker 的虚拟磁盘。要在 Docker 里清理悬空镜像和构建缓存，直接删会丢掉容器和数据卷"),
        ("~/Library/Application Support/Claude/vm_bundles", "Claude 桌面版本地 agent 模式的虚拟机镜像。不用这个功能可以手动删，下次使用会重新下载"),
        ("~/.codex/thread_history_1.sqlite", "Codex 的对话内容索引。由 Codex 自己维护，不能手工删"),
        ("~/.gemini/antigravity/conversation_summaries.db", "Antigravity 的对话摘要与全文索引库。由 Antigravity 自己维护，不能手工删"),
        ("~/Library/Application Support/BNBot/CodexAppServer/logs_2.sqlite", "BNBot 内嵌 Codex 的调试日志。退出 BNBot 后可以删，会自动重建"),
    ] }
    public static let extraDefaultProjectRoots = ["~/Documents/Projects", "~/Documents/Codex"]
    public static let ruleToggles: [(RuleID, WritableKeyPath<Config, Bool>)] = [
        (.buildCaches, \.buildCaches.enabled), (.dependencies, \.dependencies.enabled), (.workCopies, \.workCopies.enabled), (.agentTemp, \.agentTemp.enabled),
        (.conversations, \.conversations.enabled), (.claudeConversations, \.claudeConversations.enabled), (.antigravityConversations, \.antigravityConversations.enabled),
        (.packageCaches, \.packageCaches.enabled), (.appCaches, \.appCaches.enabled), (.artifacts, \.artifacts.enabled), (.recordings, \.recordings.enabled),
    ]
    @Default<Days3> public var idleDays: Double = 3
    @Default<GB100> public var lowSpaceGB: Double = 100
    @Default<GB300> public var targetFreeGB: Double = 300
    @Default<Hour3> public var dailyHour = 3
    @Default<EmptyArray<String>> public var excludes: [String] = []
    @Default<DefaultProjectRoots> public var projectRoots = ["~/Projects"]
    @Default<SelfDefault<BuildCaches>> public var buildCaches = BuildCaches()
    @Default<SelfDefault<Dependencies>> public var dependencies = Dependencies()
    @Default<SelfDefault<AgentTemp>> public var agentTemp = AgentTemp()
    @Default<SelfDefault<Conversations>> public var conversations = Conversations()
    @Default<SelfDefault<ClaudeConversations>> public var claudeConversations = ClaudeConversations()
    @Default<SelfDefault<AntigravityConversations>> public var antigravityConversations = AntigravityConversations()
    @Default<SelfDefault<Recordings>> public var recordings = Recordings()
    @Default<SelfDefault<PackageCaches>> public var packageCaches = PackageCaches()
    @Default<SelfDefault<AppCaches>> public var appCaches = AppCaches()
    @Default<SelfDefault<Artifacts>> public var artifacts = Artifacts()
    @Default<SelfDefault<WorkCopies>> public var workCopies = WorkCopies()
    @Default<SelfDefault<Processes>> public var processes = Processes()

    public func effectiveProjectRoots(env: Env) -> [String] {
        guard projectRoots == ["~/Projects"] else { return projectRoots }
        return projectRoots + Self.extraDefaultProjectRoots.filter { FileManager.default.fileExists(atPath: env.expand($0).path) }
    }
    public func isEnabled(_ rule: RuleID) -> Bool { Self.ruleToggles.first { $0.0 == rule }.map { self[keyPath: $0.1] } ?? false }
    public var disabledRules: Set<RuleID> { Set(RuleID.allCases.filter { $0 != .bigItems && !isEnabled($0) }) }
    public static func load(from url: URL) throws -> Config { try JSONFiles.read(Config.self, from: url) ?? Config() }
    public func save(to url: URL) throws { try JSONFiles.write(self, to: url) }
}
