import Foundation

func realPath(_ url: URL) -> String? {
    guard let p = realpath(url.path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
}

/// 删除前最后一道校验：目标真实存在、非符号链接、解析后严格位于 root 内部且无禁删段。
public enum PathGuard {
    public enum Rejection: Equatable {
        case missing, symlink, isRoot, outsideRoot, tooShallow, forbiddenComponent(String)
    }

    public static let forbiddenNames: Set<String> = ["memory", ".git"]

    public static func validate(_ url: URL, root: URL, minDepth: Int = 1) -> Rejection? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return .missing }
        if (st.st_mode & S_IFMT) == S_IFLNK { return .symlink }

        guard let realParent = realPath(url.deletingLastPathComponent()),
              let realRoot = realPath(root) else { return .missing }
        let rootComps = URL(fileURLWithPath: realRoot).pathComponents
        let comps = URL(fileURLWithPath: realParent).appendingPathComponent(url.lastPathComponent).pathComponents

        if comps == rootComps { return .isRoot }
        guard comps.count > rootComps.count, Array(comps.prefix(rootComps.count)) == rootComps else { return .outsideRoot }
        let rel = comps.dropFirst(rootComps.count)
        if let bad = rel.first(where: { forbiddenNames.contains($0) }) { return .forbiddenComponent(bad) }
        return rel.count < minDepth ? .tooShallow : nil
    }
}
