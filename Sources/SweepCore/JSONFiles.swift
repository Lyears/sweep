import Foundation

enum JSONFiles {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decoder.decode(type, from: Data(contentsOf: url))
    }

    /// 解析带/不带小数秒的 ISO8601 或空格分隔时间戳，忽略 0001-01-01 占位值。
    static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0001-01-01") else { return nil }
        var s = trimmed
        if s.count > 10, s[s.index(s.startIndex, offsetBy: 10)] == " " {
            let i = s.index(s.startIndex, offsetBy: 10)
            s.replaceSubrange(i...i, with: "T")
        }
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let f = ISO8601DateFormatter(); f.formatOptions = opts
            if let date = f.date(from: s) { return date }
        }
        return nil
    }
}

extension Date {
    var wholeSeconds: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}

public protocol DefaultValue {
    associatedtype Value: Codable & Equatable
    static var defaultValue: Value { get }
}

public protocol DefaultInitCodable: Codable, Equatable { init() }

@propertyWrapper
public struct Default<P: DefaultValue>: Codable, Equatable {
    public var wrappedValue: P.Value
    public init(wrappedValue: P.Value = P.defaultValue) { self.wrappedValue = wrappedValue }
    public init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(P.Value.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(wrappedValue) }
}

public extension KeyedDecodingContainer {
    func decode<P: DefaultValue>(_ type: Default<P>.Type, forKey key: Key) throws -> Default<P> {
        try decodeIfPresent(P.Value.self, forKey: key).map(Default.init(wrappedValue:)) ?? Default()
    }
}

public enum True: DefaultValue { public static let defaultValue = true }
public enum False: DefaultValue { public static let defaultValue = false }
public enum Zero: DefaultValue { public static let defaultValue: Double = 0 }
public enum EmptyArray<T: Codable & Equatable>: DefaultValue { public static var defaultValue: [T] { [] } }
public enum SelfDefault<T: DefaultInitCodable>: DefaultValue { public static var defaultValue: T { T() } }
