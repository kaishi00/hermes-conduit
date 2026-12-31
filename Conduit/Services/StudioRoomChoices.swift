//
//  StudioRoomChoices.swift
//  Conduit
//
//  How the person keeps a film's Room: the conversation it opens on, the
//  agents' order and the ones hidden (a trial agent that left, say). Kept
//  per dashboard and film until they change it, and shared with their other
//  devices as `studio.rooms` (AppState+SyncedPreferences.swift). It changes
//  only what the Room lists: the film, its agents and their conversations
//  are Studio's, and nothing here is sent there.
//

import SwiftUI // Array.move(fromOffsets:toOffset:)

/// One film's Room, as the person keeps it.
struct StudioRoomChoices: Codable, Equatable {
    /// An agent by its id, with its name: one that joins again (a new Claude
    /// Code session) comes under another id and is still the one chosen.
    struct Agent: Codable, Equatable {
        let id: String
        let name: String

        init(id: String, name: String) {
            self.id = id
            self.name = String(name.prefix(60))
        }

        init(_ agent: StudioAgent) {
            self.init(id: agent.id, name: agent.name)
        }
    }

    /// The conversation the Room opens on; nil leaves it to StudioRoomPick.
    var first: Agent?
    var order: [Agent] = []
    var hidden: [Agent] = []
    /// When it was last changed (seconds), so the newer of two devices' wins.
    var at = 0

    init(first: Agent? = nil, order: [Agent] = [], hidden: [Agent] = [], at: Int = 0) {
        self.first = first
        self.order = order
        self.hidden = hidden
        self.at = at
    }

    /// Written by another device's build too, so a part it lacks is a default.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        first = try values.decodeIfPresent(Agent.self, forKey: .first)
        order = try values.decodeIfPresent([Agent].self, forKey: .order) ?? []
        hidden = try values.decodeIfPresent([Agent].self, forKey: .hidden) ?? []
        at = try values.decodeIfPresent(Int.self, forKey: .at) ?? 0
    }

    /// `agents` in the person's order; ones not in it yet come last, as Studio lists them.
    func arranged(_ agents: [StudioAgent]) -> [StudioAgent] {
        guard !order.isEmpty else { return agents }
        let present = Set(agents.map(\.id))
        let places = agents.enumerated().map { offset, agent in
            let place = order.firstIndex { $0.id == agent.id }
                ?? order.firstIndex { $0.name == Agent(agent).name && !present.contains($0.id) }
            return (agent: agent, place: place ?? Int.max, offset: offset)
        }
        return places.sorted { ($0.place, $0.offset) < ($1.place, $1.offset) }.map(\.agent)
    }

    func isHidden(_ agent: StudioAgent) -> Bool {
        hidden.contains { $0.id == agent.id }
    }

    /// The agents the Room lists, in the person's order.
    func shown(_ agents: [StudioAgent]) -> [StudioAgent] {
        arranged(agents).filter { !isHidden($0) }
    }

    /// The agent the Room opens on, among the ones it lists: the one chosen,
    /// or the one of its name that joined in its place. Two of that name are
    /// never guessed between, one of them hidden or not.
    func opener(_ agents: [StudioAgent]) -> StudioAgent? {
        guard let first else { return nil }
        let listed = shown(agents)
        if let agent = listed.first(where: { $0.id == first.id }) { return agent }
        guard !agents.contains(where: { $0.id == first.id }) else { return nil }
        let named = agents.filter { Agent($0).name == first.name }
        return named.count == 1 && !isHidden(named[0]) ? named[0] : nil
    }

    /// The Room opens on `agent` from now on; nil goes back to Conduit's own pick.
    mutating func open(on agent: StudioAgent?) {
        first = agent.map(Agent.init)
    }

    /// Takes `agent` off the Room's list; the Room no longer opens on it.
    mutating func hide(_ agent: StudioAgent, among agents: [StudioAgent]) {
        guard !isHidden(agent) else { return }
        if opener(agents)?.id == agent.id { first = nil }
        hidden.append(Agent(agent))
    }

    mutating func unhide(_ agent: StudioAgent) {
        hidden.removeAll { $0.id == agent.id }
    }

    /// A row of the listed agents moved; hidden ones keep their order after
    /// them, then ones the film doesn't list now, for when they're back.
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int, among agents: [StudioAgent]) {
        var listed = shown(agents)
        listed.move(fromOffsets: source, toOffset: destination)
        let here = (listed + arranged(agents).filter { isHidden($0) }).map(Agent.init)
        // one of its name that wasn't in the order yet took its place; one that was is another agent
        let joined = Set(here.filter { agent in !order.contains { $0.id == agent.id } }.map(\.name))
        order = here + order.filter { gone in !joined.contains(gone.name) && !here.contains { $0.id == gone.id } }
    }
}

/// Every film's choices on this device, by dashboard, then film.
@MainActor
final class StudioRoomChoicesStore: ObservableObject {
    static let shared = StudioRoomChoicesStore()
    static let key = "conduit.studio.rooms.v1"
    static let syncKey = "studio.rooms"
    /// The host refuses a synced value over 16 KB, and the whole sync with
    /// it: the films changed longest ago stay on this device only.
    static let maxSyncedBytes = 12 * 1024
    /// The films kept per dashboard, the ones changed last.
    static let maxFilms = 200

    @Published private(set) var rooms: [String: [String: StudioRoomChoices]]
    private let defaults: UserDefaults
    private let now: () -> Date

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        rooms = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: [String: StudioRoomChoices]].self, from: $0) } ?? [:]
    }

    func choices(dashboard: String, film: String) -> StudioRoomChoices {
        rooms[dashboard]?[film] ?? StudioRoomChoices()
    }

    func change(dashboard: String, film: String, _ edit: (inout StudioRoomChoices) -> Void) {
        let before = choices(dashboard: dashboard, film: film)
        var after = before
        edit(&after)
        guard after != before else { return }
        // Later than what it replaces even where another device's clock runs ahead.
        after.at = max(Int(now().timeIntervalSince1970), before.at + 1)
        keep(rooms[dashboard, default: [:]].merging([film: after]) { $1 }, dashboard: dashboard)
    }

    /// What this dashboard's host gets: each film's choices as JSON, the
    /// newest first while they fit; nil with none.
    func synced(dashboard: String) -> [String: Any]? {
        var value: [String: Any] = [:]
        var bytes = 2
        for (film, choices) in Self.newestFirst(rooms[dashboard] ?? [:]) {
            guard let data = try? JSONEncoder().encode(choices),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            // Counted at its longest: a letter outside ASCII may be written as six bytes.
            let size = (String(data: data, encoding: .utf8) ?? "").utf16.reduce(film.utf8.count + 8) { $0 + ($1 < 128 ? 1 : 6) }
            guard bytes + size <= Self.maxSyncedBytes else { continue }
            bytes += size
            value[film] = object
        }
        return value.isEmpty ? nil : value
    }

    /// The host's copy, film by film: the newer choice stays, so a copy kept
    /// for another profile, or one from before a change here, never puts an
    /// older one back. Two of the same second settle on the host's.
    func takeSynced(_ value: Any?, dashboard: String) {
        guard let films = value as? [String: Any] else { return }
        let kept = rooms[dashboard] ?? [:]
        var merged = kept
        for (film, raw) in films where StudioFilmsClient.isFilmID(film) {
            guard JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let choices = try? JSONDecoder().decode(StudioRoomChoices.self, from: data),
                  choices.at >= (kept[film]?.at ?? 0) else { continue }
            merged[film] = choices
        }
        if merged != kept { keep(merged, dashboard: dashboard) }
    }

    /// Signed out of the dashboard, or removed it: its films' choices go too,
    /// and the next sign-in takes the host's.
    func forget(dashboard: String) {
        guard rooms.removeValue(forKey: dashboard) != nil else { return }
        save()
    }

    private func keep(_ films: [String: StudioRoomChoices], dashboard: String) {
        rooms[dashboard] = Dictionary(uniqueKeysWithValues: Self.newestFirst(films).prefix(Self.maxFilms).map { ($0.key, $0.value) })
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rooms) { defaults.set(data, forKey: Self.key) }
    }

    private static func newestFirst(_ films: [String: StudioRoomChoices]) -> [(key: String, value: StudioRoomChoices)] {
        films.sorted { ($1.value.at, $0.key) < ($0.value.at, $1.key) }
    }
}
