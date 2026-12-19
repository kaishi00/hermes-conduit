import Foundation

/// Where a framed page's `<head>`, `<html>` and `</body>` are, as the HTML
/// parser would find them: outside comments, outside raw text (a script's or
/// a style's source, a title's or a textarea's text) and outside quoted
/// attribute values. A `<head>` written inside any of those is text, and a
/// prelude put there would land in the middle of the page's own script, or
/// show as text (Yelan audit 4902).
struct HTMLTagScan {
    /// Where the first `<head>` tag ends.
    private(set) var head: String.Index?
    /// Where the first `<html>` tag ends.
    private(set) var html: String.Index?
    /// Where the last `</body>` tag starts.
    private(set) var bodyClose: String.Index?

    /// Elements whose content is text up to their own closing tag.
    private static let rawText: Set<String> = [
        "script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript",
    ]

    init(_ document: String) {
        let bytes = Array(document.utf8)
        let count = bytes.count
        func index(_ offset: Int) -> String.Index {
            document.utf8.index(document.utf8.startIndex, offsetBy: offset)
        }
        func lower(_ byte: UInt8) -> UInt8 {
            (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
        }
        func isLetter(_ byte: UInt8) -> Bool {
            let low = lower(byte)
            return low >= 0x61 && low <= 0x7A
        }
        func isSpace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
        }
        /// The first offset at or after `from` where `needle` starts, ASCII case folded.
        func find(_ needle: [UInt8], from: Int) -> Int? {
            guard !needle.isEmpty, from <= count - needle.count else { return nil }
            var at = from
            while at <= count - needle.count {
                var matches = true
                for (offset, byte) in needle.enumerated() where lower(bytes[at + offset]) != byte {
                    matches = false
                    break
                }
                if matches { return at }
                at += 1
            }
            return nil
        }
        /// Where a comment opened at `start` (`<!--`) ends, as the parser closes it:
        /// `<!-->` and `<!--->` at once, else at the first `-->` or `--!>`.
        func commentEnd(_ start: Int) -> Int? {
            var at = start + 4
            if at < count, bytes[at] == 0x3E { return at + 1 }
            if at + 1 < count, bytes[at] == 0x2D, bytes[at + 1] == 0x3E { return at + 2 }
            while at + 2 < count {
                if bytes[at] == 0x2D, bytes[at + 1] == 0x2D {
                    if bytes[at + 2] == 0x3E { return at + 3 }
                    if at + 3 < count, bytes[at + 2] == 0x21, bytes[at + 3] == 0x3E { return at + 4 }
                }
                at += 1
            }
            return nil
        }

        var at = 0
        while at < count {
            guard bytes[at] == 0x3C else {
                at += 1
                continue
            }
            // A comment.
            if at + 3 < count, bytes[at + 1] == 0x21, bytes[at + 2] == 0x2D, bytes[at + 3] == 0x2D {
                guard let end = commentEnd(at) else { break }
                at = end
                continue
            }
            // A doctype, a bogus comment or a processing instruction: up to the next `>`.
            if at + 1 < count, bytes[at + 1] == 0x21 || bytes[at + 1] == 0x3F {
                guard let close = bytes[(at + 2)...].firstIndex(of: 0x3E) else { break }
                at = close + 1
                continue
            }
            var cursor = at + 1
            let closing = cursor < count && bytes[cursor] == 0x2F
            if closing { cursor += 1 }
            // A `<` not starting a tag is text.
            guard cursor < count, isLetter(bytes[cursor]) else {
                at += 1
                continue
            }
            let nameStart = cursor
            while cursor < count, !isSpace(bytes[cursor]), bytes[cursor] != 0x2F, bytes[cursor] != 0x3E {
                cursor += 1
            }
            let name = String(decoding: bytes[nameStart..<cursor].map(lower), as: UTF8.self)
            // The tag runs to the first `>` outside a quoted value; a quote
            // opens a value only right after its `=`.
            var quote: UInt8?
            var previous: UInt8 = 0
            while cursor < count {
                let byte = bytes[cursor]
                if let open = quote {
                    if byte == open { quote = nil }
                } else if byte == 0x3E {
                    break
                } else if (byte == 0x22 || byte == 0x27) && previous == 0x3D {
                    quote = byte
                }
                if !isSpace(byte) { previous = byte }
                cursor += 1
            }
            guard cursor < count else { break }
            let end = cursor + 1
            switch (name, closing) {
            case ("head", false) where head == nil: head = index(end)
            case ("html", false) where html == nil: html = index(end)
            case ("body", true): bodyClose = index(at)
            default: break
            }
            if !closing, Self.rawText.contains(name) {
                // Text up to its own closing tag (`</script>`, not `</scripts`);
                // one never closed runs to the end.
                let needle = Array("</\(name)".utf8)
                var from = end
                var close: Int?
                while let found = find(needle, from: from) {
                    let after = found + needle.count
                    if after >= count || isSpace(bytes[after]) || bytes[after] == 0x2F || bytes[after] == 0x3E {
                        close = found
                        break
                    }
                    from = found + 1
                }
                guard let close else { break }
                at = close
                continue
            }
            at = end
        }
    }
}
