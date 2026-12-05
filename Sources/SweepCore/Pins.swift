import Foundation

/// 在会话文件里查找 `sweep keep` 输出的标记串。
public enum TokenScanner {
    public static let prefix = "sweep-pin:v1:"

    public static func tokens(in url: URL, chunkSize: Int = 4 << 20) -> Set<String> {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let needle = Array(prefix.utf8), tokenLength = needle.count + 36
        var found = Set<String>(), carry = Data(), done = false
        while !done {
            autoreleasepool {
                guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { done = true; return }
                var buffer = carry; buffer.append(chunk)
                buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset + needle.count <= raw.count,
                          let hit = memmem(base + offset, raw.count - offset, needle, needle.count) {
                        let pos = base.distance(to: UnsafeRawPointer(hit))
                        if pos + tokenLength <= raw.count {
                            let tail = UnsafeRawBufferPointer(start: base + pos + needle.count, count: 36)
                            if let s = String(bytes: tail, encoding: .ascii), UUID(uuidString: s) != nil {
                                found.insert(prefix + s.lowercased())
                            }
                        }
                        offset = pos + needle.count
                    }
                }
                carry = Data(buffer.suffix(tokenLength - 1))
            }
        }
        return found
    }
}

public struct Pin: Codable, Equatable {
    public var token: String
    public var label: String
    public var createdAt: Date
    public var agent: String?
    public var sessionID: String?
    public var cwd: String?
}

/// 用户标记为「不要删」的对话名单。
public final class PinStore {
    private let file: URL
    public init(file: URL) { self.file = file }

    public func all() throws -> [Pin] { try JSONFiles.read([Pin].self, from: file) ?? [] }

    @discardableResult
    public func add(label: String, sessionID: String?, agent: String?, cwd: String?, now: Date) throws -> Pin {
        var pins = try all()
        let pin = Pin(token: TokenScanner.prefix + UUID().uuidString.lowercased(), label: label,
                      createdAt: now.wholeSeconds, agent: agent, sessionID: sessionID, cwd: cwd)
        pins.append(pin); try JSONFiles.write(pins, to: file); return pin
    }

    @discardableResult
    public func remove(matching key: String) throws -> [Pin] {
        let pins = try all(), removed = pins.filter { $0.label == key || $0.token == key }
        guard !removed.isEmpty else { return [] }
        try JSONFiles.write(pins.filter { !removed.contains($0) }, to: file); return removed
    }

    public func bind(_ sessionIDs: [String: String]) throws {
        guard !sessionIDs.isEmpty else { return }
        var pins = try all(), changed = false
        for i in pins.indices where pins[i].sessionID == nil {
            if let id = sessionIDs[pins[i].token] { pins[i].sessionID = id; changed = true }
        }
        if changed { try JSONFiles.write(pins, to: file) }
    }

    public func match(file: URL, sessionID: String?) throws -> Pin? { Self.match(pins: try all(), file: file, sessionID: sessionID) }

    public static func match(pins: [Pin], file: URL, sessionID: String?) -> Pin? {
        guard !pins.isEmpty else { return nil }
        if let sessionID, let pin = pins.first(where: { $0.sessionID == sessionID }) { return pin }
        let found = TokenScanner.tokens(in: file)
        return found.isEmpty ? nil : pins.first { found.contains($0.token) }
    }
}
