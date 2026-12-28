import XCTest
@testable import Conduit

/// The app icon's number (issue 3458, AppIconBadge). An extension, so no
/// new class to plan.
extension NotificationCopyTests {
    private typealias Chat = AppIconBadge.Chat

    func testBadgeCountsEachChatOnce() {
        let known = [Chat(ids: ["s1", "stored1"], waits: false), Chat(ids: ["s2"], waits: true)]
        let delivered = [
            Chat(ids: ["stored1"], waits: false),  // the same chat as a known one
            Chat(ids: ["s3"], waits: false),
            Chat(ids: ["s3"], waits: false),  // a second reply in it
        ]
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, mode: .chats), 3)
    }

    func testBadgeJoinsChatsThatShareAnyID() {
        // One delivered notification names two ids that two known rows split.
        let known = [Chat(ids: ["a"], waits: false), Chat(ids: ["b"], waits: false)]
        let delivered = [Chat(ids: ["a", "b"], waits: false)]
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, mode: .chats), 1)
    }

    func testBadgeNeedsYouOnlyCountsWaits() {
        let known = [Chat(ids: ["s1"], waits: false), Chat(ids: ["s2"], waits: true)]
        let delivered = [Chat(ids: ["s3"], waits: false), Chat(ids: ["s4"], waits: true)]
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, mode: .needsYou), 2)
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, mode: .off), 0)
    }

    func testBadgeLeavesOutClearedNotificationsButNotAnArrivingOne() {
        let delivered = [Chat(ids: ["read-elsewhere"], waits: false), Chat(ids: ["s2"], waits: false)]
        let cleared = [["read-elsewhere"]]
        XCTAssertEqual(AppIconBadge.count(known: [], delivered: delivered, cleared: cleared, mode: .chats), 1)
        // A new reply in the chat read elsewhere is unread again.
        let arriving = Chat(ids: ["read-elsewhere"], waits: false)
        XCTAssertEqual(AppIconBadge.count(known: [], delivered: delivered, cleared: cleared, arriving: arriving, mode: .chats), 2)
        let ledger = AppIconBadge.arrived(arriving, in: AppIconBadge.Ledger(known: [], cleared: cleared))
        XCTAssertEqual(ledger.cleared, [])
    }

    func testBadgeLeavesOutAChatReadElsewhereWhole() {
        // Two notifications of one chat, only one naming the cleared id.
        let delivered = [Chat(ids: ["a", "b"], waits: false), Chat(ids: ["b"], waits: false)]
        XCTAssertEqual(AppIconBadge.count(known: [], delivered: delivered, cleared: [["a"]], mode: .chats), 0)
        // A known unread row of it still counts.
        XCTAssertEqual(AppIconBadge.count(known: [Chat(ids: ["b"], waits: false)], delivered: delivered, cleared: [["a"]], mode: .chats), 1)
    }

    func testBadgeChatFromANote() {
        let reply = AppIconBadge.chat(note: ["type": "response.ready", "session_id": "s1", "stored_session_id": "root"], mode: .chats)
        XCTAssertEqual(reply, Chat(ids: ["s1", "root"], waits: false))
        XCTAssertNil(AppIconBadge.chat(note: ["type": "response.ready", "session_id": "s1"], mode: .needsYou))
        let approval = AppIconBadge.chat(note: ["type": "approval.needed", "session_id": "s1", "room_id": "r1"], mode: .needsYou)
        XCTAssertEqual(approval, Chat(ids: ["s1", "room:r1"], waits: true))
        XCTAssertNil(AppIconBadge.chat(note: ["type": "input.needed", "room_id": "  "], mode: .chats))
        // Pulse, a call or a phone change isn't a chat waiting on the user.
        for type in ["pulse.brief", "call.requested", "phone.changes", "room.invite"] {
            XCTAssertNil(AppIconBadge.chat(note: ["type": type, "session_id": "s1"], mode: .chats), type)
        }
    }

    func testBadgeUrgentAndDueCountsWaitsAndPulsesDueCards() {
        // Notifier issue 2086: unread chats stay out, Pulse's due cards come in.
        let known = [Chat(ids: ["s1"], waits: false), Chat(ids: ["s2"], waits: true)]
        let delivered = [Chat(ids: ["s3"], waits: false), Chat(ids: ["s4"], waits: true)]
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, pulseDue: 3, mode: .urgent), 5)
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, mode: .urgent), 2)
        // The other choices never count them.
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, pulseDue: 3, mode: .needsYou), 2)
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, pulseDue: 3, mode: .chats), 4)
        XCTAssertEqual(AppIconBadge.count(known: known, delivered: delivered, pulseDue: 3, mode: .off), 0)
        XCTAssertNil(AppIconBadge.chat(note: ["type": "response.ready", "session_id": "s1"], mode: .urgent))
        XCTAssertNotNil(AppIconBadge.chat(note: ["type": "input.needed", "session_id": "s1"], mode: .urgent))
    }

    func testBadgeNeverCountsAPulsePushAsAChat() {
        // A Pulse push is typed as a reply in Pulse's own chat.
        let routing: [String: Any] = ["type": "response.ready", "session_id": "pulse-home"]
        let pulse = ReadChatHint.note(routing, pulse: true)
        for mode in AppIconBadge.Mode.allCases {
            XCTAssertNil(AppIconBadge.chat(note: pulse, mode: mode), mode.rawValue)
        }
        XCTAssertTrue(AppIconBadge.isPulse(userInfo: [ReadChatHint.userInfoKey: pulse]))
        XCTAssertFalse(AppIconBadge.isPulse(userInfo: [ReadChatHint.userInfoKey: ReadChatHint.note(routing)]))
    }

    func testBadgeKeepsEachDashboardsDueCount() throws {
        let suite = "AppIconBadgeDueTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = UUID(), work = UUID()
        XCTAssertTrue(AppIconBadge.notePulseDue(2, dashboardID: home.uuidString, in: defaults))
        // The key a push was sealed with can spell the id in lower case.
        XCTAssertFalse(AppIconBadge.notePulseDue(2, dashboardID: home.uuidString.lowercased(), in: defaults))
        XCTAssertTrue(AppIconBadge.notePulseDue(1, dashboardID: work.uuidString, in: defaults))
        XCTAssertFalse(AppIconBadge.notePulseDue(9, dashboardID: nil, in: defaults))
        AppIconBadge.notePulseDue(.max, dashboardID: work.uuidString, in: defaults)
        XCTAssertEqual(AppIconBadge.pulseDue(in: defaults)[work.uuidString], 100, "never past what Pulse lists")
        AppIconBadge.notePulseDue(1, dashboardID: work.uuidString, in: defaults)
        XCTAssertEqual(AppIconBadge.pulseDue(in: defaults), [home.uuidString: 2, work.uuidString: 1])
        XCTAssertTrue(AppIconBadge.notePulseDue(nil, dashboardID: home.uuidString, in: defaults), "a plugin that says nothing")
        XCTAssertEqual(AppIconBadge.pulseDue(in: defaults), [work.uuidString: 1])
    }

    func testPulsesFeedSaysHowManyCardsAreDue() {
        XCTAssertEqual(PulseFeedPage(json: ["cards": [], "due": 2])?.due, 2)
        XCTAssertNil(PulseFeedPage(json: ["cards": []])?.due, "an older plugin doesn't say")
    }

    func testBadgeChatFromAPlaintextPush() {
        let userInfo: [AnyHashable: Any] = ["conduit": ["type": "input.needed", "session_id": "s9", "profile": "work"]]
        XCTAssertEqual(AppIconBadge.chat(userInfo: userInfo, mode: .chats), Chat(ids: ["s9"], waits: true))
        // A generic copy with nothing to route counts nothing.
        XCTAssertNil(AppIconBadge.chat(userInfo: [:], mode: .chats))
    }
}

extension NotificationCopyTests {
    func testBadgeReadsAListedChatAsReadOnlyWhenEveryRowOfItIs() {
        // Issue 3480: the same rule for the list on screen and another combined dashboard's chats read in place.
        let chat = AppIconBadge.Chat(ids: ["s1", "stored1"], waits: false)
        XCTAssertTrue(AppIconBadge.isRead(chat, rows: [(ids: ["stored1"], unread: false), (ids: ["s9"], unread: true)]))
        XCTAssertFalse(AppIconBadge.isRead(chat, rows: [(ids: ["s1"], unread: false), (ids: ["stored1"], unread: true)]))
        XCTAssertFalse(AppIconBadge.isRead(chat, rows: [(ids: ["s9"], unread: false)]), "a chat no row lists stays counted")
        XCTAssertFalse(AppIconBadge.isRead(chat, rows: []))
    }

    func testBadgeUpdateLedgerCoordinatesWritesAndSkipsUnchanged() throws {
        let suite = "AppIconBadgeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppIconBadgeTests-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        let initial = AppIconBadge.Ledger(known: [AppIconBadge.Chat(ids: ["s1"], waits: false)], cleared: [["s2"], ["s3"]])
        let seeded = AppIconBadge.updateLedger(defaults: defaults, lockURL: lockURL) { _ in initial }
        XCTAssertEqual(seeded, initial)

        // Two concurrent arrivals clearing distinct chats must both stick.
        let group = DispatchGroup()
        for id in ["s2", "s3"] {
            group.enter()
            DispatchQueue.global().async {
                AppIconBadge.updateLedger(defaults: defaults, lockURL: lockURL) { ledger in
                    AppIconBadge.arrived(AppIconBadge.Chat(ids: [id], waits: false), in: ledger)
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        let finalLedger = AppIconBadge.updateLedger(defaults: defaults, lockURL: lockURL) { $0 }
        XCTAssertEqual(finalLedger.known, initial.known)
        XCTAssertEqual(finalLedger.cleared, [], "coordinated concurrent updates preserve both removals")
    }

    @MainActor
    func testBadgePersistLedgerRunsOffMainThreadAndCapsLockContention() async throws {
        let suite = "AppIconBadgePersistTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppIconBadgePersistTests-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        final class ThreadFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var offMain = false
            func record(isMain: Bool) { lock.withLock { offMain = !isMain } }
            var wasOffMain: Bool { lock.withLock { offMain } }
        }
        let flag = ThreadFlag()
        let written = AppIconBadge.Ledger(known: [AppIconBadge.Chat(ids: ["s1"], waits: true)], cleared: [["s2"]])
        await AppIconBadge.persistLedger(written, defaults: defaults, lockURL: lockURL) {
            flag.record(isMain: Thread.isMainThread)
        }
        XCTAssertTrue(flag.wasOffMain, "persistLedger performs flock/UserDefaults I/O off the main thread")
        let readBack = AppIconBadge.updateLedger(defaults: defaults, lockURL: lockURL) { $0 }
        XCTAssertEqual(readBack, written)

        // Even while another descriptor holds LOCK_EX, the retry budget stays
        // bounded (~100 ms, never 1 s). Timed on the synchronous path, which
        // takes the same lock, so the hops to the ledger queue and back to the
        // main actor (slow on a busy simulator) stay out of the measurement.
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return XCTFail("couldn't open the lock file to hold it") }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("couldn't hold the lock to contend with") }
        let updated = AppIconBadge.Ledger(known: [AppIconBadge.Chat(ids: ["s3"], waits: false)], cleared: [])
        let waited = ContinuousClock().measure {
            AppIconBadge.updateLedger(defaults: defaults, lockURL: lockURL) { _ in updated }
        }
        XCTAssertLessThan(waited, .milliseconds(500), "bounded retry budget avoids 1s stall under contention")
        XCTAssertEqual(AppIconBadge.updateLedger(defaults: defaults, lockURL: nil) { $0 }, updated)

        // persistLedger still writes while the lock stays held.
        let persisted = AppIconBadge.Ledger(known: [AppIconBadge.Chat(ids: ["s4"], waits: true)], cleared: [])
        await AppIconBadge.persistLedger(persisted, defaults: defaults, lockURL: lockURL)
        XCTAssertEqual(AppIconBadge.updateLedger(defaults: defaults, lockURL: nil) { $0 }, persisted)
    }
}
