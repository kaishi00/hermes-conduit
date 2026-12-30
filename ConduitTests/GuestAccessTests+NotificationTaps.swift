//
//  GuestAccessTests+NotificationTaps.swift
//  ConduitTests
//
//  A tapped ordinary guest notification, from the sealed push to the chat on
//  screen: on a device with only guest access, and over a dashboard. Keys,
//  owners and pushes are made here; nothing is paired or sent.
//

import CryptoKit
import SwiftUI
import XCTest
@testable import Conduit

extension GuestAccessTests {
    private struct Tapped {
        let app: GuestApp
        let store: GuestAccessStore
        let backend: InMemoryKeychainBackend
        let mailbox: GuestFakeOwnerMailbox
        let eric: String
        let ana: String
    }

    /// Two owners who each share a bot with the same id.
    @MainActor
    private func tapped(respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] }) throws -> Tapped {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let store = GuestAccessStore()
        var eric = try Self.access(owner: "owner", name: "Eric"), ana = try Self.access(owner: "stranger", name: "Ana")
        eric.botShares = ["furina": "share-eric"]
        ana.botShares = ["furina": "share-ana"]
        XCTAssertTrue(store.save(eric))
        XCTAssertTrue(store.save(ana))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: .real(), guest: eric.keys)
        mailbox.respond = respond
        let root = Self.tempRoot()
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: root.appendingPathComponent("downloads"),
                           uploadsRoot: root.appendingPathComponent("uploads"))
        addTeardownBlock { @MainActor in
            app.standDownTap()
            for session in app.sessions.values { session.stop() }
        }
        return Tapped(app: app, store: store, backend: backend, mailbox: mailbox, eric: eric.ownerInbox, ana: ana.ownerInbox)
    }

    private static func bots(_ opened: RoomEnvelope.Opened, _ ids: [String]) -> [(String, GuestJSON)] {
        guard opened.kind == "guest.bots" else { return [] }
        return ok(opened, .obj(["bots": .array(ids.map { .obj(["id": .string($0), "name": .string($0.capitalized)]) })]))
    }

    /// A key and a push really sealed with it, naming `guest`'s chat.
    private static func push(for access: GuestAccess, guest: String?, chat: String = "c1") throws -> (key: E2EKeyRecord, userInfo: [AnyHashable: Any]) {
        let key = E2EKeyRecord(kid: try XCTUnwrap(access.pushKid), secret: Data(repeating: 7, count: 32), installationID: "inst", gatewayID: "gw-1",
                               dashboardID: access.pushDashboardID?.uuidString, profile: nil, createdAt: Date())
        let iat = Int(Date().timeIntervalSince1970), msg = UUID().uuidString, tok = "0123456789abcdef"
        var content = ["title": "Furina", "body": "Done", "profile_name": "furina", "session_id": chat]
        content["guest"] = guest
        let nonce = ChaChaPoly.Nonce()
        let box = try ChaChaPoly.seal(JSONSerialization.data(withJSONObject: content), using: NotificationE2E.keys(secret: key.secret).push, nonce: nonce,
                                      authenticating: NotificationE2E.pushAAD(kid: key.kid, installationID: key.installationID, gatewayID: key.gatewayID,
                                                                              msg: msg, type: "response.ready", iat: iat, tok: tok, z: 0, requestID: ""))
        let envelope: [String: Any] = ["v": 1, "kid": key.kid, "msg": msg, "iat": iat, "tok": tok, "z": 0, "req": "",
                                       "n": NotificationE2E.base64URL(nonce.withUnsafeBytes { Data($0) }),
                                       "ct": NotificationE2E.base64URL(box.ciphertext + box.tag)]
        return (key, [NotificationE2E.userInfoKey: envelope, "conduit": ["type": "response.ready"]])
    }

    private static func paired(_ owner: String) throws -> GuestAccess {
        var access = try access(owner: owner)
        access.pushKid = NotificationE2E.newKid()
        access.pushDashboardID = UUID()
        return access
    }

    // MARK: - What a push is

    /// Two owners, one bot id and one chat id: the key says whose chat it is.
    func testASealedPushOpensItsOwnOwnersChat() throws {
        let eric = try Self.paired("owner"), ana = try Self.paired("stranger")
        let keys = GuestFakeKeyStore(), seen = E2ESeenStore(url: nil)
        let (key, push) = try Self.push(for: ana, guest: ana.ownerInbox)
        keys.save(key)
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: [eric, ana], seen: seen),
                       .guest(GuestRoute(owner: ana.ownerInbox, bot: "furina", chat: "c1")))
        // Tapped again: once is all it routes.
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: [eric, ana], seen: seen), .guest(GuestNotifications.guestHome))
        // Naming another owner than its key's.
        let (other, crossed) = try Self.push(for: ana, guest: eric.ownerInbox)
        keys.save(other)
        XCTAssertEqual(GuestNotifications.tap(userInfo: crossed, store: keys, guests: [eric, ana], seen: seen), .guest(GuestNotifications.guestHome))
    }

    func testAPushWaitsForTheKeychainAndIsNeverADashboards() throws {
        let ana = try Self.paired("stranger")
        let keys = GuestFakeKeyStore(), seen = E2ESeenStore(url: nil)
        let (key, push) = try Self.push(for: ana, guest: ana.ownerInbox)
        keys.save(key)
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: nil, seen: seen), .unreadable(isGuests: true))
        keys.readable = false
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: nil, seen: seen), .unreadable(isGuests: false))
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: [ana], seen: seen), .unreadable(isGuests: true),
                       "The records already say whose key it is")
        // Reading it early used nothing up.
        keys.readable = true
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: [ana], seen: seen),
                       .guest(GuestRoute(owner: ana.ownerInbox, bot: "furina", chat: "c1")))
    }

    /// A reminder that calls, come after its owner's guest record went, has nothing left to answer (issue 5621).
    func testARingFromAnOwnerWhoStoppedSharingHasNoGuest() throws {
        let ana = try Self.paired("stranger"), eric = try Self.paired("owner")
        let keys = GuestFakeKeyStore()
        let (key, push) = try Self.push(for: ana, guest: ana.ownerInbox)
        keys.save(key)
        XCTAssertTrue(GuestNotifications.ringHasNoGuest(userInfo: push, store: keys, guests: [eric]))
        XCTAssertTrue(GuestNotifications.ringHasNoGuest(userInfo: push, store: keys, guests: []))
        XCTAssertFalse(GuestNotifications.ringHasNoGuest(userInfo: push, store: keys, guests: nil), "unreadable says nothing")
        var renewed = ana
        renewed.pushKid = NotificationE2E.newKid()
        XCTAssertFalse(GuestNotifications.ringHasNoGuest(userInfo: push, store: keys, guests: [renewed]), "still a guest")
        XCTAssertFalse(GuestNotifications.ringHasNoGuest(userInfo: push, store: GuestFakeKeyStore(), guests: [eric]))
    }

    /// Control: a dashboard's push, sealed or plain, stays a dashboard's.
    func testADashboardsPushIsNotAGuests() throws {
        let ana = try Self.paired("stranger"), dashboard = try Self.paired("owner")
        let keys = GuestFakeKeyStore()
        let (key, push) = try Self.push(for: dashboard, guest: nil)
        keys.save(key)
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: [ana], seen: E2ESeenStore(url: nil)), .other)
        XCTAssertEqual(GuestNotifications.tap(userInfo: push, store: keys, guests: nil, seen: E2ESeenStore(url: nil)), .other)
        XCTAssertEqual(GuestNotifications.tap(userInfo: ["conduit": ["type": "response.ready"]], store: keys, guests: [ana]), .other)
    }

    // MARK: - Where it opens

    @MainActor
    func testATapWithADashboardOpensAScreenOnce() throws {
        let t = try tapped()
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        XCTAssertNotNil(t.app.session(ownerInbox: t.ana), "A cold launch has its sessions by then")
        t.app.placeTap(rootIsHome: false)
        let screen = try XCTUnwrap(t.app.tapScreen)
        t.app.placeTap(rootIsHome: false)
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c2"))
        t.app.placeTap(rootIsHome: false)
        XCTAssertEqual(t.app.tapScreen, screen, "The next tap uses the one that's up")
        XCTAssertFalse(t.app.takesTaps(tapScreen: false))
        // Closed by the person: the same tap doesn't bring it back.
        t.app.closeTapScreen()
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
    }

    @MainActor
    func testATapOnAGuestOnlyDeviceUsesTheHomeOnScreen() throws {
        let t = try tapped()
        t.app.open(GuestRoute(owner: t.eric, bot: "furina", chat: "c1"))
        t.app.placeTap(rootIsHome: true)
        XCTAssertNil(t.app.tapScreen)
        XCTAssertTrue(t.app.takesTaps(tapScreen: false))
        // Shared with you, already open over a dashboard.
        t.app.homesOnScreen = 1
        t.app.open(GuestRoute(owner: t.eric, bot: "furina", chat: "c1"))
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
    }

    @MainActor
    func testAGoneOwnersTapOverADashboardShowsTheHomeOrSaysSo() throws {
        let t = try tapped()
        t.app.open(GuestNotifications.guestHome)
        t.app.placeTap(rootIsHome: false)
        XCTAssertNotNil(t.app.tapScreen)
        XCTAssertFalse(t.app.tapRefused)
        t.app.closeTapScreen()
        t.app.standDownTap()
        t.store.remove(ownerInbox: t.eric)
        t.store.remove(ownerInbox: t.ana)
        t.app.open(GuestNotifications.guestHome)
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
        XCTAssertTrue(t.app.tapRefused)
        // Not over what was tapped since.
        t.app.standDownTap()
        XCTAssertFalse(t.app.tapRefused)
    }

    /// A tapped invite's Join card is over the home: the chat goes over it, not under.
    @MainActor
    func testATapOpensOverATappedInvitesCard() throws {
        let t = try tapped()
        t.app.linkedInvite = GuestLinkedInvite(text: "an invite")
        t.app.open(GuestRoute(owner: t.eric, bot: "furina", chat: "c1"))
        XCTAssertFalse(t.app.takesTaps(tapScreen: false))
        t.app.placeTap(rootIsHome: true)
        XCTAssertNotNil(t.app.tapScreen)
        XCTAssertNotNil(t.app.linkedInvite)
    }

    // MARK: - Whose chat, under which sharing

    @MainActor
    func testATapOpensOnlyWhatIsSharedNow() async throws {
        let t = try tapped(respond: { Self.bots($0, ["furina"]) })
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        let route = try XCTUnwrap(t.app.openRoute)
        let place = await t.app.destination(for: route)
        XCTAssertEqual(place?.session.access.ownerInbox, t.ana)
        XCTAssertEqual(place?.bot.id, "furina")
        XCTAssertEqual(place?.chat, "c1")
        // Never another bot in its place.
        t.app.open(GuestRoute(owner: t.eric, bot: "nahida", chat: "c1"))
        let missing = await t.app.destination(for: try XCTUnwrap(t.app.openRoute))
        XCTAssertNil(missing)
        XCTAssertTrue(t.mailbox.kinds.contains("guest.bots"), "The owner was asked before it was given up")
    }

    /// A bot shared after the saved list was read opens.
    @MainActor
    func testATapOnABotSharedSinceOpensIt() async throws {
        let t = try tapped(respond: { Self.bots($0, ["furina", "nahida"]) })
        t.app.open(GuestRoute(owner: t.eric, bot: "nahida", chat: "c1"))
        let place = await t.app.destination(for: try XCTUnwrap(t.app.openRoute))
        XCTAssertEqual(place?.bot.id, "nahida")
    }

    /// Tapped, then the bot taken back and shared again, or the owner left and joined again, while it waited.
    @MainActor
    func testAWaitingTapDoesNotOpenUnderALaterSharing() async throws {
        let t = try tapped()
        t.app.open(GuestRoute(owner: t.eric, bot: "furina", chat: "c1"))
        let route = try XCTUnwrap(t.app.openRoute)
        XCTAssertEqual(route.share, "share-eric")
        let session = try XCTUnwrap(t.app.session(ownerInbox: t.eric))
        XCTAssertTrue(session.update { $0.botShares = ["furina": "share-later"] })
        let reshared = await t.app.destination(for: route)
        XCTAssertNil(reshared)

        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        let before = try XCTUnwrap(t.app.openRoute)
        var earlier = before
        earlier.device = "dev_before_joining_again"
        let rejoined = await t.app.destination(for: earlier)
        XCTAssertNil(rejoined)

        t.store.remove(ownerInbox: t.ana)
        t.app.refresh()
        let left = await t.app.destination(for: before)
        XCTAssertNil(left)
    }

    /// A record from before sharings had ids: one the bot gets later is another sharing.
    @MainActor
    func testATapOnABotWithNoSharingIDIsStillThatSharing() async throws {
        let t = try tapped()
        t.app.refresh()
        let session = try XCTUnwrap(t.app.session(ownerInbox: t.eric))
        XCTAssertTrue(session.update { $0.botShares = nil })
        t.app.open(GuestRoute(owner: t.eric, bot: "furina", chat: "c1"))
        let route = try XCTUnwrap(t.app.openRoute)
        let now = await t.app.destination(for: route)
        XCTAssertEqual(now?.chat, "c1")
        XCTAssertTrue(session.update { $0.botShares = ["furina": "share-later"] })
        let later = await t.app.destination(for: route)
        XCTAssertNil(later)
    }

    // MARK: - Waiting taps

    /// Known to be a guest's when it was tapped, then no longer readable, or read as nothing known.
    @MainActor
    func testAGuestsTapStaysAGuests() async throws {
        let t = try tapped()
        var others = 0, guests = 0
        t.app.openTapped(first: .unreadable(isGuests: true), delay: 0.01, tries: 3, read: { .unreadable(isGuests: false) },
                         guest: { guests += 1 }, other: { others += 1 })
        try await waitUntil(timeout: 10) { t.app.homeGeneration == 1 }
        t.app.openTapped(first: .unreadable(isGuests: true), read: { .other }, guest: { guests += 1 }, other: { others += 1 })
        XCTAssertEqual(t.app.homeGeneration, 2)
        XCTAssertEqual(guests, 2)
        XCTAssertEqual(others, 0)
    }

    /// Records that never became readable can't say it's shared now: the home, not the chat.
    @MainActor
    func testATapWhoseRecordsStayUnreadableOpensTheHome() async throws {
        let t = try tapped()
        t.backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        t.store.reload()
        t.app.openTapped(first: .guest(GuestRoute(owner: t.ana, bot: "furina", chat: "c1")), delay: 0.01, tries: 3,
                         read: { .other }, other: { XCTFail("never a dashboard's") })
        try await waitUntil(timeout: 10) { t.app.taps == 1 }
        XCTAssertNil(t.app.openRoute)
        XCTAssertEqual(t.app.homeGeneration, 1)
    }

    /// Known to be a guest's: an older dashboard's tap is stood down before the retries, and once.
    @MainActor
    func testAGuestsTapStandsADashboardsDownBeforeItsRetries() async throws {
        let t = try tapped()
        var guests = 0
        t.app.openTapped(first: .unreadable(isGuests: true), delay: 0.02, tries: 3, read: { .unreadable(isGuests: true) },
                         guest: { guests += 1 }, other: { XCTFail("never a dashboard's") })
        XCTAssertEqual(guests, 1)
        XCTAssertEqual(t.app.homeGeneration, 0, "it still waits")
        try await waitUntil(timeout: 10) { t.app.homeGeneration == 1 }
        XCTAssertEqual(guests, 1)
    }

    /// A widget's report tapped while a guest's tap can't be read yet: that one is dropped, and never says it's a guest's.
    @MainActor
    func testSomethingTappedSinceStopsAWaitingGuestsTap() async throws {
        let t = try tapped()
        var readable = false, guests = 0
        t.app.openTapped(delay: 0.02, tries: 5, read: { readable ? .guest(GuestNotifications.guestHome) : .unreadable(isGuests: false) },
                         guest: { guests += 1 }, other: { XCTFail("dropped") })
        t.app.standDownTap()
        readable = true
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(guests, 0)
        XCTAssertNil(t.app.openRoute)
    }

    /// Tapped as Shared with you was on its way out: that home counted, and took nothing.
    @MainActor
    func testATapAsTheLastHomeClosesGetsItsOwn() throws {
        let t = try tapped()
        t.app.homesOnScreen = 1
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
        let taps = t.app.taps
        t.app.homeLeft()
        XCTAssertEqual(t.app.homesOnScreen, 0)
        XCTAssertGreaterThan(t.app.taps, taps, "the host places it again")
        t.app.placeTap(rootIsHome: false)
        let screen = try XCTUnwrap(t.app.tapScreen)
        t.app.placeTap(rootIsHome: false)
        XCTAssertEqual(t.app.tapScreen, screen)
        // One the closing home took as it went is placed again, not one it took a while ago.
        t.app.standDownTap()
        let route = GuestRoute(owner: t.ana, bot: "furina", chat: "c1")
        t.app.homesOnScreen = 1
        t.app.takenTap = (route, t.app.tapOrder, Date(timeIntervalSinceNow: -30))
        t.app.homeLeft()
        XCTAssertNil(t.app.openRoute)
        t.app.homesOnScreen = 1
        t.app.takenTap = (route, t.app.tapOrder, Date())
        t.app.homeLeft()
        XCTAssertEqual(t.app.openRoute, route)
        t.app.placeTap(rootIsHome: false)
        XCTAssertNotNil(t.app.tapScreen)
        // Stood down already: closing the home places nothing.
        t.app.standDownTap()
        t.app.homesOnScreen = 1
        t.app.homeLeft()
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
    }

    /// A new chat in the tapped screen is come back to once it has an id, under the sharing it was started with.
    @MainActor
    func testANewChatInTheTappedScreenIsKeptByItsID() throws {
        let t = try tapped()
        t.app.refresh()
        t.app.tapScreenShown = t.app.bound(GuestRoute(owner: t.ana, bot: "furina", chat: nil))
        t.app.tapScreenChat = t.app.tapScreenShown
        let open = UUID()
        t.app.tapScreenOpen = open
        t.app.tapScreenChatNamed("c9", open: UUID())
        XCTAssertNil(t.app.tapScreenChat?.chat, "another new chat's")
        t.app.tapScreenChatNamed("c9", open: open)
        XCTAssertEqual(t.app.tapScreenChat?.chat, "c9")
        XCTAssertEqual(t.app.tapScreenChat?.share, "share-ana")
        t.app.tapScreenChatNamed("c10", open: open)
        XCTAssertEqual(t.app.tapScreenChat?.chat, "c9", "a chat with an id stays that one")

        // Another tap's chat was still being found when something newer was tapped.
        t.app.tapScreenChat = t.app.bound(GuestRoute(owner: t.ana, bot: "furina", chat: "c2"))
        t.app.dropWaitingTap()
        XCTAssertEqual(t.app.tapScreenChat?.chat, "c9", "back on the one that's open")
        t.app.closeTapScreen()
        XCTAssertNil(t.app.tapScreenChat)
        t.app.tapScreenChat = t.app.bound(GuestRoute(owner: t.ana, bot: "furina", chat: "c2"))
        t.app.dropWaitingTap()
        XCTAssertNil(t.app.tapScreenChat, "none is open: the home")
    }

    /// A dashboard's chat or call still waiting for Hermes doesn't open behind the guest's; a Reply's words still go.
    @MainActor
    func testAGuestsTapReplacesADashboardsStillWaiting() {
        let service = PushNotificationService(retryDelay: .zero)
        service.routeChatLink(ConduitNotificationTarget(profile: "code", sessionId: "st-2", type: "response.ready"))
        XCTAssertNotNil(service.pendingTarget)
        service.standDownWaitingTap { _ in false }
        XCTAssertNil(service.pendingTarget)
        var reply = ConduitNotificationTarget(profile: "code", sessionId: "st-2", type: "response.ready")
        reply.reply = "On my way"
        service.routeChatLink(reply)
        service.standDownWaitingTap { _ in false }
        XCTAssertEqual(service.pendingTarget, reply)
        // A report still waiting goes too, whatever chat waits beside it.
        service.openFeedReportFromWidget(FeedReportTarget(feedID: "feed-1", reportID: "report-1"))
        XCTAssertNotNil(service.pendingFeedReport)
        service.standDownWaitingTap { _ in false }
        XCTAssertNil(service.pendingFeedReport)
        XCTAssertEqual(service.pendingTarget, reply)
    }

    @MainActor
    func testATapWaitsForRecordsThatCannotBeReadYet() async throws {
        let t = try tapped()
        t.backend.unreadableAccounts = [KeychainHelper.guestAccessKey]
        t.store.reload()
        XCTAssertTrue(t.store.unreadable)
        let route = GuestRoute(owner: t.ana, bot: "furina", chat: "c1")
        var reads = 0, others = 0
        t.app.openTapped(delay: 0.02, tries: 200, read: { reads += 1; return .guest(route) }, other: { others += 1 })
        XCTAssertNil(t.app.openRoute)
        t.backend.unreadableAccounts = []
        try await waitUntil(timeout: 10) { t.app.openRoute?.owner == t.ana }
        XCTAssertEqual(reads, 1, "A sealed push reads as its chat only once")
        XCTAssertEqual(others, 0)
        XCTAssertEqual(t.app.taps, 1)
    }

    @MainActor
    func testAnUnreadablePushEndsOnceOnTheRightSide() async throws {
        let t = try tapped()
        var others = 0
        t.app.openTapped(delay: 0.01, tries: 3, read: { .unreadable(isGuests: false) }, other: { others += 1 })
        try await waitUntil(timeout: 10) { others > 0 }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(others, 1)
        XCTAssertEqual(t.app.taps, 0)
        // Known to be a guest's: its home, never a dashboard.
        t.app.openTapped(delay: 0.01, tries: 3, read: { .unreadable(isGuests: true) }, other: { others += 1 })
        try await waitUntil(timeout: 10) { t.app.taps == 1 }
        XCTAssertEqual(t.app.homeGeneration, 1)
        XCTAssertEqual(others, 1)
    }

    @MainActor
    func testANewerTapReplacesOneStillWaiting() async throws {
        let t = try tapped()
        var stale = 0
        t.app.openTapped(delay: 0.02, tries: 5, read: { .unreadable(isGuests: false) }, other: { stale += 1 })
        t.app.openTapped(read: { .guest(GuestRoute(owner: t.eric, bot: "furina", chat: "c2")) }, other: { stale += 1 })
        XCTAssertEqual(t.app.openRoute?.chat, "c2")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stale, 0)
        XCTAssertEqual(t.app.openRoute?.chat, "c2")
        // A dashboard's tapped next: the guest's goes, wherever it had got to.
        t.app.placeTap(rootIsHome: false)
        t.app.standDownTap()
        XCTAssertNil(t.app.openRoute)
        XCTAssertNil(t.app.tapScreen)
        t.app.placeTap(rootIsHome: false)
        XCTAssertNil(t.app.tapScreen)
    }

    // MARK: - On screen

    /// Something else with words in it, already up over the root.
    private struct UnderSheet: View {
        @ObservedObject var words: Words
        var body: some View { TextField("", text: $words.text) }
    }
    private final class Words: ObservableObject { @Published var text = "half typed" }

    private struct TapRoot: View {
        @ObservedObject var appState: AppState
        @ObservedObject var app: GuestApp
        let words: Words
        @State var covered: Bool
        var hosted = true

        var body: some View {
            if hosted { root.modifier(GuestTapHost(appState: appState, guestApp: app, isPrimaryWindow: true, rootIsHome: false)) } else { root }
        }
        private var root: some View {
            Color.clear.sheet(isPresented: $covered) { UnderSheet(words: words) }
        }
    }

    @MainActor
    private func dashboardState(faceID: Bool = false) -> AppState {
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let defaults = makeScratchDefaults("GuestTaps")
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]),
                             clearSessionPresentationCache: {}, reconnectScheduler: { _, _ in {} },
                             sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        state.unlockWithFaceID = { false }
        KeychainHelper.saveCredentials(DashboardCredentials(baseURL: home.normalizedURL, username: "hermes", password: "secret", requiresFaceID: faceID),
                                       dashboardID: home.id)
        return state
    }

    @MainActor
    private func show(_ root: TapRoot) -> UIWindow {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: root.environmentObject(root.appState))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        return window
    }

    /// The gap: with no guest home on screen nothing takes the tapped chat. With the host, it opens.
    @MainActor
    func testATapOpensItsChatOverADashboard() async throws {
        let t = try tapped()
        let state = dashboardState()
        state.showLogin = false
        let route = GuestRoute(owner: t.ana, bot: "furina", chat: "c1")

        let bare = show(TapRoot(appState: state, app: t.app, words: Words(), covered: false, hosted: false))
        t.app.open(route)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(t.app.openRoute?.chat, "c1", "Without the host it only waits")
        XCTAssertNil(bare.rootViewController?.presentedViewController)
        bare.isHidden = true
        bare.rootViewController = nil

        let window = show(TapRoot(appState: state, app: t.app, words: Words(), covered: false))
        try await waitUntil(timeout: 20) { Self.box(over: window) != nil }
        XCTAssertNil(t.app.openRoute)
        XCTAssertEqual(t.app.tapScreenChat, t.app.bound(route))
        // The other owner's chat of the same id, tapped as iOS hands it over, with this one open.
        let screen = t.app.tapScreen, first = Self.box(over: window)
        t.app.openTapped(first: .guest(GuestRoute(owner: t.eric, bot: "furina", chat: "c1")), read: { .other }, other: {})
        try await waitUntil(timeout: 20) { t.app.tapScreenChat?.owner == t.eric && Self.box(over: window).map { $0 !== first } == true }
        XCTAssertEqual(t.app.tapScreen, screen)
        // A dashboard's, then a guest's again while the sheet is still on its way out.
        t.app.standDownTap()
        t.app.openTapped(first: .guest(route), read: { .other }, other: {})
        try await waitUntil(timeout: 20) { t.app.tapScreen != nil && t.app.tapScreen != screen && t.app.openRoute == nil && Self.box(over: window) != nil }
        XCTAssertEqual(t.app.tapScreenChat?.owner, t.ana)
    }

    /// Something already up (Settings, a new chat with words in it) stays as it was under the chat.
    @MainActor
    func testATapOpensOverASheetAndLeavesItsWords() async throws {
        let t = try tapped()
        let state = dashboardState()
        state.showLogin = false
        let words = Words()
        let window = show(TapRoot(appState: state, app: t.app, words: words, covered: true))
        try await waitUntil(timeout: 20) { window.rootViewController?.presentedViewController != nil }
        let under = window.rootViewController?.presentedViewController
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        try await waitUntil(timeout: 20) { t.app.tapScreenChat?.owner == t.ana }
        XCTAssertTrue(window.rootViewController?.presentedViewController === under)
        try await waitUntil(timeout: 20) { under?.presentedViewController != nil }
        t.app.standDownTap()
        try await waitUntil(timeout: 20) { under?.presentedViewController == nil }
        XCTAssertTrue(window.rootViewController?.presentedViewController === under)
        XCTAssertEqual(words.text, "half typed")
    }

    /// Behind Face ID nothing of the chat shows; it opens once unlocked, and goes away and comes back with a lock.
    @MainActor
    func testATapWaitsBehindFaceID() async throws {
        let t = try tapped()
        let state = dashboardState(faceID: true)
        state.showLogin = true
        XCTAssertTrue(state.guestTapsWait)
        let window = show(TapRoot(appState: state, app: t.app, words: Words(), covered: false))
        t.app.open(GuestRoute(owner: t.ana, bot: "furina", chat: "c1"))
        try await waitUntil(timeout: 20) { t.app.tapScreen != nil }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(window.rootViewController?.presentedViewController)
        XCTAssertEqual(t.app.openRoute?.chat, "c1")
        state.showLogin = false
        try await waitUntil(timeout: 20) { Self.box(over: window) != nil }
        state.showLogin = true
        try await waitUntil(timeout: 20) { window.rootViewController?.presentedViewController == nil }
        XCTAssertNotNil(t.app.tapScreen)
        state.showLogin = false
        try await waitUntil(timeout: 20) { Self.box(over: window) != nil }
        XCTAssertEqual(t.app.tapScreenChat?.owner, t.ana)
    }

    /// The message box of a guest chat shown over the window's root: the chat is really open, not just asked for.
    @MainActor
    private static func box(over window: UIWindow) -> UITextView? {
        func find(in view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        var top = window.rootViewController?.presentedViewController, found: UITextView?
        while let shown = top {
            found = find(in: shown.view) ?? found
            top = shown.presentedViewController
        }
        return found
    }

    /// A sign-in screen with no Face ID doesn't hold back another person's chat.
    @MainActor
    func testAPlainSignInDoesNotHoldATap() {
        let state = dashboardState()
        state.showLogin = true
        XCTAssertFalse(state.guestTapsWait)
    }

    /// The host sits on the app's root.
    func testTheRootHostsTaps() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Conduit/Views/RootView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".modifier(GuestTapHost("))
    }
}
