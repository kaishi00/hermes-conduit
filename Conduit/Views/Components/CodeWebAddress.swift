import Foundation

/// A web address written in inline code (`http://localhost:3000`), made a
/// link: Hermes often writes an address that way, and Foundation links only
/// one in plain text or in a Markdown link (desktop issue 2375). The desktop
/// does the same (`codeWebAddress` in its Markdown.tsx).
enum CodeWebAddress {
    /// The link for inline code that is one http or https address, or nil:
    /// a command, a sentence or an address with a blank left to fill in
    /// (`http://localhost:PORT`) stays code.
    static func url(forCode code: String) -> URL? {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        // Most code isn't an address: no pattern runs for it.
        guard text.count > 7, text.prefix(4).lowercased() == "http" else { return nil }
        let address = withoutTrailingPunctuation(text)
        guard address.range(of: shape, options: [.regularExpression, .caseInsensitive]) != nil,
              address.range(of: blank, options: .regularExpression) == nil else { return nil }
        return URL(string: address)
    }

    /// The scheme, an optional user, a host (a name or an IPv6 address in
    /// brackets), an optional port in digits, then anything without a space
    /// or the brackets around a blank to fill in (`/users/{id}`, `/<path>`),
    /// which no address holds as written.
    private static let shape =
        #"^https?://(?:[^\s/?#@<>{}$]*@)?(?:\[[0-9a-f:.]+\]|[^\s/?#@:<>{}\[\]$"'`|\\^%,;()*]+)(?::[0-9]{1,5})?(?:[/?#][^\s<>{}]*)?$"#

    /// A blank written without brackets: a shell variable (`/$RESOURCE`) or
    /// a route's parameter (`/users/:id`). A lowercase `$filter` is a real
    /// address's.
    private static let blank = #"\$[A-Z_]|/:[A-Za-z]"#

    /// A sentence's punctuation written inside the code
    /// (`http://localhost:3000.`), and a closing parenthesis the address
    /// never opened, aren't part of the address.
    private static func withoutTrailingPunctuation(_ text: String) -> String {
        var address = Substring(text)
        // Parentheses closed beyond the ones opened, counted once.
        var unopened = text.reduce(into: 0) { count, character in
            if character == ")" { count += 1 } else if character == "(" { count -= 1 }
        }
        while let last = address.last {
            if last == ")" {
                guard unopened > 0 else { break }
                unopened -= 1
            } else if !".,;:!?。！？…，、；：".contains(last) {
                break
            }
            address.removeLast()
        }
        return String(address)
    }
}
