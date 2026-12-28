//
//  GuestAccessTests+Watch.swift
//  ConduitTests
//
//  Guest access on the Apple Watch (Shared/WatchVoice/WatchGuests.swift) and
//  the iPhone's half of it (GuestWatch.swift), against the fake owner.
//

import Foundation
import XCTest
@testable import Conduit

extension GuestAccessTests {
    /// A Watch with its own records and defaults, whose owners each answer on a mailbox of their own.
    @MainActor
    private func watchFixture(_ mailboxes: [String: GuestFakeOwnerMailbox], clock: GuestTestClock, store: GuestAccessStore? = nil,
                              defaults: UserDefaults? = nil) throws -> (WatchGuests, UserDefaults) {
        let defaults = try defaults ?? XCTUnwrap(UserDefaults(suiteName: "guest-watch-" + UUID().uuidString))
        let guests = WatchGuests(store: store ?? GuestAccessStore(defaults: defaults),
                                 mailbox: { mailboxes[$0.host ?? ""] ?? mailboxes.values.first! }, defaults: defaults, now: { clock.now })
        guests.deviceName = "Apple Watch"
        return (guests, defaults)
    }

    private static func watchOffer(_ epoch: String = "epoch-1", owner: String = "owner", name: String = "Eric") throws -> WatchGuestOffer {
        WatchGuestOffer(owner: try keys(owner).inbox, name: name, epoch: epoch)
    }

    /// The owner lets the Watch in, lists chats and ends a Watch that leaves.
    private static func watchOwner(_ opened: RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        switch opened.kind {
        case "guest.join": return welcome(opened)
        case "guest.bots": return ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])])]))
        case "guest.chats": return ok(opened, .obj(["chats": .array([])]))
        case "guest.watch": return [("guest.revoked", .obj([:]))]
        default: return []
        }
    }

    @MainActor
    private func joinedWatch(epoch: String = "epoch-1") async throws -> (WatchGuests, GuestFakeOwnerMailbox, UserDefaults, GuestTestClock) {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.watchOwner
        let (guests, defaults) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock)
        let url = try Self.inviteText(invite: "inv_watch0123456789")
        guests.askPhone = { _ in .invite(url) }
        guests.becameActive()
        guests.offered([try Self.watchOffer(epoch)])
        try await waitUntil { guests.sessions.count == 1 }
        return (guests, mailbox, defaults, clock)
    }

    // MARK: - The Watch

    @MainActor
    func testWatchJoinsAsADeviceOfItsOwn() async throws {
        let (guests, mailbox, _, _) = try await joinedWatch()
        defer { guests.wentToBackground() }
        let access = try XCTUnwrap(guests.joined.first)
        XCTAssertNotEqual(access.keys.inbox, try Self.keys("guest").inbox)
        XCTAssertEqual(mailbox.registered, [access.keys.inbox])
        let join = try XCTUnwrap(mailbox.bodies("guest.join").first)
        XCTAssertEqual(join["device"]?["name"]?.string, "Apple Watch")
        XCTAssertEqual(join["inbox"]?.string, access.keys.inbox)
        XCTAssertNil(guests.waits[access.ownerInbox])
    }

    /// Relaunched away from the iPhone, which is never heard from: it still asks the owner by itself.
    @MainActor
    func testWatchWorksWithoutTheIPhone() async throws {
        let (first, mailbox, defaults, clock) = try await joinedWatch()
        first.wentToBackground()
        let (guests, _) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock, defaults: defaults)
        var asked = 0
        guests.askPhone = { _ in asked += 1; return .noAnswer }
        guests.becameActive()
        defer { guests.wentToBackground() }
        let session = try XCTUnwrap(guests.sessions.values.first)
        let chats = try await session.chats(bot: "furina")
        XCTAssertEqual(chats, [])
        XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.join" }.count, 1)
        XCTAssertEqual(asked, 0)
    }

    @MainActor
    func testWatchWaitsForTheIPhoneOnceAndKeepsNothingMeanwhile() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.watchOwner
        let (guests, _) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock)
        let offer = try Self.watchOffer()
        guests.becameActive()
        defer { guests.wentToBackground() }
        guests.offered([offer])
        try await waitUntil { guests.waits[offer.owner] == .needsPhone }
        XCTAssertTrue(guests.store.all.isEmpty)
        XCTAssertTrue(mailbox.kinds.isEmpty)
        let url = try Self.inviteText(invite: "inv_watch0123456789")
        guests.askPhone = { _ in .invite(url) }
        guests.phoneReachable()
        try await waitUntil { guests.sessions[offer.owner] != nil }
        XCTAssertNil(guests.waits[offer.owner])
    }

    /// An invite for another owner's bots than the one asked for lets nothing in.
    @MainActor
    func testWatchRefusesAnotherOwnersInvite() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        let (guests, _) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock)
        let offer = try Self.watchOffer()
        let url = try Self.inviteText(invite: "inv_watch0123456789", owner: "stranger", name: "Ana")
        guests.askPhone = { _ in .invite(url) }
        guests.becameActive()
        defer { guests.wentToBackground() }
        guests.offered([offer])
        try await waitUntil { guests.waits[offer.owner] == .failed("unavailable") }
        XCTAssertTrue(guests.store.all.isEmpty)
        XCTAssertTrue(mailbox.kinds.isEmpty)
    }

    /// The owner took the Watch out: it's gone, says so, and only the iPhone's switch brings it back.
    @MainActor
    func testARevokedWatchComesBackOnlyWhenTurnedOnAgain() async throws {
        let (guests, mailbox, _, _) = try await joinedWatch()
        defer { guests.wentToBackground() }
        let old = try XCTUnwrap(guests.joined.first)
        try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: old.deviceID)
        try await waitUntil { guests.ended != nil }
        XCTAssertEqual(guests.ended?.name, old.ownerName)
        XCTAssertTrue(guests.sessions.isEmpty)
        XCTAssertTrue(guests.store.all.isEmpty)
        var asked: [String] = []
        guests.askPhone = { asked.append($0.epoch); return .noAnswer }
        guests.offered([try Self.watchOffer()])
        guests.phoneReachable()
        guests.becameActive()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(asked, [])
        guests.offered([try Self.watchOffer("epoch-2")])
        try await waitUntil { asked == ["epoch-2"] }
    }

    /// Turned off on the iPhone: gone here. An iPhone that can't say keeps it.
    @MainActor
    func testTheIPhonesSwitchEndsTheWatchAndSilenceDoesnt() async throws {
        let (guests, _, _, _) = try await joinedWatch()
        defer { guests.wentToBackground() }
        let session = try XCTUnwrap(guests.sessions.values.first)
        guests.offered(nil)
        XCTAssertEqual(guests.sessions.count, 1)
        guests.offered([])
        XCTAssertTrue(guests.sessions.isEmpty)
        XCTAssertTrue(guests.store.all.isEmpty)
        XCTAssertFalse(session.isLive)
        XCTAssertNil(guests.ended)
    }

    /// Turned off while the invite was on its way: the Watch never joins with it.
    @MainActor
    func testAnInviteAfterTheSwitchWentOffIsNotUsed() async throws {
        let clock = GuestTestClock()
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock)
        mailbox.respond = Self.watchOwner
        let (guests, _) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock)
        let url = try Self.inviteText(invite: "inv_watch0123456789")
        var answered = false
        guests.askPhone = { [weak guests] _ in
            guests?.offered([])
            answered = true
            return .invite(url)
        }
        guests.becameActive()
        defer { guests.wentToBackground() }
        guests.offered([try Self.watchOffer()])
        try await waitUntil { answered }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(mailbox.kinds.isEmpty)
        XCTAssertTrue(guests.store.all.isEmpty)
        XCTAssertTrue(guests.waits.isEmpty)
    }

    /// Removing it on the Watch asks only for the Watch: `guest.leave` would end the iPhone too.
    @MainActor
    func testRemovingOnTheWatchNeverLeavesForTheGuest() async throws {
        let (guests, mailbox, _, _) = try await joinedWatch()
        defer { guests.wentToBackground() }
        let owner = try XCTUnwrap(guests.joined.first?.ownerInbox)
        await guests.remove(owner)
        XCTAssertEqual(mailbox.bodies("guest.watch").compactMap { $0["do"]?.string }, ["leave"])
        XCTAssertFalse(mailbox.kinds.contains("guest.leave"))
        XCTAssertTrue(guests.store.all.isEmpty)
        XCTAssertNil(guests.ended)
        // The iPhone's switch still says on: that alone doesn't bring it back.
        var asked = 0
        guests.askPhone = { _ in asked += 1; return .noAnswer }
        guests.phoneReachable()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(asked, 0)
    }

    /// A Watch that can't read its Keychain asks for nothing and forgets nothing.
    @MainActor
    func testALockedWatchKeepsItsAccess() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let (first, mailbox, defaults, clock) = try await joinedWatch()
        first.wentToBackground()
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let (guests, _) = try watchFixture(["rooms.milim.dev": mailbox], clock: clock, defaults: defaults)
        var asked = 0
        guests.askPhone = { _ in asked += 1; return .noAnswer }
        guests.becameActive()
        defer { guests.wentToBackground() }
        guests.offered([])
        XCTAssertTrue(guests.locked)
        XCTAssertTrue(guests.sessions.isEmpty)
        backend.unreadableAccounts = []
        guests.offered([try Self.watchOffer()])
        XCTAssertFalse(guests.locked)
        XCTAssertEqual(guests.sessions.count, 1)
        XCTAssertEqual(asked, 0)
    }

    /// Two owners with a bot of the same name: a question goes to the one picked, and one owner's end leaves the other.
    @MainActor
    func testTwoOwnersOnTheWatchStayApart() async throws {
        let clock = GuestTestClock()
        let guest = try Self.keys("guest")
        let eric = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: guest)
        let ana = GuestFakeOwnerMailbox(owner: try Self.keys("stranger"), clock: clock, guest: guest)
        for mailbox in [eric, ana] { mailbox.respond = Self.watchOwner }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-watch-" + UUID().uuidString))
        let store = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(store.save(try Self.access(owner: "owner", name: "Eric")))
        let anas = try Self.access(owner: "stranger", name: "Ana")
        XCTAssertTrue(store.save(GuestAccess(
            ownerInbox: anas.ownerInbox, ownerName: anas.ownerName, mailbox: URL(string: "https://ana.example")!, ownerSign: anas.ownerSign,
            ownerSeal: anas.ownerSeal, keys: anas.keys, deviceID: anas.deviceID, laneToken: anas.laneToken, pendingJoin: nil,
            sendToken: anas.sendToken, guestID: anas.guestID, guestName: anas.guestName, bots: anas.bots, cursor: 0, openTurns: [])))
        let (guests, _) = try watchFixture(["rooms.milim.dev": eric, "ana.example": ana], clock: clock, store: store, defaults: defaults)
        guests.becameActive()
        defer { guests.wentToBackground() }
        let picked = try XCTUnwrap(guests.sessions[anas.ownerInbox])
        _ = try await picked.chats(bot: "furina")
        XCTAssertEqual(ana.bodies("guest.chats").count, 1)
        XCTAssertEqual(eric.bodies("guest.chats").count, 0)
        try ana.deliver(kind: "guest.revoked", body: .obj([:]), link: anas.deviceID)
        try await waitUntil { guests.ended != nil }
        XCTAssertEqual(guests.ended?.name, "Ana")
        XCTAssertEqual(guests.joined.map(\.ownerName), ["Eric"])
        XCTAssertEqual(guests.sessions.count, 1)
    }

    /// Put away mid-reply and opened again: the reply is asked after, the question never sent twice.
    @MainActor
    func testAWatchPutAwayMidReplyNeverAsksTwice() async throws {
        let (guests, mailbox, _, _) = try await joinedWatch()
        defer { guests.wentToBackground() }
        mailbox.respond = { opened in
            opened.kind == "guest.send"
                ? Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_1")])) : Self.watchOwner(opened)
        }
        let session = try XCTUnwrap(guests.sessions.values.first)
        _ = try await session.send(chat: "new", bot: "furina", text: "Hi")
        guests.wentToBackground()
        XCTAssertFalse(session.isLive)
        guests.becameActive()
        try await waitUntil { mailbox.kinds.contains("guest.sync") }
        XCTAssertEqual(mailbox.bodies("guest.send").count, 1)
    }

    // MARK: - The iPhone

    @MainActor
    private func phoneFixture(features: [String] = ["watch"], epoch: String? = nil,
                              respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] }) throws
        -> (GuestSession, GuestFakeOwnerMailbox, GuestAccessStore) {
        var access = try Self.access()
        access.featureList = features
        access.watchEpoch = epoch
        let (session, mailbox, store, _) = try sessionFixture(respond: respond, requestWait: 0.05, access: access)
        session.start()
        return (session, mailbox, store)
    }

    /// The Watch hears who shares and since when, and nothing that opens anything.
    @MainActor
    func testTheOfferToTheWatchHoldsNoKeyOrToken() throws {
        let (session, mailbox, store) = try phoneFixture()
        defer { session.stop() }
        XCTAssertNil(session.access.watchOffer)
        XCTAssertTrue(session.turnWatchOn())
        XCTAssertTrue(mailbox.kinds.isEmpty)
        let access = try XCTUnwrap(store.all.first)
        let offer = try XCTUnwrap(access.watchOffer)
        let text = String(decoding: try JSONEncoder().encode(WatchPhoneContext(guests: [offer])), as: UTF8.self)
        for secret in [access.laneToken, try XCTUnwrap(access.sendToken), access.keys.inbox, access.deviceID, try XCTUnwrap(access.guestID)] {
            XCTAssertFalse(text.contains(secret))
        }
    }

    /// An owner whose plugin has no Watch: no switch, no offer, nothing asked.
    @MainActor
    func testAnOwnerWithoutTheWatchOffersNone() async throws {
        let (session, mailbox, _) = try phoneFixture(features: ["files", "push", "reminders"], epoch: "epoch-1")
        defer { session.stop() }
        XCTAssertFalse(session.turnWatchOn())
        XCTAssertNil(session.access.watchOffer)
        do {
            _ = try await session.watchInvite(epoch: "epoch-1")
            XCTFail("an invite from an owner without the Watch")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "off") }
        XCTAssertTrue(mailbox.kinds.isEmpty)
    }

    @MainActor
    func testTheIPhoneAsksOnlyForTheSwitchItHasOn() async throws {
        let url = try Self.inviteText(invite: "inv_watch0123456789")
        let foreign = try Self.inviteText(invite: "inv_watch0123456789", owner: "stranger")
        var given = url
        let (session, mailbox, _) = try phoneFixture(epoch: "epoch-1", respond: { opened in
            opened.kind == "guest.watch" ? Self.ok(opened, .obj(["url": .string(given)])) : []
        })
        defer { session.stop() }
        do {
            _ = try await session.watchInvite(epoch: "epoch-0")
            XCTFail("an invite for a switch turned off since")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "off") }
        XCTAssertTrue(mailbox.kinds.isEmpty)
        let invite = try await session.watchInvite(epoch: "epoch-1")
        XCTAssertEqual(invite, url)
        XCTAssertEqual(mailbox.bodies("guest.watch").first?["do"]?.string, "invite")
        given = foreign
        do {
            _ = try await session.watchInvite(epoch: "epoch-1")
            XCTFail("another owner's invite")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "unavailable") }
    }

    /// The switch reads Off only once the owner's Hermes has ended the Watch.
    @MainActor
    func testTheSwitchStaysOnUntilTheOwnerEndedTheWatch() async throws {
        var reachable = false
        let (session, mailbox, store) = try phoneFixture(epoch: "epoch-1", respond: { opened in
            reachable && opened.kind == "guest.watch" ? Self.ok(opened, .obj(["watch": .bool(false)])) : []
        })
        defer { session.stop() }
        do {
            try await session.turnWatchOff()
            XCTFail("off without an answer")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "unreachable") }
        XCTAssertEqual(store.all.first?.watchEpoch, "epoch-1")
        reachable = true
        try await session.turnWatchOff()
        XCTAssertNil(store.all.first?.watchEpoch)
        XCTAssertEqual(mailbox.bodies("guest.watch").last?["do"]?.string, "remove")
    }

    /// What the switch says when it didn't go off, and whose bots it's for.
    @MainActor
    func testTheSwitchSaysWhatFailedAndWhoseItIs() throws {
        let (session, _, _) = try phoneFixture(epoch: "epoch-1", respond: { _ in [] })
        defer { session.stop() }
        let access = session.access
        let unconfirmed = GuestWatchText.offFailed(access, code: "unreachable")
        XCTAssertTrue(unconfirmed.contains("may still have access"), unconfirmed)
        XCTAssertEqual(GuestWatchText.offFailed(access, code: nil), unconfirmed)
        XCTAssertEqual(GuestWatchText.offFailed(access, code: GuestSession.watchUnsaved), "Couldn't save", "the Watch's access has ended")
        XCTAssertEqual(GuestWatchText.label(access, of: 1), "Apple Watch")
        XCTAssertEqual(GuestWatchText.label(access, of: 2), "Apple Watch, \(access.ownerName)")
    }

    /// Records the iPhone can't read just now are never told to the Watch as "none".
    @MainActor
    func testAnUnreadableIPhoneTellsTheWatchNothing() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        var access = try Self.access()
        access.featureList = ["watch"]
        access.watchEpoch = "epoch-1"
        XCTAssertTrue(GuestAccessStore().save(access))
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: GuestTestClock(), guest: access.keys)
        var told: [[WatchGuestOffer]] = []
        let app = GuestApp(store: GuestAccessStore(), mailbox: { _ in mailbox }, downloadsRoot: Self.tempRoot(),
                           uploadsRoot: Self.tempRoot(), tellWatch: { told.append($0) })
        app.refresh()
        XCTAssertNil(app.watchOffers)
        XCTAssertEqual(told, [])
        backend.unreadableAccounts = []
        app.store.reload()
        app.refresh()
        defer { app.session(ownerInbox: access.ownerInbox)?.stop() }
        XCTAssertEqual(told.last, [try Self.watchOffer()])
    }

    /// With guest access only, each of the iPhone's routine updates to the Watch says so, not just the first.
    @MainActor
    func testRoutineWatchUpdatesKeepGuestOnly() throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString))
        let app = GuestApp(store: GuestAccessStore(defaults: defaults), downloadsRoot: Self.tempRoot(), uploadsRoot: Self.tempRoot())
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertTrue(appState.savedDashboardRegistry.dashboards.isEmpty)
        appState.shareWatchCallVoices(guests: app)
        XCTAssertEqual(WatchVoiceLink.shared.context?.guestOnly, false, "neither guest access nor a dashboard")
        XCTAssertTrue(app.store.save(try Self.access()))
        for _ in 0..<2 {
            appState.shareWatchCallVoices(guests: app)
            XCTAssertEqual(WatchVoiceLink.shared.context?.guestOnly, true)
        }
        XCTAssertEqual(AppState.watchGuestOnly(hasDashboard: true, guests: app, said: true), false, "a dashboard ends it")
    }

    /// Guest records behind a locked Keychain say nothing new.
    @MainActor
    func testLockedGuestRecordsKeepWhatTheWatchWasTold() throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        let app = GuestApp(store: GuestAccessStore(), downloadsRoot: Self.tempRoot(), uploadsRoot: Self.tempRoot())
        XCTAssertTrue(app.store.unreadable)
        XCTAssertEqual(AppState.watchGuestOnly(hasDashboard: false, guests: app, said: true), true)
        XCTAssertNil(AppState.watchGuestOnly(hasDashboard: false, guests: app, said: nil))
        // An iPhone just started, locked, before it can read what it said last: that word reaches the Watch as
        // it's encoded, and must not end guest-only there.
        AppState(defaults: try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString)), loadSavedConnection: false)
            .shareWatchCallVoices(guests: app)
        let sent = try XCTUnwrap(WatchVoiceLink.shared.context)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString))
        defaults.set(true, forKey: WatchGuests.guestOnlyKey)
        let watch = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
        var unsure = sent
        unsure.guestOnly = nil
        watch.phoneSaid(WatchPhoneContext.decode(unsure.encoded()))
        XCTAssertTrue(watch.guestOnly)
        unsure.guestOnly = false
        watch.phoneSaid(WatchPhoneContext.decode(unsure.encoded()))
        XCTAssertFalse(watch.guestOnly, "a definite no ends it")
    }

    /// What an iPhone shared while it couldn't tell goes out with the word an earlier launch sent.
    func testAnEarlierWordFillsInWhereThisLaunchCannotTell() {
        let locked = WatchPhoneContext(accent: "gold")
        for said in [true, false] {
            let sent = locked.keepingGuestOnly(from: WatchPhoneContext(guestOnly: said))
            XCTAssertEqual(sent.guestOnly, said)
            XCTAssertEqual(sent.accent, "gold", "the rest is this launch's")
        }
        XCTAssertNil(locked.keepingGuestOnly(from: nil).guestOnly)
        XCTAssertNil(locked.keepingGuestOnly(from: WatchPhoneContext()).guestOnly)
        XCTAssertEqual(WatchPhoneContext(guestOnly: false).keepingGuestOnly(from: WatchPhoneContext(guestOnly: true)).guestOnly, false)
    }

    /// Calls asked for while the mode isn't known: a later call or a tapped notification decides, and a lowered
    /// wrist only holds the open up.
    func testOnlyTheLastAskStartsACallOnceTheModeIsKnown() {
        var starts = WatchDeferredStarts()
        let shortcut = starts.ask, open = starts.ask
        XCTAssertTrue(starts.counts(shortcut) && starts.openCounts(open))
        starts.notificationTapped()
        XCTAssertTrue(starts.counts(shortcut), "the shortcut asked for a call")
        XCTAssertFalse(starts.openCounts(open))
        // The wrist goes down and comes up, once.
        let again = starts.ask
        starts.openWaitsForTheWrist(again)
        XCTAssertTrue(starts.cameToTheFront())
        XCTAssertFalse(starts.cameToTheFront())
        // Left for the watch face, or another call began: it doesn't come back.
        starts.openWaitsForTheWrist(again)
        starts.leftTheApp()
        XCTAssertFalse(starts.cameToTheFront())
        starts.openWaitsForTheWrist(again)
        starts.started()
        XCTAssertFalse(starts.cameToTheFront())
        XCTAssertFalse(starts.counts(shortcut) || starts.openCounts(again), "a call that began and ended isn't started again")
    }

    /// The Watch opens before it has read the iPhone's word: what it last heard decides whether it may call.
    @MainActor
    func testTheWatchRemembersGuestOnlyAcrossLaunches() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString))
        let first = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
        XCTAssertFalse(first.guestOnly)
        first.phoneSaid(WatchPhoneContext(guestOnly: true))
        let next = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
        XCTAssertTrue(next.guestOnly)
        next.phoneSaid(nil)
        XCTAssertTrue(next.guestOnly)
        next.phoneSaid(WatchPhoneContext(activeDashboardID: "A"))
        XCTAssertFalse(WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults).guestOnly)
    }

    /// A shortcut or call on open at a cold start waits for the mode, then does what it says; later ones don't wait.
    @MainActor
    func testAColdStartCallWaitsForTheMode() throws {
        for (context, expected) in [(WatchPhoneContext(guestOnly: true), true), (WatchPhoneContext(activeDashboardID: "A"), false),
                                    (WatchPhoneContext(activeDashboardID: "A", guests: [try Self.watchOffer()]), false)] {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString))
            // The other word from an earlier launch: only this launch's counts.
            defaults.set(!expected, forKey: WatchGuests.guestOnlyKey)
            let guests = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
            var heard: [Bool] = []
            guests.whenModeKnown { heard.append($0) }
            guests.whenModeKnown { heard.append($0) }
            XCTAssertEqual(heard, [], "nothing starts before the mode is known")
            guests.phoneSaid(context)
            XCTAssertEqual(heard, [expected, expected])
            guests.whenModeKnown { heard.append($0) }
            XCTAssertEqual(heard, [expected, expected, expected])
            guests.phoneSaid(context)
            XCTAssertEqual(heard.count, 3, "each runs once")
        }
    }

    /// An iPhone that never shared anything, or a link that never comes up, holds nobody's call for good.
    @MainActor
    func testAColdStartCallNeverWaitsForAMissingPhone() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-only-" + UUID().uuidString))
        let never = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
        var heard: [Bool] = []
        never.phoneSaid(nil)
        never.whenModeKnown { heard.append($0) }
        XCTAssertEqual(heard, [false])
        for last in [false, true] {
            defaults.set(last, forKey: WatchGuests.guestOnlyKey)
            let silent = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
            silent.modeWait = .milliseconds(30)
            heard = []
            silent.whenModeKnown { heard.append($0) }
            try await waitUntil { heard == [last] }
            silent.phoneSaid(nil)
            XCTAssertEqual(heard, [last], "once only")
            let later = WatchGuests(store: GuestAccessStore(defaults: defaults), defaults: defaults)
            later.modeWait = .milliseconds(30)
            heard = []
            later.whenModeKnown { heard.append($0) }
            try await waitUntil { heard == [last] }
            later.whenModeKnown { heard.append($0) }
            XCTAssertEqual(heard, [last, last], "waited for once: the next one starts at once")
        }
    }

    /// The Watch and iPhone apps update apart: a context from before guest access says nothing about it.
    func testAContextWithoutGuestsSaysNothingAboutThem() throws {
        let older = try JSONDecoder().decode(WatchPhoneContext.self, from: Data(#"{"voices":{},"callsRing":true}"#.utf8))
        XCTAssertNil(older.guests)
        XCTAssertNil(older.guestOnly)
        let message = WatchVoiceWire.Message.guestInvite(owner: "o", epoch: "e")
        XCTAssertEqual(WatchVoiceWire.decode(WatchVoiceWire.encode(message)), message)
    }
}
