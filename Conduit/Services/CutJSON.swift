//
//  CutJSON.swift
//  Conduit
//
//  JSON that was cut off by length, closed where the cut fell so what came
//  before it still reads. Desktop's twin is cutJson.ts, with the same rules
//  and test cases (issue 5357).
//

import Foundation

enum CutJSON {
    /// `text` with its open string, objects and lists closed, or nil when it
    /// isn't an object or a list that was cut (it's whole, or broken before
    /// its end). A key without its value goes, and so does a number at the
    /// very end, which may have gone on. A word or a string on its own comes
    /// back too, the string closed if it was cut.
    static func closed(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        /// What closes each object and list still open.
        var open: [UInt8] = []
        func closing(_ upTo: Int, with quote: String = "") -> String {
            String(decoding: bytes[..<upTo], as: UTF8.self) + quote + String(decoding: Array(open.reversed()), as: UTF8.self)
        }
        var at = 0
        /// Whether a value may stand here, rather than a key.
        var isValue = true
        var reads: String?
        while true {
            while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
            guard at < bytes.count else { return reads }
            let byte = bytes[at]
            switch byte {
            case UInt8(ascii: ","), UInt8(ascii: ":"):
                at += 1
                isValue = byte == UInt8(ascii: ":") || open.last == UInt8(ascii: "]")
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                at += 1
                open.append(byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]"))
                isValue = byte == UInt8(ascii: "[")
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                at += 1
                // The wrong bracket, or the end of the whole: broken, or not cut.
                guard open.popLast() == byte, !open.isEmpty else { return nil }
            case UInt8(ascii: "\""):
                switch string(in: bytes, from: at + 1) {
                case .whole(let end): at = end
                case .cut(let end): return isValue ? closing(end, with: "\"") : reads
                case .broken: return nil
                }
                guard isValue else { continue }
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                let start = at
                while at < bytes.count, "0123456789.eE+-".utf8.contains(bytes[at]) { at += 1 }
                if at == bytes.count { return reads }
                guard bytes[start] != UInt8(ascii: "-") || at > start + 1 else { return nil }
                guard isValue else { continue }
            default:
                let rest = bytes[at...]
                guard let word = ["true", "false", "null"].first(where: { rest.starts(with: $0.utf8) }) else {
                    return ["true", "false", "null"].contains { $0.utf8.starts(with: rest) } ? reads : nil
                }
                at += word.utf8.count
                guard isValue else { continue }
            }
            reads = closing(at)
        }
    }

    private enum StringEnd {
        /// Past its closing quote.
        case whole(Int)
        /// After its last whole character: never inside an escape, nor
        /// between the two halves of an emoji's.
        case cut(Int)
        case broken
    }

    /// Where the string whose first character is at `start` ends.
    private static func string(in bytes: [UInt8], from start: Int) -> StringEnd {
        var at = start
        /// Where the first half of an emoji's escape began, its second not in yet.
        var half: Int?
        while at < bytes.count {
            switch bytes[at] {
            case UInt8(ascii: "\""):
                return .whole(at + 1)
            case UInt8(ascii: "\\"):
                guard at + 1 < bytes.count else { return .cut(half ?? at) }
                guard bytes[at + 1] == UInt8(ascii: "u") else {
                    half = nil
                    at += 2
                    continue
                }
                let digits = bytes[(at + 2)...].prefix(4)
                guard digits.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return .broken }
                guard digits.count == 4 else { return .cut(half ?? at) }
                let code = UInt32(String(decoding: digits, as: UTF8.self), radix: 16) ?? 0
                half = (0xD800...0xDBFF).contains(code) ? at : nil
                at += 6
            default:
                half = nil
                at += 1
            }
        }
        return .cut(half ?? at)
    }
}
