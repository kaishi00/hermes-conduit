import Foundation

/// A JSON value that keeps its objects' key order, for the guest protocol.
///
/// The owner's plugin writes bodies with Python's
/// `json.dumps(body, separators=(",", ":"), ensure_ascii=False)`: keys in the
/// order they were made, no spaces, non-ASCII left as it is. `encoded()`
/// writes the same bytes, so a body sealed here matches the plugin's vectors
/// (hermes-conduit-notifier `tests/fixtures/guest_vectors.json`) byte for
/// byte. `JSONSerialization` would lose the order, so this parses too.
indirect enum GuestJSON: Equatable, Sendable {
    case string(String)
    /// 64 bits wherever this runs: an older Apple Watch's `Int` has 32, and a number the iPhone reads must not
    /// make the whole message unreadable there.
    case integer(Int64)
    case double(Double)
    case bool(Bool)
    case null
    case array([GuestJSON])
    case object([Member])

    struct Member: Equatable, Sendable {
        let key: String
        let value: GuestJSON
        init(_ key: String, _ value: GuestJSON) {
            self.key = key
            self.value = value
        }
    }

    static func int(_ value: Int) -> GuestJSON { .integer(Int64(value)) }

    /// An object from key-value pairs, in that order.
    static func obj(_ members: KeyValuePairs<String, GuestJSON>) -> GuestJSON {
        .object(members.map { Member($0.key, $0.value) })
    }

    subscript(key: String) -> GuestJSON? {
        guard case .object(let members) = self else { return nil }
        return members.first { Self.sameKey($0.key, key) }?.value
    }

    /// Keys compare as Python strings do: by their exact code points, never by
    /// Unicode canonical equivalence (Swift's `==` merges `é` and `e` + U+0301).
    static func sameKey(_ left: String, _ right: String) -> Bool {
        left.utf8.elementsEqual(right.utf8)
    }

    var string: String? { if case .string(let value) = self { return value } else { return nil } }
    /// For counts, sizes and places in a list. Times go by `int64`.
    var int: Int? { int64.flatMap { Int(exactly: $0) } }
    var int64: Int64? { if case .integer(let value) = self { return value } else { return nil } }
    var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    var array: [GuestJSON]? { if case .array(let value) = self { return value } else { return nil } }
    var members: [Member]? { if case .object(let value) = self { return value } else { return nil } }
    var isObject: Bool { members != nil }

    /// A copy with `key` set: replaced where it is, else added at the end.
    func setting(_ key: String, _ value: GuestJSON) -> GuestJSON {
        guard var members else { return self }
        if let index = members.firstIndex(where: { Self.sameKey($0.key, key) }) {
            members[index] = Member(key, value)
        } else {
            members.append(Member(key, value))
        }
        return .object(members)
    }

    /// An object's keys compared without their order (Python's dict ==).
    func sameValue(as other: GuestJSON) -> Bool {
        switch (self, other) {
        case (.object(let left), .object(let right)):
            guard left.count == right.count else { return false }
            return left.allSatisfy { member in
                right.first { Self.sameKey($0.key, member.key) }.map { member.value.sameValue(as: $0.value) } ?? false
            }
        case (.array(let left), .array(let right)):
            return left.count == right.count && zip(left, right).allSatisfy { $0.sameValue(as: $1) }
        default:
            return self == other
        }
    }

    // MARK: - Writing

    func encoded() -> Data { Data(text().utf8) }

    func text() -> String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        switch self {
        case .string(let value): Self.writeString(value, into: &out)
        case .integer(let value): out += String(value)
        case .double(let value): out += Self.pythonFloat(value)
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        case .array(let values):
            out += "["
            for (index, value) in values.enumerated() {
                if index > 0 { out += "," }
                value.write(into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                Self.writeString(member.key, into: &out)
                out += ":"
                member.value.write(into: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    private static func pythonFloat(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e16 { return String(format: "%.1f", value) }
        return String(value)
    }

    // MARK: - Reading

    enum ParseError: Error { case invalid }

    /// The value `data` holds, keeping object key order. Nesting is capped so a hostile body can't
    /// exhaust the stack (Python raises RecursionError at about the same depth).
    static func parse(_ data: Data) throws -> GuestJSON {
        guard let text = String(data: data, encoding: .utf8) else { throw ParseError.invalid }
        var parser = Parser(scalars: Array(text.unicodeScalars))
        parser.skipSpace()
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.index == parser.scalars.count else { throw ParseError.invalid }
        return value
    }

    private struct Parser {
        let scalars: [Unicode.Scalar]
        var index = 0
        static let maxDepth = 512

        mutating func skipSpace() {
            while index < scalars.count, [" ", "\n", "\r", "\t"].contains(scalars[index]) { index += 1 }
        }

        mutating func value(depth: Int) throws -> GuestJSON {
            guard depth < Self.maxDepth, index < scalars.count else { throw ParseError.invalid }
            switch scalars[index] {
            case "{": return try object(depth: depth)
            case "[": return try array(depth: depth)
            case "\"": return .string(try string())
            case "t": try literal("true"); return .bool(true)
            case "f": try literal("false"); return .bool(false)
            case "n": try literal("null"); return .null
            default: return try number()
            }
        }

        mutating func literal(_ word: String) throws {
            for scalar in word.unicodeScalars {
                guard index < scalars.count, scalars[index] == scalar else { throw ParseError.invalid }
                index += 1
            }
        }

        mutating func object(depth: Int) throws -> GuestJSON {
            index += 1
            var members: [Member] = []
            skipSpace()
            if index < scalars.count, scalars[index] == "}" { index += 1; return .object(members) }
            while true {
                skipSpace()
                guard index < scalars.count, scalars[index] == "\"" else { throw ParseError.invalid }
                let key = try string()
                skipSpace()
                guard index < scalars.count, scalars[index] == ":" else { throw ParseError.invalid }
                index += 1
                skipSpace()
                let value = try value(depth: depth + 1)
                // Python keeps the last of a repeated key.
                if let existing = members.firstIndex(where: { sameKey($0.key, key) }) {
                    members[existing] = Member(key, value)
                } else {
                    members.append(Member(key, value))
                }
                skipSpace()
                guard index < scalars.count else { throw ParseError.invalid }
                if scalars[index] == "," { index += 1; continue }
                if scalars[index] == "}" { index += 1; return .object(members) }
                throw ParseError.invalid
            }
        }

        mutating func array(depth: Int) throws -> GuestJSON {
            index += 1
            var values: [GuestJSON] = []
            skipSpace()
            if index < scalars.count, scalars[index] == "]" { index += 1; return .array(values) }
            while true {
                skipSpace()
                values.append(try value(depth: depth + 1))
                skipSpace()
                guard index < scalars.count else { throw ParseError.invalid }
                if scalars[index] == "," { index += 1; continue }
                if scalars[index] == "]" { index += 1; return .array(values) }
                throw ParseError.invalid
            }
        }

        mutating func string() throws -> String {
            index += 1
            var out = String.UnicodeScalarView()
            while index < scalars.count {
                let scalar = scalars[index]
                index += 1
                switch scalar {
                case "\"": return String(out)
                case "\\":
                    guard index < scalars.count else { throw ParseError.invalid }
                    let escaped = scalars[index]
                    index += 1
                    switch escaped {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "u":
                        let high = try hex4()
                        if (0xD800..<0xDC00).contains(high), index + 1 < scalars.count,
                           scalars[index] == "\\", scalars[index + 1] == "u" {
                            index += 2
                            let low = try hex4()
                            guard (0xDC00..<0xE000).contains(low),
                                  let joined = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00))
                            else { throw ParseError.invalid }
                            out.append(joined)
                        } else {
                            guard let lone = Unicode.Scalar(high) else { throw ParseError.invalid }
                            out.append(lone)
                        }
                    default: throw ParseError.invalid
                    }
                default:
                    guard scalar.value >= 0x20 else { throw ParseError.invalid }
                    out.append(scalar)
                }
            }
            throw ParseError.invalid
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= scalars.count else { throw ParseError.invalid }
            var value: UInt32 = 0
            for scalar in scalars[index..<index + 4] {
                guard let digit = Int(String(scalar), radix: 16) else { throw ParseError.invalid }
                value = value * 16 + UInt32(digit)
            }
            index += 4
            return value
        }

        mutating func number() throws -> GuestJSON {
            let start = index
            if index < scalars.count, scalars[index] == "-" { index += 1 }
            guard index < scalars.count else { throw ParseError.invalid }
            // JSON's number grammar: no leading zeros, no leading plus.
            if scalars[index] == "0" {
                index += 1
                if index < scalars.count, ("0"..."9").contains(scalars[index]) { throw ParseError.invalid }
            } else if ("1"..."9").contains(scalars[index]) {
                while index < scalars.count, ("0"..."9").contains(scalars[index]) { index += 1 }
            } else {
                throw ParseError.invalid
            }
            var isInteger = true
            if index < scalars.count, scalars[index] == "." {
                isInteger = false
                index += 1
                guard index < scalars.count, ("0"..."9").contains(scalars[index]) else { throw ParseError.invalid }
                while index < scalars.count, ("0"..."9").contains(scalars[index]) { index += 1 }
            }
            if index < scalars.count, scalars[index] == "e" || scalars[index] == "E" {
                isInteger = false
                index += 1
                if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" { index += 1 }
                guard index < scalars.count, ("0"..."9").contains(scalars[index]) else { throw ParseError.invalid }
                while index < scalars.count, ("0"..."9").contains(scalars[index]) { index += 1 }
            }
            let text = String(String.UnicodeScalarView(scalars[start..<index]))
            if isInteger {
                // Python ints are unbounded; an integer past Int64 is refused rather than rounded through Double.
                guard let value = Int64(text) else { throw ParseError.invalid }
                return .integer(value)
            }
            guard let value = Double(text), value.isFinite else { throw ParseError.invalid }
            return .double(value)
        }
    }
}
