import Foundation

/// What the guest is asking for: the last thing they said. What the voice
/// answered itself doesn't go into the chat with the next request, unless the
/// voice asked something back: then "yes" goes with what it was about.
struct GuestHeardWords {
    /// The most a guest's message holds (guest_protocol.MAX_TEXT).
    static let maxLength = 32_000
    /// Words this soon after the last ones are the same thing being said, even when the voice cut in.
    static let sameWords: TimeInterval = 2
    private var lines: [String] = []
    /// The last thing said whole, handed over or not.
    private var said = ""
    private var at: TimeInterval = 0
    private var voice = ""

    var isEmpty: Bool { lines.allSatisfy(Self.isBlank) }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether these words finish a line the voice cut into: the line has no end yet, and the words
    /// don't start as new ones do (the transcript puts the space first in words that go on).
    private static func goesOn(_ line: String, with text: String) -> Bool {
        !ended(line) && !startsWithLetter(text)
    }

    private static func ended(_ line: String) -> Bool {
        line.last { !$0.isWhitespace }.map { ".!?\u{3002}\u{FF01}\u{FF1F}\u{061F}\u{2026}".contains($0) } ?? false
    }

    private static func startsWithLetter(_ text: String) -> Bool {
        text.first.map { $0.isUppercase || $0.isLowercase } ?? true
    }

    mutating func heard(_ text: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let near = !said.isEmpty && now - at <= Self.sameWords
        guard !Self.isBlank(text) else {
            if near { said += text }
            if near, !lines.isEmpty { lines[lines.count - 1] += text }
            return
        }
        // With the voice silent, words go on until a sentence has ended and another starts.
        // What was handed over is done with: only words that plainly go on belong to it.
        let silent = Self.isBlank(voice) && !lines.isEmpty
        let goesOn = near && (silent ? !(Self.ended(said) && Self.startsWithLetter(text)) : Self.goesOn(said, with: text))
        // However long the voice talked over them: "Don't… hang up" isn't a hang-up. In silence, words
        // this far apart are two things.
        let talkedOver = !said.isEmpty && !Self.isBlank(voice) && Self.goesOn(said, with: text)
        said = goesOn || talkedOver ? said + text : text
        if goesOn, !lines.isEmpty {
            lines[lines.count - 1] += text
        } else {
            let asked = voice.last { $0.isLetter || $0.isNumber || "?\u{FF1F}\u{061F}".contains($0) }.map { !$0.isLetter && !$0.isNumber } ?? false
            if !Self.isBlank(voice), !asked { lines = [] }
            lines.append(text)
        }
        voice = ""
        at = now
    }

    /// The voice spoke.
    mutating func spoke(_ text: String) { voice = String((voice + text).suffix(200)) }

    /// The last thing said, all of it, asks to end the call. With the built-in end phrases: the
    /// ones someone chose are for calls on their own Hermes.
    var hangUp: Bool {
        VoiceSpokenCommands.asksToEndCall(said, endPhrases: VoiceSpokenCommandDefaults.endConversationPhrases)
    }

    /// The last thing said may be the start of asking to end it: "Hang", its "up" still to come.
    var startsHangUp: Bool {
        VoiceSpokenCommands.startsAHangUp(said, endPhrases: VoiceSpokenCommandDefaults.endConversationPhrases)
    }

    /// Something to hand over: words, and none that end the call or start to.
    var isRequest: Bool { !isEmpty && !hangUp && !startsHangUp }

    mutating func take() -> String {
        let asked = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        lines = []
        // Counted as the owner's Hermes counts, and never cut inside a character.
        var room = Self.maxLength
        return String(asked.prefix { character in
            room -= character.unicodeScalars.count
            return room >= 0
        })
    }
}
