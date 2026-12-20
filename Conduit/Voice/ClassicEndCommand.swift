import Foundation

/// Match a complete final, not Live's looser sequence of command words.
/// Keep quote marks, questions, ellipses and unfinished words significant.
enum ClassicEndCommand {
    private static let french = [
        "raccroche", "tu peux raccrocher", "vous pouvez raccrocher",
        "c'est bon, tu peux raccrocher", "c'est bon tu peux raccrocher",
        "ouais, c'est bon, tu peux raccrocher", "ouais c'est bon tu peux raccrocher",
    ]

    static func matches(_ transcript: String, endPhrases: [String]) -> Bool {
        // As on Live, emptying the list turns off ending by voice entirely.
        guard !endPhrases.isEmpty else { return false }
        let words = normalized(transcript)
        guard !words.isEmpty else { return false }
        if endPhrases.contains(where: { normalized($0) == words }) || french.contains(words) { return true }
        return VoiceSpokenCommands.hangUpPhrases.contains { phrase in
            words == phrase || words == "please \(phrase)" || words == "\(phrase) please"
        }
    }

    private static func normalized(_ text: String) -> String {
        var words = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        // Repeated exclamation marks are emphatic, but ellipses can mean a cutoff.
        while let last = words.last, "!！".contains(last) { words.removeLast() }
        if let last = words.last, ".。".contains(last) { words.removeLast() }
        return words
    }
}
