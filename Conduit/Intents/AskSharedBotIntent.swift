//
//  AskSharedBotIntent.swift
//  Conduit
//
//  "Ask Furina in Conduit" for a bot someone shares with this device (guest
//  access, stage 5), and the same action in Shortcuts. The words go over the
//  guest lane as typed ones do, in a new chat, and Siri speaks the reply.
//  Needs no dashboard, and never uses one: Send to Hermes is the action for
//  one's own Hermes.
//
//  Saved shortcuts bind to these types' names, their parameter names and the
//  entity's id: never rename them.
//

import AppIntents
import Foundation

struct SharedBotEntity: AppEntity, Identifiable, Hashable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Shared bot")
    static let defaultQuery = SharedBotEntityQuery()

    let guest: ShareDraftGuest
    /// What Siri listens for: the bot's name, with its owner's when another one is called the same.
    let name: String
    /// Nil for a saved pick that's no longer shared.
    let ownerName: String?

    /// The bot, not which sharing of it: a saved shortcut names a bot, and gets fresh words each
    /// run. `guest.share` holds one run to the sharing it began with. An inbox id has no "|"; a
    /// bot's id may.
    var id: String { GuestShareTargets.nameKey(guest) }

    var displayRepresentation: DisplayRepresentation {
        let image = DisplayRepresentation.Image(systemName: "person.crop.circle")
        guard let ownerName else { return DisplayRepresentation(title: "\(name)", image: image) }
        let shared = String(format: AppLocalization.string("Shared by %@"), ownerName)
        return DisplayRepresentation(title: "\(name)", subtitle: "\(shared)", image: image)
    }
}

/// The shared bots as Siri and Shortcuts list them. Pure, so tests can feed it.
enum SharedBotCatalog {
    /// `others`: the names Siri already knows (one's own chats and bots). A shared bot called the
    /// same as one of them, or as another owner's, is "Furina · Eric", and "Furina · Eric 2" when
    /// that is taken too, so words meant for one never go to the other.
    static func entities(_ targets: [SharedBotListing], others: [String] = []) -> [SharedBotEntity] {
        func plain(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        // "Ask Hermes in Conduit" is Send to Hermes's.
        var uses = ["hermes": 1]
        for name in targets.map(\.botName) + others { uses[plain(name), default: 0] += 1 }
        return targets.map { target in
            var name = target.botName
            if uses[plain(name)] != 1 {
                let full = "\(target.botName) · \(target.ownerName)"
                name = full
                var next = 2
                while uses[plain(name)] != nil {
                    name = "\(full) \(next)"
                    next += 1
                }
                uses[plain(name)] = 1
            }
            return SharedBotEntity(guest: target.guest, name: name, ownerName: target.ownerName)
        }
    }

    /// The bot a saved id names. One no longer shared keeps its identity, so running the shortcut
    /// says so instead of asking for another bot, and the name it had (`names`) while its owner
    /// still shares others.
    static func entity(id: String, in listed: [SharedBotEntity], names: [String: String] = [:]) -> SharedBotEntity? {
        if let found = listed.first(where: { $0.id == id }) { return found }
        guard let bar = id.firstIndex(of: "|") else { return nil }
        let guest = ShareDraftGuest(owner: String(id[..<bar]), bot: String(id[id.index(after: bar)...]))
        return guest.isValid ? SharedBotEntity(guest: guest, name: names[id] ?? guest.bot, ownerName: nil) : nil
    }

    static func current() -> [SharedBotEntity] {
        entities(GuestShareTargets.read(), others: ConduitChatCatalog.entities(in: WidgetSnapshotStore.production?.read()).compactMap(\.title))
    }
}

struct SharedBotEntityQuery: EntityStringQuery {
    func entities(for identifiers: [SharedBotEntity.ID]) async throws -> [SharedBotEntity] {
        let listed = SharedBotCatalog.current(), names = GuestShareTargets.names()
        return identifiers.compactMap { SharedBotCatalog.entity(id: $0, in: listed, names: names) }
    }

    func entities(matching string: String) async throws -> [SharedBotEntity] {
        SharedBotCatalog.current().filter { $0.name.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [SharedBotEntity] { SharedBotCatalog.current() }
}

/// Background-only: the words go to the bot without Conduit opening.
struct AskSharedBotIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask a Shared Bot"
    static let description = IntentDescription(
        "Send a message to a bot someone shares with you. With Wait for Answer on, its reply comes back to the shortcut."
    )

    /// iOS 18–25 declaration; see `StartVoiceConversationIntent`. Must stay
    /// a boolean literal for the App Intents metadata processor.
    @available(iOS, deprecated: 26.0, message: "Use supportedModes on iOS 26+; retained for iOS 18–25.")
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        .background
    }

    @Parameter(title: "Bot", requestValueDialog: "Which bot do you want to ask?")
    var bot: SharedBotEntity

    @Parameter(
        title: "Message",
        requestValueDialog: "What do you want to say?",
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var message: String

    @Parameter(title: "Wait for Answer", default: true)
    var waitForAnswer: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask \(\.$bot) \(\.$message)") {
            \.$waitForAnswer
        }
    }

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw $message.needsValueError("What do you want to say?") }
        let deadline = Date().addingTimeInterval(SendToHermesIntent.runTime)
        let text = try await Self.run(bot.guest, words: words, waitsForAnswer: waitForAnswer, deadline: deadline)
        return .result(value: text, dialog: "\(SendToHermesIntent.spoken(text))")
    }

    @MainActor
    private static func run(_ guest: ShareDraftGuest, words: String, waitsForAnswer: Bool, deadline: Date) async throws -> String {
        let asked = try await GuestApp.shared.ask(guest, text: words, waitsForAnswer: waitsForAnswer, deadline: deadline)
        return asked.outcome.text(bot: asked.bot)
    }
}
