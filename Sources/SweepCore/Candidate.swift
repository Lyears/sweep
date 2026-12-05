import Foundation

public enum RuleID: String, Codable, CaseIterable {
    case buildCaches
    case dependencies
    case workCopies
    case agentTemp
    case conversations
    case claudeConversations
    case antigravityConversations
    case packageCaches
    case appCaches
    case artifacts
    case recordings
    case bigItems
}

public enum Verdict: Equatable {
    case delete(reason: String)
    case keep(reason: String)
}

public enum PostDelete: Equatable {
    case pruneWorktrees(mainRepository: URL)
}

/// 扫描命中的一项。verdict 为 keep 的项只用于展示，永远不会被删除。
public struct Candidate: Equatable {
    public let rule: RuleID
    public let url: URL
    public let extraURLs: [URL]
    public let root: URL
    public let minDepth: Int
    public let bytes: Int64
    public let lastActivity: Date?
    public let verdict: Verdict
    public let blockedByProcess: Bool
    public let category: String?
    public let postDelete: PostDelete?

    public init(rule: RuleID, url: URL, extraURLs: [URL] = [], root: URL, minDepth: Int = 1,
                bytes: Int64, lastActivity: Date?, verdict: Verdict, blockedByProcess: Bool = false,
                category: String? = nil, postDelete: PostDelete? = nil) {
        self.rule = rule; self.url = url; self.extraURLs = extraURLs; self.root = root
        self.minDepth = minDepth; self.bytes = bytes; self.lastActivity = lastActivity
        self.verdict = verdict; self.blockedByProcess = blockedByProcess
        self.category = category; self.postDelete = postDelete
    }

    public var isDelete: Bool { if case .delete = verdict { return true }; return false }

    public var reason: String {
        switch verdict { case .delete(let r), .keep(let r): return r }
    }
}
