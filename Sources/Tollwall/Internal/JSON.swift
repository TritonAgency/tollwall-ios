import Foundation

/// A JSON value. Inside the SDK, every API document and every rule value is one of these, parsed
/// by the small parser below so numbers, booleans and strings behave the same on every platform
/// (Foundation's `JSONSerialization` turns `true` and `1` into the same `NSNumber` on Apple
/// platforms, which would break the strict equality the placement algorithm needs).
enum JSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    // MARK: accessors

    subscript(key: String) -> JSON? {
        if case let .object(map) = self { return map[key] }
        return nil
    }

    var objectValue: [String: JSON]? { if case let .object(v) = self { return v }; return nil }
    var arrayValue: [JSON]? { if case let .array(v) = self { return v }; return nil }
    var stringValue: String? { if case let .string(v) = self { return v }; return nil }
    var doubleValue: Double? { if case let .number(v) = self { return v }; return nil }
    var boolValue: Bool? { if case let .bool(v) = self { return v }; return nil }
    var isNull: Bool { if case .null = self { return true }; return false }

    /// The string at [key], or nil when it is absent or not a string.
    func string(_ key: String) -> String? { self[key]?.stringValue }
    /// True only for a JSON `true`.
    func bool(_ key: String) -> Bool { self[key]?.boolValue ?? false }
    func object(_ key: String) -> [String: JSON]? { self[key]?.objectValue }
    func list(_ key: String) -> [JSON] { self[key]?.arrayValue ?? [] }
    /// The strings of the list at [key]; other elements are skipped.
    func strings(_ key: String) -> [String] { list(key).compactMap(\.stringValue) }

    // MARK: conversion from Swift values

    /// Converts an app-supplied value (`[String: Any]` params, attributes) into JSON. Integers and
    /// floating point numbers become numbers, `nil` and `NSNull` become null, nested arrays and
    /// dictionaries are converted, anything else becomes its description.
    static func from(_ value: Any?) -> JSON {
        guard let value = unwrap(value) else { return .null }
        if let json = value as? JSON { return json }
        if value is NSNull { return .null }
        // A Swift Bool; checked by type first, because an NSNumber casts to Bool on Apple platforms.
        if type(of: value) == Bool.self, let b = value as? Bool { return .bool(b) }
        if let s = value as? String { return .string(s) }
        if let s = value as? Substring { return .string(String(s)) }
        if let i = value as? any BinaryInteger { return .number(Double(i)) }
        if let d = value as? any BinaryFloatingPoint { return finite(Double(d)) }
        #if canImport(Darwin)
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return finite(n.doubleValue)
        }
        #else
        if let n = value as? NSNumber { return finite(n.doubleValue) }
        #endif
        if let map = value as? [String: Any?] {
            var out: [String: JSON] = [:]
            for (k, v) in map { out[k] = from(v) }
            return .object(out)
        }
        if let map = value as? [String: Any] {
            var out: [String: JSON] = [:]
            for (k, v) in map { out[k] = from(v) }
            return .object(out)
        }
        if let list = value as? [Any?] { return .array(list.map { from($0) }) }
        if let list = value as? [Any] { return .array(list.map { from($0) }) }
        if let date = value as? Date { return .string(IsoTime.format(date)) }
        return .string(String(describing: value))
    }

    static func object(from map: [String: Any]) -> [String: JSON] {
        var out: [String: JSON] = [:]
        for (k, v) in map { out[k] = from(v) }
        return out
    }

    private static func finite(_ d: Double) -> JSON { d.isFinite ? .number(d) : .null }

    /// Flattens `Optional<Optional<...>>` hidden inside `Any`.
    private static func unwrap(_ value: Any?) -> Any? {
        guard let value else { return nil }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let child = mirror.children.first else { return nil }
            return unwrap(child.value)
        }
        return value
    }

    // MARK: serialization

    /// Compact JSON with sorted object keys (stable output).
    func stringify() -> String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        switch self {
        case .null: out += "null"
        case let .bool(b): out += b ? "true" : "false"
        case let .number(d): out += JSON.format(d)
        case let .string(s): JSON.quote(s, into: &out)
        case let .array(items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                item.write(into: &out)
            }
            out += "]"
        case let .object(map):
            out += "{"
            for (i, key) in map.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                JSON.quote(key, into: &out)
                out += ":"
                map[key]!.write(into: &out)
            }
            out += "}"
        }
    }

    static func format(_ d: Double) -> String {
        guard d.isFinite else { return "null" }
        if d == d.rounded(), abs(d) < 9_007_199_254_740_992 { return String(Int64(d)) }
        return "\(d)"
    }

    static func quote(_ s: String) -> String {
        var out = ""
        quote(s, into: &out)
        return out
    }

    static func quote(_ s: String, into out: inout String) {
        out += "\""
        for unit in s.unicodeScalars {
            switch unit {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            // U+2028/2029 are valid JSON but end a JavaScript line: escape them for evaluateJavaScript.
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            case "<": out += "\\u003c"
            default:
                if unit.value < 0x20 {
                    out += String(format: "\\u%04x", unit.value)
                } else {
                    out.unicodeScalars.append(unit)
                }
            }
        }
        out += "\""
    }

    // MARK: parsing

    /// Parses a JSON document; nil when it is not valid JSON.
    static func parse(_ text: String?) -> JSON? {
        guard let text else { return nil }
        var parser = Parser(bytes: Array(text.utf8))
        return parser.document()
    }

    static func parse(_ data: Data) -> JSON? {
        var parser = Parser(bytes: [UInt8](data))
        return parser.document()
    }

    /// Parses a document that must be an object.
    static func parseObject(_ text: String?) -> JSON? {
        guard let value = parse(text), value.objectValue != nil else { return nil }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0
        var depth = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func document() -> JSON? {
            skipSpace()
            guard let value = value() else { return nil }
            skipSpace()
            return i == bytes.count ? value : nil
        }

        mutating func skipSpace() {
            while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x0A || bytes[i] == 0x0D || bytes[i] == 0x09 { i += 1 }
        }

        mutating func value() -> JSON? {
            guard i < bytes.count else { return nil }
            switch bytes[i] {
            case UInt8(ascii: "{"): return object()
            case UInt8(ascii: "["): return array()
            case UInt8(ascii: "\""): return string().map(JSON.string)
            case UInt8(ascii: "t"): return literal("true", .bool(true))
            case UInt8(ascii: "f"): return literal("false", .bool(false))
            case UInt8(ascii: "n"): return literal("null", .null)
            default: return number()
            }
        }

        mutating func literal(_ word: String, _ result: JSON) -> JSON? {
            let w = Array(word.utf8)
            guard i + w.count <= bytes.count, Array(bytes[i ..< i + w.count]) == w else { return nil }
            i += w.count
            return result
        }

        mutating func object() -> JSON? {
            depth += 1
            defer { depth -= 1 }
            guard depth < 256 else { return nil }
            i += 1
            var map: [String: JSON] = [:]
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(map) }
            while true {
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: "\""), let key = string() else { return nil }
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { return nil }
                i += 1
                skipSpace()
                guard let v = value() else { return nil }
                map[key] = v
                skipSpace()
                guard i < bytes.count else { return nil }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(map) }
                return nil
            }
        }

        mutating func array() -> JSON? {
            depth += 1
            defer { depth -= 1 }
            guard depth < 256 else { return nil }
            i += 1
            var items: [JSON] = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
            while true {
                skipSpace()
                guard let v = value() else { return nil }
                items.append(v)
                skipSpace()
                guard i < bytes.count else { return nil }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
                return nil
            }
        }

        mutating func hex4() -> UInt32? {
            guard i + 4 <= bytes.count else { return nil }
            var v: UInt32 = 0
            for _ in 0 ..< 4 {
                let c = bytes[i]
                let d: UInt8
                switch c {
                case UInt8(ascii: "0") ... UInt8(ascii: "9"): d = c - UInt8(ascii: "0")
                case UInt8(ascii: "a") ... UInt8(ascii: "f"): d = c - UInt8(ascii: "a") + 10
                case UInt8(ascii: "A") ... UInt8(ascii: "F"): d = c - UInt8(ascii: "A") + 10
                default: return nil
                }
                v = v * 16 + UInt32(d)
                i += 1
            }
            return v
        }

        mutating func string() -> String? {
            i += 1 // opening quote
            var out: [UInt8] = []
            while i < bytes.count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    i += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if c < 0x20 { return nil }
                if c != UInt8(ascii: "\\") {
                    out.append(c)
                    i += 1
                    continue
                }
                i += 1
                guard i < bytes.count else { return nil }
                let e = bytes[i]
                i += 1
                switch e {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    guard var code = hex4() else { return nil }
                    if (0xD800 ..< 0xDC00).contains(code),
                       i + 6 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        let save = i
                        i += 2
                        if let low = hex4(), (0xDC00 ..< 0xE000).contains(low) {
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            i = save
                        }
                    }
                    // A lone surrogate cannot be represented in a Swift String: use U+FFFD.
                    let scalar = Unicode.Scalar(code) ?? "\u{FFFD}"
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default: return nil
                }
            }
            return nil
        }

        mutating func number() -> JSON? {
            let start = i
            if i < bytes.count, bytes[i] == UInt8(ascii: "-") { i += 1 }
            var digits = 0
            while i < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i]) { i += 1; digits += 1 }
            guard digits > 0 else { return nil }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
                i += 1
                var frac = 0
                while i < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i]) { i += 1; frac += 1 }
                guard frac > 0 else { return nil }
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
                i += 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                var exp = 0
                while i < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i]) { i += 1; exp += 1 }
                guard exp > 0 else { return nil }
            }
            guard let d = Double(String(decoding: bytes[start ..< i], as: UTF8.self)) else { return nil }
            return .number(d)
        }
    }
}

/// ISO-8601 UTC timestamps as the API writes them (`2026-12-13T18:47:14.020Z`).
enum IsoTime {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let lock = NSLock()

    static func parse(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return withFraction.date(from: text) ?? plain.date(from: text)
    }

    static func format(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return withFraction.string(from: date)
    }
}
