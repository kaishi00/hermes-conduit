import XCTest

@testable import Conduit

/// Settings > Multiplayer (designs/cross-owner-agents, C2): the Links this
/// installation keeps, its four words, the host setup for rooms with other
/// people's agents (C2a), and invites made, opened and accepted (C2b).
/// Notifier 0.83 (`room_links.py`, the links routes) and 0.85
/// (`room_setup.py`, `/rooms/setup`), and what a linked person's Hermes can
/// ask (C7, notifier 0.120 `link_asks.py`). An extension, so no new class to
/// plan.
extension GroupChatModelsTests {
    private static let peopleWords = ["amber", "birch", "cedar", "delta"]

    private func peopleLink(
        _ id: String?,
        name: String? = "Mona",
        status: String = "linked",
        words: [String]? = GroupChatModelsTests.peopleWords,
        createdAt: Double? = nil
    ) -> [String: Any] {
        var link: [String: Any] = ["status": status]
        if let id { link["id"] = id }
        if let name { link["name"] = name }
        if let words { link["words"] = words }
        if let createdAt { link["created_at"] = createdAt }
        return link
    }

    private func peopleInvite(_ id: String, name: String = "Eric", expiresAt: Double?) -> [String: Any] {
        var invite: [String: Any] = ["id": id, "name": name]
        if let expiresAt { invite["expires_at"] = expiresAt }
        return invite
    }

    private func peopleList(
        links: [[String: Any]] = [],
        invites: [[String: Any]] = [],
        reading: Bool? = true
    ) -> [String: Any] {
        var answer: [String: Any] = ["ok": true, "links": links, "invites": invites]
        if let reading {
            let mailbox: [String: Any] = ["url": "https://mailbox.example", "reading": reading]
            answer["mailbox"] = mailbox
        }
        return answer
    }

    /// A Hermes that needs everything: notifier 0.85's answer for a named
    /// profile on a host whose API server was never on.
    private func peopleSetupAnswer() -> [String: Any] {
        let server: [String: Any] = [
            "enabled": false, "key_set": false, "profile_key_set": false,
            "address": "127.0.0.1:8642", "running": false, "error": NSNull(),
        ]
        let choices: [[String: Any]] = [
            ["id": "web", "label": "Web search", "description": "Search the web and read pages"],
            ["id": "vision", "label": "Vision", "description": "Look at images"],
            ["id": "x_search", "label": "X search", "description": "Search posts on X"],
        ]
        return [
            "ok": true,
            "ready": false,
            "needs": ["api_server", "ceiling", "plugin_tools", "restart"],
            "changes": ["api_server_key", "profile_key", "ceiling", "plugin_tools"],
            "blockers": [[String: Any]](),
            "profile": "furina",
            "api_server": server,
            "ceiling": ["vision", "web"],
            "choices": choices,
            "approvals": "manual",
            "policy": NSNull(),
        ]
    }

    // MARK: - Links

    @MainActor
    func testRoomLinksListReadsLinksInvitesAndTheMailbox() async throws {
        let client = RoomLinksClient { path, method, body, timeout in
            XCTAssertEqual(path, "/api/plugins/conduit_push/rooms/links")
            XCTAssertEqual(method, "GET")
            XCTAssertNil(body)
            XCTAssertNil(timeout)
            return self.peopleList(links: [
                self.peopleLink("lk1", createdAt: 1_790_000_000),
                self.peopleLink("lk2", name: "Laifu", status: "waiting", words: ["echo", "fable", "grove", "harbor"], createdAt: 1_790_000_100.5),
                // A status a newer plugin adds is kept as it is.
                self.peopleLink("lk3", name: "Kazuha", status: "paused"),
                // What the page can't show is left out: no id, no name, three words.
                self.peopleLink(nil, name: "Venti"),
                self.peopleLink("lk5", name: nil),
                self.peopleLink("lk6", name: "Xiao", words: ["echo", "fable", "grove"]),
            ], invites: [
                self.peopleInvite("inv1", expiresAt: 1_790_086_400),
                self.peopleInvite("inv2", expiresAt: nil),
            ])
        }
        let list = try await client.list()
        XCTAssertEqual(list.links, [
            RoomLink(id: "lk1", name: "Mona", status: "linked", words: Self.peopleWords,
                     createdAt: Date(timeIntervalSince1970: 1_790_000_000)),
            RoomLink(id: "lk2", name: "Laifu", status: "waiting", words: ["echo", "fable", "grove", "harbor"],
                     createdAt: Date(timeIntervalSince1970: 1_790_000_100.5)),
            RoomLink(id: "lk3", name: "Kazuha", status: "paused", words: Self.peopleWords, createdAt: nil),
        ])
        XCTAssertEqual(list.invites, [
            RoomLinkInvite(id: "inv1", name: "Eric", expiresAt: Date(timeIntervalSince1970: 1_790_086_400)),
        ])
        XCTAssertTrue(list.mailboxReading)

        // Nothing reading the mailbox, or no mailbox in the answer, reads as
        // not reading.
        XCTAssertFalse(try RoomLinksClient.parseList(peopleList(reading: false)).mailboxReading)
        XCTAssertEqual(try RoomLinksClient.parseList(peopleList(reading: nil)), RoomLinksList(links: [], invites: [], mailboxReading: false))
    }

    @MainActor
    func testRoomLinksRoutesTakeNoProfileAndMailboxCallsWaitLonger() async throws {
        var asked: [(path: String, method: String, timeout: Int?)] = []
        let client = RoomLinksClient { path, method, body, timeout in
            XCTAssertNil(body)
            asked.append((path, method, timeout))
            if path.hasSuffix("/identity") { return ["ok": true, "crypto": true, "words": NSNull()] }
            if path.contains("invite_id=") { return ["ok": true, "cancelled": true] }
            if method == "DELETE" { return ["ok": true, "removed": false] }
            return self.peopleList()
        }
        _ = try await client.identity()
        _ = try await client.list()
        let removed = try await client.unlink("lk 1&x")
        let cancelled = try await client.cancel(inviteID: "inv/1")
        // Already gone reads as false, not as a failure.
        XCTAssertFalse(removed)
        XCTAssertTrue(cancelled)
        XCTAssertEqual(asked.map(\.path), [
            "/api/plugins/conduit_push/rooms/identity",
            "/api/plugins/conduit_push/rooms/links",
            "/api/plugins/conduit_push/rooms/links?link_id=lk%201%26x",
            "/api/plugins/conduit_push/rooms/links/invites?invite_id=inv%2F1",
        ])
        XCTAssertEqual(asked.map(\.method), ["GET", "GET", "DELETE", "DELETE"])
        // Unlink and cancel wait on the rooms mailbox, past the plugin's own
        // 50 s; the reads keep the dashboard request's 12 s.
        XCTAssertEqual(asked.map(\.timeout), [nil, nil, 55_000, 55_000])
        XCTAssertEqual(RoomLinksClient.mailboxTimeoutMilliseconds, 55_000)
        // Links are the installation's: no route names a profile.
        XCTAssertFalse(asked.contains { $0.path.contains("profile=") })
    }

    func testRoomLinksRefusalsShowThePluginsWords() {
        // The plugin's answers for the rooms mailbox, in its own words.
        let timedOut = "The rooms mailbox didn't answer in time; look at the Links again in a minute"
        XCTAssertEqual(RoomLinksClient.message(for: DashboardTicketBridgeError.http(status: 504, detail: timedOut)), timedOut)
        let kept = "The mailbox is busy. This Hermes keeps the accept and tries it again while the invite lasts"
        XCTAssertEqual(RoomLinksClient.message(for: DashboardTicketBridgeError.http(status: 503, detail: "  \(kept)\n")), kept)
        let refused = "The rooms mailbox refused it (bad_url)"
        XCTAssertEqual(RoomLinksClient.message(for: DashboardTicketBridgeError.http(status: 502, detail: refused)), refused)
        // A 409 keeps them as every dashboard refusal does.
        let linked = "This Hermes is already linked with Mona; unlink first to link again"
        XCTAssertEqual(RoomLinksClient.message(for: DashboardTicketBridgeError.http(status: 409, detail: linked)), linked)

        // Without words of its own, a 502 is still the dashboard not reaching
        // Hermes, as everywhere else.
        for detail in ["Bad Gateway", "", AppLocalization.string("Dashboard request failed (\(String(502))).", table: .connection)] {
            let error = DashboardTicketBridgeError.http(status: 502, detail: detail)
            XCTAssertEqual(RoomLinksClient.message(for: error), UserFacingError.message(for: error))
            XCTAssertNil(DashboardTicketBridgeError.meaningfulDetail(detail, status: 502))
        }
        XCTAssertEqual(RoomLinksClient.message(for: HermesError.invalidResponse), UserFacingError.message(for: HermesError.invalidResponse))
    }

    func testRoomIdentityReadsWordsAndCrypto() throws {
        let words = Self.peopleWords
        XCTAssertEqual(try RoomLinksClient.parseIdentity(["ok": true, "crypto": true, "words": words]),
                       RoomIdentity(words: words, crypto: true))
        // Before the first invite or accept made the keys.
        XCTAssertEqual(try RoomLinksClient.parseIdentity(["ok": true, "crypto": true, "words": NSNull()]),
                       RoomIdentity(words: nil, crypto: true))
        // A Hermes without Python's cryptography package.
        XCTAssertEqual(try RoomLinksClient.parseIdentity(["ok": true, "crypto": false]),
                       RoomIdentity(words: nil, crypto: false))
        // Anything but four words is none.
        XCTAssertNil(try RoomLinksClient.parseIdentity(["ok": true, "crypto": true, "words": ["amber", "birch", "cedar"]]).words)
        XCTAssertThrowsError(try RoomLinksClient.parseIdentity(["ok": true, "words": words]))
    }

    func testALinksStatusSaysWhatToDo() {
        let mona = RoomLink(id: "lk1", name: "Mona", status: "linked", words: Self.peopleWords, createdAt: nil)
        XCTAssertEqual(PeopleSettingsText.status(of: mona), AppLocalization.string("Linked", table: .rooms))
        let waiting = RoomLink(id: "lk2", name: "Laifu", status: "waiting", words: Self.peopleWords, createdAt: nil)
        XCTAssertEqual(PeopleSettingsText.status(of: waiting), AppLocalization.string("Waiting for \("Laifu")'s Hermes to confirm", table: .rooms))
        let unanswered = RoomLink(id: "lk3", name: "Kazuha", status: "unanswered", words: Self.peopleWords, createdAt: nil)
        XCTAssertEqual(PeopleSettingsText.status(of: unanswered),
                       AppLocalization.string("\("Kazuha")'s Hermes never confirmed. Ask them for a new invite.", table: .rooms))
        // A status this build doesn't know shows none.
        let paused = RoomLink(id: "lk4", name: "Venti", status: "paused", words: Self.peopleWords, createdAt: nil)
        XCTAssertNil(PeopleSettingsText.status(of: paused))
        XCTAssertEqual(PeopleSettingsText.words(Self.peopleWords), "amber · birch · cedar · delta")

        // Plugins that differ say whose to update; matching ones, older plugins and waiting Links say nothing.
        let parsed = RoomLinksClient.link(["id": "lk1", "name": "Mona", "status": "linked", "words": Self.peopleWords,
                                           "plugin": "0.167.4", "behind": "theirs"])
        XCTAssertEqual(parsed?.plugin, "0.167.4")
        XCTAssertEqual(parsed.flatMap(PeopleSettingsText.update(for:)), AppLocalization.string(
            "\("Mona")'s Conduit plugin is older than yours, so some of what your rooms share won't reach them. Ask them to update it.",
            table: .rooms))
        var newer = mona
        newer.behind = "yours"
        XCTAssertEqual(PeopleSettingsText.update(for: newer), AppLocalization.string(
            "\("Mona")'s Conduit plugin is newer than yours, so some of what they share isn't reaching you. Update your Conduit plugin.",
            table: .rooms))
        XCTAssertNil(PeopleSettingsText.update(for: mona))
        var waitingBehind = waiting
        waitingBehind.behind = "theirs"
        XCTAssertNil(PeopleSettingsText.update(for: waitingBehind))
        XCTAssertNil(RoomLinksClient.link(["id": "lk1", "name": "Mona", "status": "linked", "words": Self.peopleWords])?.behind)
    }

    @MainActor
    func testAnOwnLinkReadsBothSidesAndMarksOneLink() async throws {
        // Multi-instance plan, Rooms 1: only a Link both sides marked lifts the room rules.
        // No setting shows it (Eric 2026-11-13): Conduit marks Links between Hermes it holds.
        let parsed = RoomLinksClient.link(["id": "lk1", "name": "Work", "status": "linked", "words": Self.peopleWords,
                                           "own": true, "their_own": false, "own_link": false])
        XCTAssertEqual(parsed.map { [$0.own, $0.theirOwn, $0.ownLink] }, [true, false, false])
        // A plugin before 0.169 says nothing: neither side marked it.
        let older = RoomLinksClient.link(["id": "lk2", "name": "Mona", "status": "linked", "words": Self.peopleWords])
        XCTAssertEqual(older.map { [$0.own, $0.theirOwn, $0.ownLink] }, [false, false, false])

        var asked: [(path: String, method: String, body: [String: Any]?, timeout: Int?)] = []
        let client = RoomLinksClient { path, method, body, timeout in
            asked.append((path, method, body, timeout))
            return ["ok": true, "link": ["id": "lk1", "name": "Work", "status": "linked", "words": Self.peopleWords,
                                         "own": true, "their_own": true, "own_link": true]]
        }
        let marked = try await client.setOwn("lk1", own: true)
        XCTAssertTrue(marked.ownLink)
        XCTAssertEqual(asked.map(\.path), ["/api/plugins/conduit_push/rooms/links/own"])
        XCTAssertEqual(asked.first?.method, "PUT")
        XCTAssertEqual(asked.first?.body?["link_id"] as? String, "lk1")
        XCTAssertEqual(asked.first?.body?["own"] as? Bool, true)
        // It tells the other side through the rooms mailbox.
        XCTAssertEqual(asked.first?.timeout, 55_000)
        let refusing = RoomLinksClient { _, _, _, _ in ["ok": true] }
        do {
            _ = try await refusing.setOwn("lk1", own: false)
            XCTFail("an answer without the Link isn't one")
        } catch {}
    }

    @MainActor
    func testHermesPeersAreReadAndMarkedOnThisHermes() async throws {
        // notifier#1644: Hermes' own peering, marked on this Hermes alone (Eric 2026-12-17).
        var asked: [(path: String, method: String, body: [String: Any]?)] = []
        let client = RoomLinksClient { path, method, body, _ in
            asked.append((path, method, body))
            if method == "GET" {
                return ["ok": true, "peers": [
                    ["peer_id": "install:mona", "handles": ["laifu", "laifu-2"],
                     "rooms": [["room_id": "r1", "name": "Trip"], ["room_id": "r2", "name": " "]], "own": false],
                    ["peer_id": "install:gone", "handles": [], "rooms": [], "own": true],
                    ["peer_id": "", "own": true],
                    ["peer_id": "install:odd"],
                ]]
            }
            return ["ok": true, "peer": ["peer_id": "install:mona", "own": true]]
        }
        let peers = try await client.ownPeers()
        XCTAssertEqual(peers, [RoomOwnPeer(id: "install:mona", handles: ["laifu", "laifu-2"], rooms: ["Trip"], own: false),
                               RoomOwnPeer(id: "install:gone", handles: [], rooms: [], own: true)])
        XCTAssertEqual(peers.map(\.name), ["@laifu, @laifu-2", "install:gone"])
        let marked = try await client.setOwnPeer("install:mona", own: true)
        XCTAssertTrue(marked)
        XCTAssertEqual(asked.map(\.path), ["/api/plugins/conduit_push/rooms/own-peers", "/api/plugins/conduit_push/rooms/own-peers"])
        XCTAssertEqual(asked.last?.method, "PUT")
        XCTAssertEqual(asked.last?.body?["peer_id"] as? String, "install:mona")
        XCTAssertEqual(asked.last?.body?["own"] as? Bool, true)
        // An answer about another peer isn't this one's.
        do {
            _ = try await client.setOwnPeer("install:other", own: true)
            XCTFail("an answer naming another peer isn't one")
        } catch {}
        let refusing = RoomLinksClient { _, _, _, _ in ["ok": true] }
        do {
            _ = try await refusing.ownPeers()
            XCTFail("an answer without peers isn't one")
        } catch {}
    }

    @MainActor
    func testYourOtherHermesBotsAreReadByLink() async throws {
        let answer: [String: Any] = ["ok": true, "links": [
            "own2": ["name": "Lab", "brings": true, "bots": [
                ["profile": "yelan", "handle": "yelan", "display_name": "Yelan", "ready": true],
                ["profile": "codex", "handle": "codex", "display_name": "Codex", "ready": false],
                ["profile": "", "handle": "x", "display_name": "X", "ready": true],
            ]],
            "own1": ["name": "Work", "brings": true, "bots": [
                ["profile": "default", "handle": "hermes", "display_name": "Default", "ready": true],
            ]],
            // A Hermes on an older plugin lists its bots but can't be brought.
            "own3": ["name": "Old", "brings": false, "bots": [
                ["profile": "default", "handle": "hermes", "display_name": "Default", "ready": true],
            ]],
        ]]
        var asked: [(path: String, method: String)] = []
        let client = RoomLinksClient { path, method, _, _ in
            asked.append((path, method))
            return answer
        }
        let bots = try await client.ownBots()
        XCTAssertEqual(asked.map(\.path), ["/api/plugins/conduit_push/rooms/own-bots"])
        XCTAssertEqual(asked.first?.method, "GET")
        XCTAssertEqual(bots.map(\.id), ["own1/default", "own2/yelan", "own2/codex"])
        XCTAssertEqual(bots.map(\.linkName), ["Work", "Lab", "Lab"])
        XCTAssertEqual(bots.map(\.ready), [true, true, false])
        XCTAssertEqual(bots.first?.handle, "hermes")
        XCTAssertThrowsError(try RoomLinksClient.parseOwnBots(["ok": true]))
        XCTAssertThrowsError(try RoomLinksClient.parseOwnBots(["ok": false, "links": [String: Any]()]))
    }

    // MARK: - Host setup

    func testRoomSetupStateReadsWhatThePageShows() throws {
        let state = try RoomSetupClient.parseState(peopleSetupAnswer())
        XCTAssertFalse(state.ready)
        XCTAssertEqual(state.needs, ["api_server", "ceiling", "plugin_tools", "restart"])
        XCTAssertEqual(state.changes, ["api_server_key", "profile_key", "ceiling", "plugin_tools"])
        XCTAssertEqual(state.blockers, [])
        XCTAssertEqual(state.profile, "furina")
        XCTAssertEqual(state.apiServer, RoomSetupState.APIServer(
            enabled: false, keySet: false, profileKeySet: false, address: "127.0.0.1:8642", running: false, error: nil
        ))
        XCTAssertEqual(state.ceiling, ["vision", "web"])
        XCTAssertEqual(state.choices.map(\.id), ["web", "vision", "x_search"])
        XCTAssertEqual(state.label(of: "web"), "Web search")
        // A toolset Hermes gave no choice for shows by its id.
        XCTAssertEqual(state.label(of: "browser"), "browser")
        XCTAssertEqual(state.approvals, "manual")

        // Blockers carry the plugin's words; one without them is left out.
        // An API server's error is trimmed, and a blank one is none.
        var blocked = peopleSetupAnswer()
        let blockers: [[String: Any]] = [
            ["code": "yolo", "message": "HERMES_YOLO_MODE is on for this Hermes, which turns approvals off"],
            ["code": "managed"],
        ]
        blocked["blockers"] = blockers
        var server = blocked["api_server"] as? [String: Any] ?? [:]
        server["error"] = "  port 8642 is taken \n"
        blocked["api_server"] = server
        let read = try RoomSetupClient.parseState(blocked)
        XCTAssertEqual(read.blockers, [RoomSetupState.Blocker(
            code: "yolo", message: "HERMES_YOLO_MODE is on for this Hermes, which turns approvals off"
        )])
        XCTAssertEqual(read.apiServer.error, "port 8642 is taken")
        server["error"] = "   "
        blocked["api_server"] = server
        XCTAssertNil(try RoomSetupClient.parseState(blocked).apiServer.error)
    }

    func testRoomSetupGroupsTheToolsRoomsUseFromTheCustomOnes() throws {
        // A plugin before 0.163 marks none: its default ceiling is what rooms look things up with.
        var olderAnswer = peopleSetupAnswer()
        var olderChoices = olderAnswer["choices"] as? [[String: Any]] ?? []
        olderChoices.append(["id": "session_search", "label": "Session Search", "description": ""])
        olderChoices.append(["id": "terminal", "label": "Terminal", "description": ""])
        olderAnswer["choices"] = olderChoices
        let older = try RoomSetupClient.parseState(olderAnswer)
        XCTAssertEqual(older.lookupChoices.map(\.id), ["web", "vision", "x_search", "session_search"])
        XCTAssertEqual(older.customChoices.map(\.id), ["terminal"])

        var answer = peopleSetupAnswer()
        let choices: [[String: Any]] = [
            ["id": "web", "label": "Web search", "description": "", "lookup": true, "never": [String]()],
            ["id": "skills", "label": "Skills", "description": "", "lookup": false, "never": ["skill_manage"]],
            ["id": "terminal", "label": "Terminal", "description": "", "lookup": false, "never": [String]()],
            // The plugin's mark wins over the older plugins' default ceiling, either way.
            ["id": "vision", "label": "Vision", "description": "", "lookup": false, "never": [String]()],
            ["id": "browser", "label": "Browser", "description": "", "lookup": true, "never": [String]()],
        ]
        answer["choices"] = choices
        let state = try RoomSetupClient.parseState(answer)
        XCTAssertEqual(state.lookupChoices.map(\.id), ["web", "browser"])
        XCTAssertEqual(state.customChoices.map(\.id), ["skills", "terminal", "vision"])
        XCTAssertEqual(state.customChoices.first?.never, ["skill_manage"])
        XCTAssertEqual(PeopleSettingsText.never(state.customChoices[0]),
                       AppLocalization.string("Never in rooms: \("skill_manage")", table: .rooms))
        XCTAssertNil(PeopleSettingsText.never(state.customChoices[1]))
        // The folded group still says which of its tools are on.
        XCTAssertNil(PeopleSettingsText.customOn(state, picked: ["web"]))
        XCTAssertEqual(PeopleSettingsText.customOn(state, picked: ["web", "terminal"]),
                       AppLocalization.string("On: \("Terminal")", table: .rooms))
    }

    func testChangingRoomToolsNamesTheRoomsThatHoldTheAgent() throws {
        func member(_ profile: String?, peer: Bool) -> GroupMember {
            GroupMember(memberID: "m-\(profile ?? "peer")", profile: profile, handle: profile ?? "laifu",
                        displayName: nil, target: ["kind": .string(peer ? "peer" : "local")], extra: [:])
        }
        func room(_ name: String, _ members: [GroupMember], disbanded: Bool = false) -> GroupRoom {
            GroupRoom(roomID: name, name: name, members: members, authorityGatewayID: "gw", authorityEpoch: 1, revision: 1,
                      createdAt: 0, updatedAt: 0, disbandedAt: disbanded ? 1 : nil, latestSeq: 0)
        }
        let rooms = [
            room("Zoo trip", [member("research", peer: false), member(nil, peer: true)]),
            // Only your own agents: it pins nothing.
            room("Just us", [member("research", peer: false), member("default", peer: false)]),
            room("Old", [member("research", peer: false), member(nil, peer: true)], disbanded: true),
            room("Theirs", [member("default", peer: false), member(nil, peer: true)]),
        ]
        var going = copiesCopy(room: "conduit-1")
        going["name"] = "Book club"
        let copies = [try XCTUnwrap(RoomCopiesClient.copy(going)),
                      try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(room: "conduit-2", status: "ended")))]
        XCTAssertEqual(RoomSetupRooms.holding(profile: "research", rooms: rooms, copies: copies), ["Book club", "Zoo trip"])
        XCTAssertEqual(RoomSetupRooms.holding(profile: "writer", rooms: rooms, copies: copies), [])
        XCTAssertNil(RoomSetupRooms.holding(profile: "research", rooms: nil, copies: copies), "not read yet")
        var takenOut = copies[0]
        takenOut.out = ["m-kuro": .removed]
        XCTAssertEqual(RoomSetupRooms.holding(profile: "research", rooms: rooms, copies: [takenOut]), ["Zoo trip"],
                       "taken out of a copy that goes on, it doesn't answer there already")
        XCTAssertEqual(RoomSetupRooms.message(profileName: "Kuro", rooms: ["Book club"]),
                       AppLocalization.string("\("Kuro") then stops answering in \("Book club"), which holds it to the tools it had when it started. New rooms use these.", table: .rooms))
        let both = ["Book club", "Zoo trip"].formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        XCTAssertEqual(RoomSetupRooms.message(profileName: "Kuro", rooms: ["Book club", "Zoo trip"]),
                       AppLocalization.string("\("Kuro") then stops answering in \(both), which hold it to the tools it had when they started. New rooms use these.", table: .rooms))
        XCTAssertEqual(RoomSetupRooms.message(profileName: "Kuro", rooms: nil),
                       AppLocalization.string("\("Kuro") then stops answering in rooms already started with other people's agents, which hold it to the tools it had when they started. New rooms use these.", table: .rooms))
    }

    @MainActor
    func testOnlyACompleteRoomListSaysNoRoomHoldsTheAgent() {
        let suite = "GroupChatModelsTests.People.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No test defaults") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertNil(appState.roomsHoldingTools(of: "research"), "not read yet")
        appState.groupRoomsListed = true
        appState.groupRoomsComplete = false
        XCTAssertNil(appState.roomsHoldingTools(of: "research"), "more pages: a room on one of them may hold it")
        appState.groupRoomsComplete = true
        XCTAssertEqual(appState.roomsHoldingTools(of: "research"), [])
    }

    @MainActor
    func testRoomSetupPostsTheCeilingAndInterruptToTheProfile() async throws {
        var asked: [(path: String, method: String, body: [String: Any]?)] = []
        let client = RoomSetupClient { path, method, body in
            asked.append((path, method, body))
            return self.peopleSetupAnswer()
        }
        _ = try await client.state(profile: "furina")
        _ = try await client.setUp(profile: "furina", ceiling: ["web", "vision"])
        _ = try await client.setUp(profile: "default", ceiling: [], interrupt: true)
        _ = try await client.setUp(profile: "furina", ceiling: nil)
        XCTAssertEqual(asked.map(\.path), [
            "/api/plugins/conduit_push/rooms/setup?profile=furina",
            "/api/plugins/conduit_push/rooms/setup?profile=furina",
            // The default profile asks the bare path, as every profile route.
            "/api/plugins/conduit_push/rooms/setup",
            "/api/plugins/conduit_push/rooms/setup?profile=furina",
        ])
        XCTAssertEqual(asked.map(\.method), ["GET", "POST", "POST", "POST"])
        XCTAssertNil(asked[0].body)
        XCTAssertEqual(asked[1].body?["ceiling"] as? [String], ["web", "vision"])
        XCTAssertEqual(asked[1].body?["interrupt"] as? Bool, false)
        // No tools at all is a ceiling too: the agent only talks.
        XCTAssertEqual(asked[2].body?["ceiling"] as? [String], [])
        XCTAssertEqual(asked[2].body?["interrupt"] as? Bool, true)
        // None keeps the one the profile has.
        XCTAssertNotNil(asked[3].body)
        XCTAssertNil(asked[3].body?["ceiling"])
        XCTAssertEqual(asked[3].body?["interrupt"] as? Bool, false)
    }

    func testSetUpPostsTheToolsPickedOnlyWhenTheyChange() throws {
        // A saved ceiling can name a toolset Hermes no longer has, which a
        // POST naming it is refused for.
        var answer = peopleSetupAnswer()
        answer["ceiling"] = ["browser", "web"]
        let state = try RoomSetupClient.parseState(answer)
        XCTAssertNil(state.ceilingToSave(picking: ["web", "browser"]))
        // Otherwise the tools picked that the plugin lists, in its order.
        XCTAssertEqual(state.ceilingToSave(picking: ["x_search", "web", "browser"]), ["web", "x_search"])
        XCTAssertEqual(state.ceilingToSave(picking: ["browser"]), [])
        XCTAssertEqual(state.ceilingToSave(picking: []), [])
    }

    func testSetUpAsksFirstWhenItChangesACeilingTheSetupSaved() throws {
        // A first setup saves a ceiling whatever is picked.
        let first = try RoomSetupClient.parseState(peopleSetupAnswer())
        XCTAssertFalse(first.changesSavedCeiling(picking: ["web"]))
        XCTAssertFalse(first.changesSavedCeiling(picking: ["vision", "web"]))

        // Once the setup saved one, other tools change it: from Ready, and
        // from Set up when something else needs doing again.
        var answer = peopleSetupAnswer()
        answer["ready"] = true
        answer["needs"] = [String]()
        answer["changes"] = [String]()
        let ready = try RoomSetupClient.parseState(answer)
        XCTAssertTrue(ready.changesSavedCeiling(picking: ["web"]))
        XCTAssertTrue(ready.changesSavedCeiling(picking: ["vision", "web", "x_search"]))
        XCTAssertFalse(ready.changesSavedCeiling(picking: ["web", "vision"]))
        answer["ready"] = false
        answer["needs"] = ["approvals"]
        answer["changes"] = ["approvals"]
        let again = try RoomSetupClient.parseState(answer)
        XCTAssertTrue(again.changesSavedCeiling(picking: []))
        XCTAssertFalse(again.changesSavedCeiling(picking: ["vision", "web"]))
    }

    // MARK: - MCP servers (notifier #500)

    private func peopleSetupAnswerWithServers(saved: [String] = []) -> [String: Any] {
        var answer = peopleSetupAnswer()
        answer["mcp_servers"] = saved
        let offered: [[String: Any]] = [["id": "github"], ["id": "notes"], ["id": ""], ["name": "mail"]]
        answer["mcp_choices"] = offered
        return answer
    }

    func testRoomSetupReadsTheMCPServersTheCeilingNames() throws {
        let state = try RoomSetupClient.parseState(peopleSetupAnswerWithServers(saved: ["github"]))
        XCTAssertEqual(state.mcpServers, ["github"])
        // Rows without an id are left out.
        XCTAssertEqual(state.mcpChoices, ["github", "notes"])
        // A plugin before 0.125 has neither: no servers, and none to offer.
        let older = try RoomSetupClient.parseState(peopleSetupAnswer())
        XCTAssertEqual(older.mcpServers, [])
        XCTAssertNil(older.mcpChoices)
        XCTAssertNil(older.mcpServersToSave(picking: ["github"]))
        XCTAssertFalse(older.changesSavedCeiling(picking: ["vision", "web"], servers: ["github"]))
    }

    func testSetUpPostsTheMCPServersPickedOnlyWhenTheyChange() throws {
        let state = try RoomSetupClient.parseState(peopleSetupAnswerWithServers(saved: ["github"]))
        XCTAssertNil(state.mcpServersToSave(picking: ["github"]))
        XCTAssertNil(state.mcpServersToSave(picking: nil))
        XCTAssertEqual(state.mcpServersToSave(picking: ["notes", "github"]), ["github", "notes"])
        // None is a choice too: no_mcp is back.
        XCTAssertEqual(state.mcpServersToSave(picking: []), [])
        // A server the plugin doesn't offer isn't posted.
        XCTAssertEqual(state.mcpServersToSave(picking: ["notes", "mail"]), ["notes"])
    }

    func testAChosenServerHermesTurnedOffStaysChosen() throws {
        // Saved github and mail; Hermes turned mail off, so it has no switch.
        var answer = peopleSetupAnswerWithServers(saved: ["github", "mail"])
        answer["ready"] = true
        answer["needs"] = [String]()
        answer["changes"] = [String]()
        let state = try RoomSetupClient.parseState(answer)
        XCTAssertEqual(state.mcpServersTurnedOff, ["mail"])
        XCTAssertEqual(state.mcpServersInUse, ["github"])
        // Unchanged switches post nothing, whether or not the picked set has mail.
        XCTAssertNil(state.mcpServersToSave(picking: ["github", "mail"]))
        XCTAssertNil(state.mcpServersToSave(picking: ["github"]))
        XCTAssertFalse(state.changesSavedCeiling(picking: ["vision", "web"], servers: ["github", "mail"]))
        // Changing a switch sends mail along, so it stays chosen (and off).
        XCTAssertEqual(state.mcpServersToSave(picking: ["github", "mail", "notes"]), ["github", "notes", "mail"])
        XCTAssertEqual(state.mcpServersToSave(picking: ["mail"]), ["mail"])
        XCTAssertTrue(state.changesSavedCeiling(picking: ["vision", "web"], servers: ["mail"]))
        // Ready names only the one whose tools can run.
        let list = ["github"].formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        XCTAssertEqual(PeopleSettingsText.mcpServers(state, profileName: "Furina"),
                       AppLocalization.string("MCP servers too: \(list), in rooms whose Custom choice names their tools.", table: .rooms))
    }

    func testChangingTheMCPServersOfASavedCeilingAsksFirst() throws {
        var answer = peopleSetupAnswerWithServers(saved: ["github"])
        answer["ready"] = true
        answer["needs"] = [String]()
        answer["changes"] = [String]()
        let ready = try RoomSetupClient.parseState(answer)
        XCTAssertFalse(ready.changesSavedCeiling(picking: ["vision", "web"], servers: ["github"]))
        XCTAssertTrue(ready.changesSavedCeiling(picking: ["vision", "web"], servers: []))
        XCTAssertTrue(ready.changesSavedCeiling(picking: ["vision", "web"], servers: ["github", "notes"]))
        // A first setup saves a ceiling whatever is picked.
        let first = try RoomSetupClient.parseState(peopleSetupAnswerWithServers())
        XCTAssertFalse(first.changesSavedCeiling(picking: ["web"], servers: ["github"]))
    }

    @MainActor
    func testRoomSetupPostsTheMCPServers() async throws {
        var bodies: [[String: Any]?] = []
        let client = RoomSetupClient { _, _, body in
            bodies.append(body)
            return self.peopleSetupAnswerWithServers()
        }
        _ = try await client.setUp(profile: "furina", ceiling: nil, mcpServers: ["github"])
        _ = try await client.setUp(profile: "furina", ceiling: nil, mcpServers: [])
        _ = try await client.setUp(profile: "furina", ceiling: ["web"])
        XCTAssertEqual(bodies[0]?["mcp_servers"] as? [String], ["github"])
        XCTAssertNil(bodies[0]?["ceiling"])
        XCTAssertEqual(bodies[1]?["mcp_servers"] as? [String], [])
        // Without them, the saved ones stay.
        XCTAssertNil(bodies[2]?["mcp_servers"])
    }

    func testReadySaysWhichMCPServersRoomsMayUse() throws {
        let none = try RoomSetupClient.parseState(peopleSetupAnswerWithServers())
        XCTAssertNil(PeopleSettingsText.mcpServers(none, profileName: "Furina"))
        let two = try RoomSetupClient.parseState(peopleSetupAnswerWithServers(saved: ["github", "notes"]))
        let list = ["github", "notes"].formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        XCTAssertEqual(PeopleSettingsText.mcpServers(two, profileName: "Furina"),
                       AppLocalization.string("MCP servers too: \(list), in rooms whose Custom choice names their tools.", table: .rooms))
    }

    @MainActor
    func testRoomSetupResultReadsTheRestart() async throws {
        var answer = peopleSetupAnswer()
        answer["changed"] = ["api_server_key", "ceiling"]
        let busy: [String: Any] = ["started": false, "busy": true, "error": "  2 chats are running on this gateway. \n"]
        answer["restart"] = busy
        let client = RoomSetupClient { _, _, _ in answer }

        let waits = try await client.setUp(profile: "furina", ceiling: ["web"])
        XCTAssertEqual(waits.changed, ["api_server_key", "ceiling"])
        XCTAssertEqual(waits.restart, RoomSetupResult.Restart(started: false, busy: true, error: "2 chats are running on this gateway."))
        XCTAssertEqual(waits.state.profile, "furina")

        let started: [String: Any] = ["started": true, "busy": false, "error": NSNull()]
        answer["restart"] = started
        let restarts = try await client.setUp(profile: "furina", ceiling: ["web"], interrupt: true)
        XCTAssertEqual(restarts.restart, RoomSetupResult.Restart(started: true, busy: false, error: nil))

        // The API server already ran: no restart, and nothing was changed.
        answer.removeValue(forKey: "restart")
        answer.removeValue(forKey: "changed")
        let quiet = try await client.setUp(profile: "furina", ceiling: ["web"])
        XCTAssertNil(quiet.restart)
        XCTAssertEqual(quiet.changed, [])
    }

    func testSetUpSaysWhatItChanges() throws {
        let state = try RoomSetupClient.parseState(peopleSetupAnswer())
        XCTAssertEqual(PeopleSettingsText.setupLines(state, profileName: "Furina"), [
            AppLocalization.string("Turn on Hermes' API server at \("127.0.0.1:8642"), with a new key that stays on your Hermes", table: .rooms),
            AppLocalization.string("Give \("Furina") its own key for the API server, which serves a profile's agent only with that profile's key", table: .rooms),
            AppLocalization.string("Save the tools rooms may let \("Furina") use", table: .rooms),
            AppLocalization.string("Keep tools that plugins and Hermes updates add out of rooms until you add them here", table: .rooms),
            AppLocalization.string("Restart the gateway, which starts the API server", table: .rooms),
        ])

        // A key it has, a port that moved, approvals that were off, and an
        // API server already running.
        var answer = peopleSetupAnswer()
        answer["changes"] = ["api_server_port", "approvals"]
        answer["needs"] = ["api_server", "approvals"]
        let other = try RoomSetupClient.parseState(answer)
        XCTAssertEqual(PeopleSettingsText.setupLines(other, profileName: "Furina"), [
            AppLocalization.string("Turn on Hermes' API server at \("127.0.0.1:8642"), with the key it has", table: .rooms),
            AppLocalization.string("Turn \("Furina")'s approvals back on, since rooms refuse an agent that runs tools without asking", table: .rooms),
        ])

        XCTAssertEqual(PeopleSettingsText.tools(state, profileName: "Furina"), AppLocalization.string(
            "Rooms may let \("Furina") use \(["Vision", "Web search"].formatted(.list(type: .and).locale(AppLocalization.formattingLocale))).", table: .rooms
        ))
        answer["ceiling"] = [String]()
        XCTAssertEqual(PeopleSettingsText.tools(try RoomSetupClient.parseState(answer), profileName: "Furina"),
                       AppLocalization.string("Rooms can't let \("Furina") use tools: it only talks there.", table: .rooms))
    }

    // MARK: - Invites (C2b)

    /// An invite as the plugin writes one: base64url without padding.
    private static let peopleInviteText = "conduit://link/eyJ2IjoxLCJuYW1lIjoiRXJpYyJ9"

    private func peoplePreview(expired: Bool = false, own: Bool = false, linkedAs: Any = NSNull()) -> [String: Any] {
        [
            "ok": true, "name": "Eric", "words": Self.peopleWords, "mailbox": "rooms.milim.dev",
            "expires_at": 1_790_086_400, "expired": expired, "own": own, "linked_as": linkedAs,
        ]
    }

    func testRoomLinkURLTakesOnlyConduitLinkInvites() throws {
        let text = Self.peopleInviteText
        XCTAssertEqual(RoomLinkURL(text)?.text, text)
        XCTAssertEqual(RoomLinkURL(url: try XCTUnwrap(URL(string: text)))?.text, text)
        // Trimmed, and sent in the plugin's spelling whatever the case of its
        // scheme and host. The payload keeps its own.
        XCTAssertEqual(RoomLinkURL("  \(text)\n")?.text, text)
        XCTAssertEqual(RoomLinkURL("CONDUIT://Link/eyJ2IjoxLCJuYW1lIjoiRXJpYyJ9")?.text, text)
        XCTAssertEqual(RoomLinkURL("conduit://link/ABCD_-xy")?.text, "conduit://link/ABCD_-xy")

        // Other links, and payloads the plugin can't read.
        for other in [
            "https://link/eyJ2IjoxfQ", "xconduit://link/eyJ2IjoxfQ", "conduit://connect?url=example.com",
            "conduit://session/abc", "conduit://links/eyJ2IjoxfQ", "conduit://link", "conduit://link/",
            "conduit://link/eyJ2Ijox+Q", "conduit://link/eyJ2Ijox/Q", "conduit://link/eyJ2IjoxfQ==",
            "conduit://link/eyJ2IjoxfQ?x=1", "conduit://link/eyJ2IjoxfQ#x", "conduit://link/eyJ2 IjoxfQ",
            // Five characters: base64 never ends with one left over.
            "conduit://link/abcde",
        ] {
            XCTAssertNil(RoomLinkURL(other), other)
        }
        // Up to the plugin's 2,048 characters.
        let longest = RoomLinkURL.prefix + String(repeating: "A", count: 2_032)
        XCTAssertEqual(RoomLinkURL(longest)?.text.count, 2_047)
        XCTAssertNil(RoomLinkURL(longest + "AA"))

        // Pasted with words around it.
        XCTAssertEqual(RoomLinkURL.find(in: "Link with me: \(text). See you!")?.text, text)
        XCTAssertEqual(RoomLinkURL.find(in: "(Conduit://LINK/eyJ2IjoxLCJuYW1lIjoiRXJpYyJ9)")?.text, text)
        XCTAssertNil(RoomLinkURL.find(in: "conduit://session/abc"))
        XCTAssertNil(RoomLinkURL.find(in: "No invite here"))
    }

    func testRoomLinkURLNeverShowsItsPayload() throws {
        let invite = try XCTUnwrap(RoomLinkURL(Self.peopleInviteText))
        let payload = String(Self.peopleInviteText.dropFirst(RoomLinkURL.prefix.count))
        // Its token links whoever holds it with the inviter.
        for shown in [invite.description, invite.debugDescription, String(describing: invite), String(reflecting: invite), "\(invite)"] {
            XCTAssertFalse(shown.contains(payload), shown)
        }
        var dumped = ""
        dump(invite, to: &dumped)
        XCTAssertFalse(dumped.contains(payload), dumped)
        XCTAssertFalse(Mirror(reflecting: invite).children.contains { "\($0.value)".contains(payload) })
    }

    func testAnInvitesQRCodeHoldsTheLongestInvite() throws {
        let longest = try XCTUnwrap(RoomLinkURL(RoomLinkURL.prefix + String(repeating: "A", count: 2_032)))
        let image = try XCTUnwrap(RoomLinkQRCode.image(for: longest.text))
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertEqual(image.size.width, image.size.height)
    }

    @MainActor
    func testInvitePreviewAndAcceptPathsBodiesAndTimeouts() async throws {
        let text = Self.peopleInviteText
        let words = Self.peopleWords
        var asked: [(path: String, method: String, body: [String: Any]?, timeout: Int?)] = []
        let client = RoomLinksClient { path, method, body, timeout in
            asked.append((path, method, body, timeout))
            switch path {
            case "/api/plugins/conduit_push/rooms/links/invites":
                let invite: [String: Any] = ["id": "inv1", "name": "Eric", "expires_at": 1_790_086_400]
                return ["ok": true, "url": text, "invite": invite, "words": words]
            case "/api/plugins/conduit_push/rooms/links/preview":
                return self.peoplePreview()
            default:
                return ["ok": true, "link": self.peopleLink("lk9", name: "Eric", status: "waiting", createdAt: 1_790_000_000)]
            }
        }
        let made = try await client.invite(name: "Eric")
        XCTAssertEqual(made.url.text, text)
        XCTAssertEqual(made.invite, RoomLinkInvite(id: "inv1", name: "Eric", expiresAt: Date(timeIntervalSince1970: 1_790_086_400)))
        XCTAssertEqual(made.words, words)
        let invite = try XCTUnwrap(RoomLinkURL(text))
        let preview = try await client.preview(invite)
        XCTAssertEqual(preview, RoomLinkPreview(
            name: "Eric", words: words, mailbox: "rooms.milim.dev",
            expiresAt: Date(timeIntervalSince1970: 1_790_086_400), expired: false, own: false, linkedAs: nil
        ))
        let link = try await client.accept(invite, name: "Mona")
        XCTAssertEqual(link, RoomLink(
            id: "lk9", name: "Eric", status: "waiting", words: words, createdAt: Date(timeIntervalSince1970: 1_790_000_000)
        ))

        XCTAssertEqual(asked.map(\.path), [
            "/api/plugins/conduit_push/rooms/links/invites",
            "/api/plugins/conduit_push/rooms/links/preview",
            "/api/plugins/conduit_push/rooms/links",
        ])
        XCTAssertEqual(asked.map(\.method), ["POST", "POST", "POST"])
        XCTAssertEqual(asked[0].body as? [String: String], ["name": "Eric"])
        // The invite goes to the plugin, which alone reads it, as it came.
        XCTAssertEqual(asked[1].body as? [String: String], ["url": text])
        XCTAssertEqual(asked[2].body as? [String: String], ["url": text, "name": "Mona"])
        // Making and accepting an invite wait on the rooms mailbox; a
        // preview keeps the dashboard request's own time.
        XCTAssertEqual(asked.map(\.timeout), [55_000, nil, 55_000])
        // Links are the installation's: no route names a profile.
        XCTAssertFalse(asked.contains { $0.path.contains("profile=") })

        // An invite answer whose link isn't an invite, and an accept without
        // its Link, aren't read as done.
        let odd = RoomLinksClient { _, _, _, _ in
            let invite: [String: Any] = ["id": "inv1", "name": "Eric", "expires_at": 1_790_086_400]
            return ["ok": true, "url": "https://example.com/invite", "invite": invite, "words": words]
        }
        do {
            _ = try await odd.invite(name: "Eric")
            XCTFail("An invite answer without an invite read as made")
        } catch HermesError.invalidResponse {}
        let bare = RoomLinksClient { _, _, _, _ in ["ok": true] }
        do {
            _ = try await bare.accept(invite, name: "Mona")
            XCTFail("An accept answer without its Link read as done")
        } catch HermesError.invalidResponse {}
    }

    func testPreviewReadsExpiredOwnAndLinkedAs() throws {
        XCTAssertNil(try RoomLinksClient.parsePreview(peoplePreview()).stop)
        XCTAssertEqual(try RoomLinksClient.parsePreview(peoplePreview(expired: true)).stop, .expired)
        XCTAssertEqual(try RoomLinksClient.parsePreview(peoplePreview(own: true)).stop, .own)
        // Your own invite says so, even once it ran out.
        XCTAssertEqual(try RoomLinksClient.parsePreview(peoplePreview(expired: true, own: true)).stop, .own)
        let linked = try RoomLinksClient.parsePreview(peoplePreview(linkedAs: "lk1"))
        XCTAssertEqual(linked.linkedAs, "lk1")
        XCTAssertEqual(linked.stop, .linked("lk1"))
        XCTAssertNil(try RoomLinksClient.parsePreview(peoplePreview(linkedAs: "")).linkedAs)

        // Without what the sheet shows, it's no preview.
        for key in ["ok", "name", "words", "mailbox", "expires_at", "expired", "own"] {
            var answer = peoplePreview()
            answer.removeValue(forKey: key)
            XCTAssertThrowsError(try RoomLinksClient.parsePreview(answer), key)
        }
        var refused = peoplePreview()
        refused["ok"] = false
        XCTAssertThrowsError(try RoomLinksClient.parsePreview(refused))

        // What the sheet says in place of Link.
        XCTAssertEqual(RoomLinkSheetText.stop(.own, name: "Eric", existing: nil),
                       AppLocalization.string("This invite is from your own Hermes. Send it to the person you're linking with.", table: .rooms))
        XCTAssertEqual(RoomLinkSheetText.stop(.expired, name: "Eric", existing: nil),
                       AppLocalization.string("This invite has run out. Ask \("Eric") for a new one.", table: .rooms))
        // The Link's own name, as this Hermes keeps it, where the list has it.
        let existing = RoomLink(id: "lk1", name: "Eric M.", status: "linked", words: Self.peopleWords, createdAt: nil)
        XCTAssertEqual(RoomLinkSheetText.stop(.linked("lk1"), name: "Eric", existing: existing),
                       AppLocalization.string("Your Hermes is already linked with \("Eric M.").", table: .rooms))
        XCTAssertEqual(RoomLinkSheetText.stop(.linked("lk1"), name: "Eric", existing: nil),
                       AppLocalization.string("Your Hermes is already linked with \("Eric").", table: .rooms))
    }

    @MainActor
    func testOpeningAnInviteOpensItsSheetAndNothingElse() throws {
        let suite = "GroupChatModelsTests.People.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No test defaults") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let text = Self.peopleInviteText
        let url = try XCTUnwrap(URL(string: text))

        XCTAssertTrue(appState.routeRoomLink(url))
        XCTAssertEqual(appState.pendingRoomLink?.text, text)
        // Nothing else reads it: not as a chat or Settings link, from inside
        // the app or outside, nor as a sign-in code.
        XCTAssertNil(ConduitAppLink(url: url))
        XCTAssertNil(ConduitAppLink(externalURL: url))
        XCTAssertFalse(appState.routeConnectLink(url))
        XCTAssertNil(appState.pendingConnectLink)

        // An invite Conduit can't read is still an invite: it opens nothing.
        appState.pendingRoomLink = nil
        XCTAssertTrue(appState.routeRoomLink(try XCTUnwrap(URL(string: "conduit://link/abcde"))))
        XCTAssertNil(appState.pendingRoomLink)
        // Other links aren't invites.
        for other in ["conduit://session/abc", "conduit://connect?url=example.com", "conduit://settings/voice", "https://link/abc"] {
            XCTAssertFalse(appState.routeRoomLink(try XCTUnwrap(URL(string: other))), other)
        }
        XCTAssertNil(appState.pendingRoomLink)
    }

    // MARK: - Refusals

    @MainActor
    func testRoomLinksAndSetupRefuseAnAnswerThatIsntOk() async throws {
        var list = peopleList()
        list.removeValue(forKey: "ok")
        XCTAssertThrowsError(try RoomLinksClient.parseList(list))
        list["ok"] = false
        XCTAssertThrowsError(try RoomLinksClient.parseList(list))
        list["ok"] = true
        XCTAssertNoThrow(try RoomLinksClient.parseList(list))
        // Without what the page shows.
        list.removeValue(forKey: "invites")
        XCTAssertThrowsError(try RoomLinksClient.parseList(list))
        XCTAssertThrowsError(try RoomLinksClient.parseIdentity(["ok": false, "crypto": true]))

        var setup = peopleSetupAnswer()
        setup["ok"] = false
        XCTAssertThrowsError(try RoomSetupClient.parseState(setup))
        setup["ok"] = true
        setup.removeValue(forKey: "api_server")
        XCTAssertThrowsError(try RoomSetupClient.parseState(setup))
        var unready = peopleSetupAnswer()
        unready.removeValue(forKey: "ready")
        XCTAssertThrowsError(try RoomSetupClient.parseState(unready))

        // An unlink or a cancel whose answer doesn't say how it went isn't
        // read as done.
        let vague = RoomLinksClient { _, _, _, _ in ["ok": true] }
        do {
            _ = try await vague.unlink("lk1")
            XCTFail("An unlink without removed read as done")
        } catch HermesError.invalidResponse {}
        do {
            _ = try await vague.cancel(inviteID: "inv1")
            XCTFail("A cancel without cancelled read as done")
        } catch HermesError.invalidResponse {}
        let refused = RoomSetupClient { _, _, _ in ["ok": false] }
        do {
            _ = try await refused.setUp(profile: "furina", ceiling: ["web"])
            XCTFail("A setup that wasn't ok read as saved")
        } catch HermesError.invalidResponse {}
    }

    // MARK: - What they can ask

    @MainActor
    func testLinkAskRulesReadEachLinksRulesAndChangeOneAtATime() async throws {
        var asked: [(path: String, method: String, body: [String: Any]?)] = []
        let client = LinkAsksClient { path, method, body in
            asked.append((path, method, body))
            if method == "PUT" {
                return ["ok": true, "id": "lnk_1", "rules": ["free_on": "times", "questions": "ask", "profile": "work"]]
            }
            let links: [[String: Any]] = [
                ["id": "lnk_1", "name": "Laifu", "status": "linked", "saved": false,
                 "rules": ["free_on": "ask", "questions": "ask", "profile": "default"]],
                // One the page can't show is left out.
                ["id": "lnk_2", "name": "Mona", "status": "linked"],
                ["id": "lnk_3", "name": "  ", "status": "linked",
                 "rules": ["free_on": "ask", "questions": "ask", "profile": "default"]],
            ]
            return ["ok": true, "links": links, "defaults": ["free_on": "ask", "questions": "ask", "profile": "default"]]
        }
        let links = try await client.rules()
        XCTAssertEqual(asked.first?.path, "/api/plugins/conduit_push/links/rules")
        XCTAssertEqual(asked.first?.method, "GET")
        XCTAssertEqual(links, [LinkAskRulesEntry(id: "lnk_1", name: "Laifu", status: "linked",
                                                 rules: LinkAskRules(freeOn: "ask", questions: "ask", profile: "default"))])

        let rules = try await client.set(["free_on": "times"], linkID: "lnk_1")
        XCTAssertEqual(asked.last?.method, "PUT")
        XCTAssertEqual(asked.last?.body?.count, 2)
        XCTAssertEqual(asked.last?.body?["link_id"] as? String, "lnk_1")
        XCTAssertEqual(asked.last?.body?["free_on"] as? String, "times")
        XCTAssertEqual(rules, LinkAskRules(freeOn: "times", questions: "ask", profile: "work"))

        // Another Link's answer, or one that isn't ok, is never shown as this one's.
        XCTAssertThrowsError(try LinkAsksClient.parseChange(
            ["ok": true, "id": "lnk_2", "rules": ["free_on": "off", "questions": "off", "profile": "default"]], linkID: "lnk_1"))
        XCTAssertThrowsError(try LinkAsksClient.parseList(["ok": false, "links": [[String: Any]]()]))
    }

    @MainActor
    func testBlockListsThePeopleInTheRoomYoureLinkedWith() throws {
        // A copy: its host. A room hosted here: each person it invited, once, by name.
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(room: "conduit-1", link: "lk-mona", from: "Mona")))
        XCTAssertEqual(RoomBlock.targets(copy: copy, draft: nil), [RoomBlockTarget(id: "lk-mona", name: "Mona")])
        let draft = RoomDraft(
            id: "conduit-2", name: "Zoo trip", status: "started", reason: nil, createdAt: nil, expiresAt: nil,
            agents: ["Furina"],
            people: [RoomDraft.Person(id: "lk-zed", name: "Zed", status: "joined", agents: ["Scout"]),
                     RoomDraft.Person(id: "lk-ann", name: "Ann", status: "declined", agents: [])]
        )
        XCTAssertEqual(RoomBlock.targets(copy: nil, draft: draft).map(\.name), ["Ann", "Zed"])
        XCTAssertEqual(RoomBlock.targets(copy: nil, draft: nil), [])
        // Each carries the open room's own dashboard, so block(_:) refuses it
        // once that isn't the active one.
        let room = GroupRoom(roomID: "conduit-1", name: "Zoo trip", members: [], authorityGatewayID: "gw-a",
                             authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0)
        let dashboard = UUID()
        let copySurface = AppState.GroupRoomSurface(dashboardID: dashboard, room: room, copy: copy)
        XCTAssertEqual(RoomBlock.targets(for: copySurface, draft: draft).map(\.dashboardID), [dashboard], "a copy lists its host, not a draft's people")
        let hostedSurface = AppState.GroupRoomSurface(dashboardID: dashboard, room: room)
        XCTAssertEqual(RoomBlock.targets(for: hostedSurface, draft: draft).map(\.dashboardID), [dashboard, dashboard])
        // A Link with no name reads as "this person", never a stand-in in a name's place.
        let unnamed = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(room: "conduit-3", link: "lk-anon", from: "")))
        XCTAssertEqual(RoomBlock.targets(copy: unnamed, draft: nil).map(\.name), [""])
        XCTAssertEqual(RoomBlock.title(""), AppLocalization.string("Block this person?", table: .rooms))
        XCTAssertEqual(RoomBlock.button(""), AppLocalization.string("Block this person", table: .rooms))
        XCTAssertEqual(RoomBlock.message(""), AppLocalization.string("This unlinks their Hermes from yours, on both sides: nothing more from them reaches your Hermes, and the rooms you share with them stop. Linking again takes a new invite.", table: .rooms))
        XCTAssertEqual(RoomBlock.refusalTitle(""), AppLocalization.string("Could not block this person", table: .rooms))
        XCTAssertEqual(RoomBlock.button("Mona"), AppLocalization.string("Block \("Mona")", table: .rooms))
        let quiet = RoomDraft(
            id: "conduit-4", name: "Picnic", status: "started", reason: nil, createdAt: nil, expiresAt: nil,
            agents: ["Furina"], people: [RoomDraft.Person(id: "lk-q", name: " ", status: "joined", agents: [])]
        )
        XCTAssertEqual(RoomBlock.targets(copy: nil, draft: quiet).map(\.name), [""])
        XCTAssertEqual(RoomBlock.title("Mona"), AppLocalization.string("Block \("Mona")?", table: .rooms))
    }

    @MainActor
    func testABlockListedOnAnotherDashboardIsRefused() async {
        let suite = "GroupChatModelsTests.People.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No test defaults") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let target = RoomBlockTarget(id: "lk-mona", name: "Mona", dashboardID: UUID())
        do {
            _ = try await appState.block(target)
            XCTFail("a Block from another dashboard went through")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testWhatTheyCanAskSaysWhoAnswersAndThatQuestionsWaitForYou() {
        let asking = LinkAskRules(freeOn: "ask", questions: "ask", profile: "default")
        let caption = LinkAskText.caption(asking, name: "Laifu", profileName: "Furina")
        XCTAssertTrue(caption.contains("Furina"), caption)
        XCTAssertTrue(caption.contains("only you answer them"), caption)
        let off = LinkAskText.caption(LinkAskRules(freeOn: "off", questions: "off", profile: "default"),
                                      name: "Laifu", profileName: "Furina")
        XCTAssertFalse(off.contains("Furina"), off)
        XCTAssertTrue(off.contains("turns Laifu's questions away"), off)
        XCTAssertEqual(LinkAskRules.freeOnChoices.map(LinkAskText.freeOnTitle),
                       ["Say if you're free", "Say when you're busy", "Ask me first", "Don't answer"])
    }
}
