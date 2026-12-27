//
//  WatchCallVoices.swift
//  Conduit and the Conduit Watch app
//
//  Which of the Watch's voices can start, as the iPhone last found them for
//  the active dashboard and profile. Calls from Hermes ring the Watch only
//  when the voice it answers with can start (Eric chose "Live only",
//  2026-10-11; designs/hermes-calls-watch.md): the Watch has no Classic
//  voice to fall back on, so an answered call there would only fail. The
//  iPhone keeps this, holds the Watch's token back from the relay while its
//  voice can't start, and shares it with the Watch app, which says what to
//  set up.
//

import Foundation

struct WatchCallVoices: Codable, Equatable {
    /// The Watch's voices (WatchVoiceEngine.callVoice).
    enum Voice: String, CaseIterable {
        case geminiLive
        case qwenLive
        case gptLive
        case grokLive
        /// The user's own speech server through the host (plugin 0.48).
        /// A call from Hermes rings the Watch on it too: the speech server
        /// says why Hermes called, and the host takes the user's answer.
        case localLive
    }

    /// The dashboard and profile the checks were for.
    var scope = ""
    /// Each voice's last check, by raw value; one not checked yet is missing.
    var ready: [String: Bool] = [:]

    /// Whether a call from Hermes rings the Watch whose voice is `engine`
    /// (a raw value). An older Watch app doesn't say (nil), and a voice not
    /// checked yet isn't known: both ring, as before.
    func rings(engine: String?) -> Bool {
        guard let engine else { return true }
        // Local Live too: the call says why Hermes called and the host
        // takes the user's answer to what the chat waits on. What they say
        // after goes to the Watch call's own chat (Eric, 2026-10-24, #1194).
        return ready[Self.answersKey(engine)] ?? ready[engine] ?? true
    }

    /// Where `ready` keeps a voice's check for the calls from Hermes it
    /// answers, when they start another way than the user's own calls:
    /// GPT-Live, whose calls from Hermes can be billed to something else.
    static func answersKey(_ engine: String) -> String { engine + ".answers" }

    /// This record for `scope`: another dashboard's or profile's checks
    /// say nothing about it, so they go.
    func scoped(to scope: String) -> WatchCallVoices {
        scope == self.scope ? self : WatchCallVoices(scope: scope)
    }

    /// One voice's check, for `scope`.
    mutating func note(_ voice: Voice, ready isReady: Bool, scope: String) {
        self = scoped(to: scope)
        ready[voice.rawValue] = isReady
    }

    /// Its check for answering calls from Hermes; nil when that's the same.
    mutating func note(_ voice: Voice, answersCalls: Bool?, scope: String) {
        self = scoped(to: scope)
        ready[Self.answersKey(voice.rawValue)] = answersCalls
    }
}

/// What the iPhone shares with the Watch app as its WatchConnectivity
/// application context: only the latest counts, and the Watch reads it
/// whenever it runs next.
struct WatchPhoneContext: Codable, Equatable {
    /// Each Watch voice's last check (WatchCallVoices.ready).
    var voices: [String: Bool] = [:]
    /// Calls from Hermes ring the iPhone: the Watch says its own voice
    /// keeps them off the Watch only then.
    var callsRing = false
    /// The main profile's name per dashboard (UUID string), which a call
    /// ringing on the Watch shows (HermesCallerName). Optional: a context
    /// from an older iPhone app has none.
    var mainProfileNames: [String: String]? = nil
    /// The iPhone's active dashboard: whose main profile a call names when
    /// its push names no dashboard, as the iPhone does.
    var activeDashboardID: String? = nil
    /// The accent picked in Settings > Appearance (ConduitAccent raw value:
    /// a preset's name or a custom "#RRGGBB"), which the Watch app draws in.
    /// Nil from an older iPhone app.
    var accent: String? = nil
    /// Whether the active dashboard's notifications are end-to-end
    /// encrypted (NotificationsEncryption raw value), as its dashboard row
    /// on the iPhone shows. Nil when they aren't, or from an older iPhone
    /// app; a value the Watch doesn't know reads as nil.
    var notificationsEncryption: String? = nil
    /// What the Watch says in place of asking for a plugin update when the
    /// active host manages the Conduit plugin (PluginUpdateAsk on the
    /// iPhone): that this host's plugin doesn't have it, and who keeps it
    /// up to date. Nil when the host doesn't, or from an older iPhone app.
    var pluginAsk: String? = nil
    /// The ringtone calls from Hermes ring with (HermesRingtone raw value),
    /// and each bot's own by the bot (HermesRingtoneStore.bot), which a
    /// call ringing on the Watch takes (issue 2445). Nil from an older
    /// iPhone app.
    var ringtone: String? = nil
    var botRingtones: [String: String]? = nil
    /// The bots of the iPhone's dashboard the Watch's Home offers to call,
    /// the one its calls start on first (the hands-free profile). Nil from
    /// an older iPhone app, and with a single bot: Home then shows its one
    /// button.
    var agents: [WatchAgent]? = nil
    /// The owners whose bots a guest turned on for this Watch. Nil from an
    /// iPhone app without it, or one that can't read its guest records now.
    var guests: [WatchGuestOffer]? = nil
    /// The iPhone has no dashboard of its own, only guest access: the Watch
    /// offers no call to a Hermes it doesn't have.
    var guestOnly: Bool? = nil

    /// A bot the Watch can call: its profile, its name, and its picture as
    /// a small JPEG (WatchAgent.pictureSide px square), nil without one.
    struct WatchAgent: Codable, Equatable, Identifiable {
        /// Another combined dashboard's bot is "profile@<dashboard id>".
        var profile: String
        var name: String
        var picture: Data? = nil
        /// The other combined dashboard's name, for a bot of one; nil for
        /// one of the dashboard open on the iPhone.
        var place: String? = nil

        var id: String { profile }

        /// The picture's side in pixels: a few KB each, so the whole list
        /// fits the application context.
        static let pictureSide = 96
        /// At most this many go to the Watch.
        static let limit = 8
        /// The pictures' bytes together at most: the application context
        /// is meant to stay small.
        static let pictureBudget = 40_000
    }

    /// What the Watch's Settings show for the notifications it mirrors.
    enum NotificationsEncryption: String {
        case encrypted
        case quantumSafe
    }

    var encryption: NotificationsEncryption? {
        notificationsEncryption.flatMap(NotificationsEncryption.init(rawValue:))
    }

    /// `pluginAsk` for a call that began under `began`: the latest context's
    /// while the iPhone is still on the dashboard the call began on, else
    /// the one it gave then, since the call runs on that host still and the
    /// active host's keeper isn't this one's (issue 2066).
    static func pluginAsk(forCallBegunUnder began: WatchPhoneContext?, now: WatchPhoneContext?) -> String? {
        guard let began else { return now?.pluginAsk }
        return now?.activeDashboardID == began.activeDashboardID ? now?.pluginAsk : began.pluginAsk
    }

    static let key = "phoneContext"

    /// Whether `voice` is known not to start.
    func notSetUp(_ voice: WatchCallVoices.Voice) -> Bool {
        voices[voice.rawValue] == false
    }

    func encoded() -> [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ context: [String: Any]) -> WatchPhoneContext? {
        guard let data = context[key] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchPhoneContext.self, from: data)
    }
}
