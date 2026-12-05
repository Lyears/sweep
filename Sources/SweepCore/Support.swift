import Foundation
import SQLite3

public enum Format {
    public static let gigabyte: Double = 1_000_000_000

    public static func bytes(_ n: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(n), i = 0
        while value >= 1000, i < units.count - 1 { value /= 1000; i += 1 }
        return i == 0 ? "\(n) B" : String(format: value >= 100 ? "%.0f %@" : "%.1f %@", value, units[i])
    }

    public static func number(_ value: Double) -> String { value == value.rounded() ? "\(Int(value))" : "\(value)" }
    public static func gb(_ value: Double) -> String { "\(number(value))G" }
}

extension Array {
    func parallelMap<R>(_ transform: (Element) -> R) -> [R] {
        guard count > 1 else { return map(transform) }
        return [R](unsafeUninitializedCapacity: count) { buffer, initialized in
            let base = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: count) { i in (base + i).initialize(to: transform(self[i])) }
            initialized = count
        }
    }
}

enum Git {
    enum Tracking { case tracked, untracked, unknown }

    private static func run(_ arguments: [String], captureStderr: Bool = false) -> (status: Int32, out: Data, err: String)? {
        let p = Process(), out = Pipe(), err = captureStderr ? Pipe() : nil
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = arguments
        p.standardOutput = out
        p.standardError = err ?? FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errText = err.map { String(decoding: $0.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) } ?? ""
        p.waitUntilExit()
        return (p.terminationStatus, outData, errText)
    }

    static func output(_ arguments: [String]) -> String? {
        guard let r = run(arguments), r.status == 0 else { return nil }
        return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tracking(of url: URL) -> Tracking {
        guard hasGitAncestor(of: url.deletingLastPathComponent()) else { return .untracked }
        guard let r = run(["-C", url.deletingLastPathComponent().path, "ls-files", "--", url.lastPathComponent], captureStderr: true) else {
            return .unknown
        }
        if r.status == 0 { return r.out.isEmpty ? .untracked : .tracked }
        return r.err.contains("not a git repository") ? .untracked : .unknown
    }

    private static func hasGitAncestor(of directory: URL) -> Bool {
        var current = directory
        while true {
            if FileKind.info(current.appendingPathComponent(".git").path) != nil { return true }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return false }
            current = parent
        }
    }
}

enum Glob {
    struct Match { let url: URL; let root: URL }

    /// 逐段展开只含 `*` 的简单通配模式，不跟随符号链接。
    static func expand(_ pattern: String, env: Env) -> [Match] {
        let parts = env.expand(pattern).pathComponents
        var current = [URL(fileURLWithPath: "/")], root: URL?
        let fm = FileManager.default
        for part in parts.dropFirst() {
            if part.contains("*") {
                if root == nil { root = current.first }
                current = current.flatMap { dir in
                    ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                        .filter { fnmatch(part, $0, 0) == 0 }.sorted().map { dir.appendingPathComponent($0) }
                }
            } else {
                current = current.map { $0.appendingPathComponent(part) }
            }
        }
        guard let root else { return [] }
        return current.filter { FileKind.of($0) != nil && FileKind.of($0) != .symlink }.map { Match(url: $0, root: root) }
    }
}

enum FileKind {
    case file, directory, symlink, other

    static func of(_ url: URL) -> FileKind? { info(url.path)?.kind }

    static func info(_ path: String) -> (kind: FileKind, mtime: Double)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let kind: FileKind
        switch st.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return (kind, Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    }
}

enum SQLiteReadOnly {
    struct Error: Swift.Error { let message: String }

    static func open<T>(path: String, busyTimeoutMs: Int32 = 3000, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw Error(message: "打不开")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, busyTimeoutMs)
        return try body(db)
    }

    static func columns(in db: OpaquePointer, table: String) throws -> Set<String> {
        var cols: Set<String> = []
        try query(db: db, sql: "PRAGMA table_info(\(table))") { if $0.count > 1, let n = $0[1] { cols.insert(n) } }
        return cols
    }

    static func query(db: OpaquePointer, sql: String, row: ([String?]) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            throw Error(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let count = sqlite3_column_count(stmt)
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Error(message: String(cString: sqlite3_errmsg(db))) }
            row((0..<count).map { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } })
        }
    }
}

enum ConversationGraph {
    /// 沿着父对话找到最顶层根对话；无父节点或成环时返回 nil。
    static func root(of id: String, parentOf: [String: String]) -> String? {
        var current = id, visited: Set<String> = [id]
        while let parent = parentOf[current] {
            guard visited.insert(parent).inserted else { return nil }
            current = parent
        }
        return current == id ? nil : current
    }
}
