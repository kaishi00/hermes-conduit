//
//  PhoneSyncTests.swift
//  ConduitTests
//
//  Calendar, reminders, Focus and phone status: a pass sets up a key, sends
//  sealed uploads with only what changed, and trades results for the
//  changes Hermes asked for, applying new items without asking only when
//  the user chose that. Written as an extension of an existing suite: the CI
//  test planner is at capacity for new XCTestCase classes.
//

import CoreLocation
import CryptoKit
import EventKit
import UIKit
import XCTest
@testable import Conduit

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    func testPhoneItemsLeaveOutALinkTooLongForTheHost() throws {
        // phone_store MAX_URL_CHARS: a longer url refuses the whole upload.
        let store = EKEventStore()
        let long = try XCTUnwrap(URL(string: "https://example.com/r?u=" + String(repeating: "a", count: 1_000)))
        let short = try XCTUnwrap(URL(string: "https://example.com/meet"))
        let event = EKEvent(eventStore: store)
        event.calendar = EKCalendar(for: .event, eventStore: store)
        event.title = "Standup"
        event.startDate = Date(timeIntervalSince1970: 1_760_400_000)
        event.endDate = Date(timeIntervalSince1970: 1_760_401_800)
        event.url = long
        XCTAssertNil(try XCTUnwrap(EventKitPhoneSource.json(event, details: true, emails: false))["url"])
        event.url = short
        XCTAssertEqual(try XCTUnwrap(EventKitPhoneSource.json(event, details: true, emails: false))["url"] as? String, short.absoluteString)

        let reminder = EKReminder(eventStore: store)
        reminder.calendar = EKCalendar(for: .reminder, eventStore: store)
        reminder.title = "Read the doc"
        reminder.url = long
        XCTAssertNil(try XCTUnwrap(EventKitPhoneSource.json(reminder, details: true))["url"])
        reminder.url = short
        XCTAssertEqual(try XCTUnwrap(EventKitPhoneSource.json(reminder, details: true))["url"] as? String, short.absoluteString)
    }

    // The notifier's tests/phone_vector.json: both sides must agree.
    func testPhoneSealingMatchesTheNotifierVector() throws {
        let raw = try XCTUnwrap(NotificationE2E.base64URLDecoded("ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"))
        let device = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        let hostPublicKey = "j0DFrbaPJWJK5bIU6nZ6bslNgp09e14a0bpvPiE4KF8"
        let hostPublic = try XCTUnwrap(NotificationE2E.base64URLDecoded(hostPublicKey))
        let kid = "623ffc0d912da4f291e9b21f5e9525a4"
        XCTAssertEqual(PhoneSyncCrypto.keyID(devicePublic: device.publicKey.rawRepresentation, hostPublic: hostPublic), kid)

        let key = try PhoneSyncCrypto.agree(devicePrivate: device, deviceID: "device-vector-1",
                                            hostPublicKey: hostPublicKey, kid: kid)
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(key.ingest), "630785d4c722fbb7302ec37755e28687dc6ad95908044f75d23c2a68c5bda771")
        XCTAssertEqual(hex(key.request), "897af24a563a0c8828564d83559f2c47a9f154ddc247ef3dc7517cb00a4d44e2")
        XCTAssertEqual(hex(key.answer), "0e3aa3a1b6e61220b05cf2bc928c09be5b6dc7aee322e9e79b13d6472da199ec")

        let batch = #"{"batch_id":"batch-vector-1","sent_at":"2026-10-14T08:02:11+01:00","sharing":{"calendar":"full","reminders":true}}"#
        let envelope = try PhoneSyncCrypto.envelope(
            plaintext: Data(batch.utf8), key: key, deviceID: "device-vector-1", batchID: "batch-vector-1",
            nonce: try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12)))
        XCTAssertEqual(envelope["nonce"] as? String, "AAAAAAAAAAAAAAAA")
        XCTAssertEqual(envelope["ct"] as? String,
                       "urNzwshgjVt59WJvei1cvkp4Wc5TcyVM23WAjA5ZYzKt5-yCuj5nf1wcGId5cRo_-gZWSlB6HzCH9-5eRkplX2HfKXWd5MclQSsgzZiR4gfhuMHlK48hL1dZy83OiMzIJ-ooKCr3oyJQ9rEZSdMt5y0D0q468B-Q1dLBKdoYvePegQ")

        let request = #"{"call_id":"call-vector-1","results":[{"id":"ch_vector000001","outcome":"applied","item_id":"e_1"}]}"#
        let exchange = try PhoneSyncCrypto.exchangeEnvelope(
            plaintext: Data(request.utf8), op: "changes", key: key, deviceID: "device-vector-1", callID: "call-vector-1",
            nonce: try ChaChaPoly.Nonce(data: Data(repeating: 1, count: 12)))
        XCTAssertEqual(exchange["ct"] as? String,
                       "gELNGLE22UzmOD9jFhmSx2vvTH46EwCS3bOLvdBDvzUNVtuX4BUIafEHjmztpE2ePKpnfSirlccBF3ofBO7oFtA52hidOys7o54b_F_ExfXTtk3va2EBeRBbjFbj1ozUSOkGbc1cLenEB2JgsArgdPbgyEs")

        let answer: [String: Any] = ["nonce": "AgICAgICAgICAgIC",
                                     "ct": "jzmv7wQbA5r8CkriEVswbKhirSLiYHJJQdLAWdBti6KmGBraXGxE4B3wTTRFUMAGFVB3D6Vcyos"]
        let opened = try PhoneSyncCrypto.openAnswer(answer, op: "changes", key: key, deviceID: "device-vector-1",
                                                    callID: "call-vector-1")
        XCTAssertEqual(String(decoding: opened, as: UTF8.self), #"{"call_id":"call-vector-1","changes":[]}"#)
        XCTAssertThrowsError(try PhoneSyncCrypto.openAnswer(answer, op: "changes", key: key, deviceID: "device-vector-1",
                                                            callID: "call-other"), "An answer to another call is refused")
    }

    /// Issue 4594: iOS runs the Focus filter only while Conduit runs, so an
    /// end while it wasn't running is read from iOS's own Focus at the next
    /// pass and goes then, dated when it was read.
    func testPhoneSyncSendsAFocusEndTheFilterMissed() async throws {
        let host = FakePhoneHost()
        var live: PhoneFocusSnapshot? = PhoneFocusSnapshot(active: true, label: "Work", holdCalls: true,
                                                           at: Date(timeIntervalSince1970: 1_760_300_000))
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), focusReader: { live })
        engine.savePreferences(phonePreferences())

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let first = try XCTUnwrap(host.batches.last?["focus"] as? [String: Any])
        XCTAssertEqual(first["active"] as? Bool, true)
        XCTAssertEqual(first["at"] as? String, PhoneDates.format(Date(timeIntervalSince1970: 1_760_000_000)),
                       "The same Focus keeps the time it turned on")

        // The Focus ended with no filter run: the next pass sends the end.
        live = PhoneFocusSnapshot(active: false, label: nil, holdCalls: false, at: Date(timeIntervalSince1970: 1_760_400_100))
        let kept = await engine.refreshFocus()
        XCTAssertTrue(kept)
        XCTAssertTrue(engine.focusUnsent, "Kept but not sent yet: a later wake sends it")
        let sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertGreaterThan(host.batches.count, sent)
        let ended = try XCTUnwrap(host.batches.last?["focus"] as? [String: Any])
        XCTAssertEqual(ended["active"] as? Bool, false)
        XCTAssertEqual(ended["at"] as? String, PhoneDates.format(Date(timeIntervalSince1970: 1_760_400_100)))

        // iOS can't say: the kept Focus stays, and nothing new goes.
        XCTAssertFalse(engine.focusUnsent, "The host has the end")
        live = nil
        let changed = await engine.refreshFocus()
        XCTAssertFalse(changed)
    }

    func testFocusReconciledOnlyWhenItSaysSomethingElse() {
        let on = PhoneFocusSnapshot(active: true, label: "Work", holdCalls: false, at: Date(timeIntervalSince1970: 1))
        let onLater = PhoneFocusSnapshot(active: true, label: "Work", holdCalls: false, at: Date(timeIntervalSince1970: 2))
        let off = PhoneFocusSnapshot(active: false, label: nil, holdCalls: false, at: Date(timeIntervalSince1970: 3))
        let other = PhoneFocusSnapshot(active: true, label: "Sleep", holdCalls: true, at: Date(timeIntervalSince1970: 4))
        XCTAssertNil(PhoneFocusSnapshot.reconciled(kept: on, live: onLater), "Same Focus: its time stays")
        XCTAssertEqual(PhoneFocusSnapshot.reconciled(kept: on, live: off), off)
        XCTAssertEqual(PhoneFocusSnapshot.reconciled(kept: on, live: other), other)
        XCTAssertNil(PhoneFocusSnapshot.reconciled(kept: on, live: nil), "iOS couldn't say")
        XCTAssertNil(PhoneFocusSnapshot.reconciled(kept: nil, live: off), "Nothing kept: no Focus isn't news")
        XCTAssertEqual(PhoneFocusSnapshot.reconciled(kept: nil, live: on), on)
    }

    func testPhoneSyncSendsOnlyWhatChanged() async throws {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Dentist"), phoneEvent("e_2", "Gym")]
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())

        let first = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(first, .synced)
        XCTAssertEqual(host.keyRequests, 1)
        let full = try XCTUnwrap(host.batches.last?["events"] as? [String: Any])
        XCTAssertEqual(full["full"] as? Bool, true)
        XCTAssertEqual((full["upsert"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["calendar"] as? String, "full")
        XCTAssertNotNil(host.batches.last?["focus"], "Focus goes when shared")

        // Nothing changed: nothing goes, and the key is reused.
        let sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.keyRequests, 1)
        XCTAssertEqual(host.batches.count, sent)

        // One changed, one gone.
        source.events = [phoneEvent("e_1", "Dentist (moved)")]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let diff = try XCTUnwrap(host.batches.last?["events"] as? [String: Any])
        XCTAssertEqual(diff["full"] as? Bool, false)
        XCTAssertEqual((diff["upsert"] as? [[String: Any]])?.map { $0["id"] as? String }, ["e_1"])
        XCTAssertEqual(diff["delete"] as? [String], ["e_2"])

        // A host that lost the key: set it up again and send everything.
        host.forgetKey()
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.keyRequests, 2)
        XCTAssertEqual((host.batches.last?["events"] as? [String: Any])?["full"] as? Bool, true)
    }

    /// Only a 409 that says the host lost the key clears it. The notifier's
    /// other 409s (too many devices, a store from a newer plugin) can't be
    /// fixed by a new key: they keep it, and a full host pauses with its
    /// reason.
    func testOnlyAKeyLoss409ForgetsThePhoneKey() async {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Dentist")]
        let host = FakePhoneHost()
        let keys = PhoneKeyBox()
        let engine = makePhoneEngine(source: source, keys: keys)
        engine.savePreferences(phonePreferences())
        // The key is agreed, then the first batch is refused.
        let full = "This profile already keeps calendar data from 4 devices; delete one from Conduit first"
        host.ingestError = DashboardTicketBridgeError.http(status: 409, detail: full)
        let refused = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(refused, .paused(.refused(full)))
        XCTAssertNotNil(keys.key, "A full host is no reason to give up the key")
        XCTAssertEqual(host.keyRequests, 1)

        host.ingestError = DashboardTicketBridgeError.http(
            status: 409, detail: "This device's calendar key isn't on this profile; set it up again"
        )
        let lost = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(lost, .unfinished)
        XCTAssertNil(keys.key, "The host lost the key: the next pass agrees a new one")

        host.ingestError = nil
        let rekeyed = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(rekeyed, .synced)
        XCTAssertEqual(host.keyRequests, 2)
        XCTAssertNotNil(keys.key)
    }

    /// A store written by a newer plugin (`phone_store.py`'s 409 `schema`)
    /// is fixed by updating the plugin, not by a new key: sharing pauses
    /// with the update-the-plugin message and the key stays. A lost key
    /// still sets up again (notifier #342 review).
    func testANewerPluginsStoreAsksForAPluginUpdateAndKeepsTheKey() async {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Dentist")]
        let host = FakePhoneHost()
        let keys = PhoneKeyBox()
        let engine = makePhoneEngine(source: source, keys: keys)
        engine.savePreferences(phonePreferences())
        host.ingestError = DashboardTicketBridgeError.http(
            status: 409, detail: "This calendar store was written by a newer plugin; update the plugin"
        )
        let newer = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(newer, .paused(.pluginMissing))
        XCTAssertEqual(engine.state.pause?.message,
                       AppLocalization.string("Paused: update the Conduit plugin on this host to share your calendar and phone status.", table: .phone))
        XCTAssertNotNil(keys.key, "A newer plugin's store is no reason to give up the key")
        XCTAssertEqual(host.keyRequests, 1)

        // The bare code, should a host send it.
        host.ingestError = DashboardTicketBridgeError.http(status: 409, detail: "schema")
        let code = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(code, .paused(.pluginMissing))
        XCTAssertNotNil(keys.key)
        XCTAssertEqual(host.keyRequests, 1)

        host.ingestError = DashboardTicketBridgeError.http(status: 409, detail: "unknown_key")
        let lost = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(lost, .unfinished)
        XCTAssertNil(keys.key, "The host lost the key: the next pass agrees a new one")

        host.ingestError = nil
        let rekeyed = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(rekeyed, .synced)
        XCTAssertEqual(host.keyRequests, 2)
    }

    func testALargePhoneSnapshotGoesInPartsTheHostTakes() async throws {
        // The fake host refuses what the notifier does: bodies over 4 MiB and
        // batches over 5,000 items.
        let notes = String(repeating: "n", count: 2_000)
        let source = FakePhoneCalendarSource()
        source.events = (0..<4_000).map { index in
            var event = phoneEvent("e_\(index)", "Meeting \(index)")
            if index < 2_000 { event["notes"] = notes }
            return event
        }
        source.reminderItems = (0..<1_000).map { ["id": "r_\($0)", "calendar_id": "c_1", "title": "Task \($0)", "completed": false] }
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())

        let synced = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(synced, .synced)
        let parts = host.batches
        XCTAssertGreaterThan(parts.count, 1)
        for part in parts {
            XCTAssertEqual(part["sent_at"] as? String, parts.first?["sent_at"] as? String, "One pass: the host takes every part")
            XCTAssertNotNil(part["sharing"])
        }
        // Only the first part replaces what the host has; the rest add to it.
        XCTAssertEqual((parts.first?["events"] as? [String: Any])?["full"] as? Bool, true)
        XCTAssertEqual((parts.first?["reminders"] as? [String: Any])?["full"] as? Bool, true)
        XCTAssertNotNil(parts.first?["calendars"])
        XCTAssertNotNil(parts.first?["status"])
        for part in parts.dropFirst() {
            XCTAssertNotEqual((part["events"] as? [String: Any])?["full"] as? Bool, true)
            XCTAssertNotEqual((part["reminders"] as? [String: Any])?["full"] as? Bool, true)
            XCTAssertNil(part["calendars"])
            XCTAssertNil(part["status"])
        }
        func ids(_ section: String) -> [String] {
            parts.flatMap { ($0[section] as? [String: Any])?["upsert"] as? [[String: Any]] ?? [] }.compactMap { $0["id"] as? String }
        }
        XCTAssertEqual(ids("events"), source.events.compactMap { $0["id"] as? String })
        XCTAssertEqual(ids("reminders"), source.reminderItems.compactMap { $0["id"] as? String })

        // A small change still goes as one upload.
        source.events[0]["title"] = "Moved"
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, parts.count + 1)
        XCTAssertEqual(((host.batches.last?["events"] as? [String: Any])?["upsert"] as? [[String: Any]])?.count, 1)

        // A part the host doesn't take: nothing counts as sent, so the next
        // pass starts over whole.
        let other = makePhoneEngine(source: source)
        other.savePreferences(phonePreferences())
        host.forgetKey()
        host.failIngest = 2
        let failed = await other.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertNotEqual(failed, .synced)
        XCTAssertTrue(other.state.eventHashes.isEmpty, "Nothing is recorded as sent before the last part")
        XCTAssertNil(other.state.lastFullSync)
        host.failIngest = nil
        let retried = host.batches.count
        let again = await other.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(again, .synced)
        XCTAssertEqual((host.batches[retried]["events"] as? [String: Any])?["full"] as? Bool, true)
        XCTAssertEqual(other.state.eventHashes.count, 4_000)
    }

    func testManyDeletionsGoInPartsTheHostTakes() throws {
        // A calendar removed on the phone: thousands of deletions and the new
        // calendar list, more than the host's 5,000 items in one upload.
        let batch: [String: Any] = [
            "sent_at": "2026-10-19T08:00:00Z",
            "sharing": ["calendar": "full"],
            "calendars": [["id": "c_2", "title": "Work", "kind": "event"]],
            "events": ["full": false, "upsert": [[String: Any]](), "delete": (0..<4_000).map { "e_\($0)" }],
            "reminders": ["full": false, "upsert": [["id": "r_new", "title": "Task"]], "delete": (0..<1_500).map { "r_\($0)" }],
        ]
        let parts = PhoneSyncEngine.parts(of: batch, maxItems: 5_000, maxBytes: 3_000_000)
        XCTAssertGreaterThan(parts.count, 1)
        for part in parts {
            XCTAssertLessThanOrEqual(FakePhoneHost.items(in: part), 5_000)
            XCTAssertEqual(part["sent_at"] as? String, "2026-10-19T08:00:00Z")
        }
        XCTAssertNotNil(parts.first?["calendars"])
        XCTAssertNil(parts.last?["calendars"])
        func all(_ section: String, _ list: String) -> [String] {
            parts.flatMap { (($0[section] as? [String: Any])?[list] as? [Any]) ?? [] }
                .compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["id"] as? String) }
        }
        XCTAssertEqual(all("events", "delete"), (0..<4_000).map { "e_\($0)" })
        XCTAssertEqual(all("reminders", "delete"), (0..<1_500).map { "r_\($0)" })
        XCTAssertEqual(all("reminders", "upsert"), ["r_new"])

        // An upload that fits is unchanged, as one part.
        var small = batch
        small["events"] = ["full": false, "upsert": [[String: Any]](), "delete": ["e_1"]]
        small["reminders"] = ["full": false, "upsert": [["id": "r_new", "title": "Task"]], "delete": ["r_1"]]
        let one = PhoneSyncEngine.parts(of: small, maxItems: 5_000, maxBytes: 3_000_000)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one.first.map { NSDictionary(dictionary: $0) }, NSDictionary(dictionary: small))

        // The first part's shortcuts count too, as the host counts them (issue 3023).
        let edge: [String: Any] = [
            "sent_at": "2026-10-19T08:00:00Z",
            "shortcuts": [["id": "s_1", "name": "Log water"]],
            "photos": ["full": false, "upsert": [[String: Any]](), "delete": (0..<5_000).map { "p_\($0)" }],
        ]
        let split = PhoneSyncEngine.parts(of: edge, maxItems: 5_000, maxBytes: 3_000_000)
        XCTAssertEqual(split.count, 2)
        for part in split { XCTAssertLessThanOrEqual(FakePhoneHost.items(in: part), 5_000) }
        XCTAssertNotNil(split.first?["shortcuts"])
        XCTAssertNil(split.last?["shortcuts"])
        XCTAssertEqual(((split.first?["photos"] as? [String: Any])?["delete"] as? [Any])?.count, 4_999)
        XCTAssertEqual(split.flatMap { (($0["photos"] as? [String: Any])?["delete"] as? [String]) ?? [] },
                       (0..<5_000).map { "p_\($0)" })
    }

    func testAWakeForTheStatusSendsItEvenUnchangedAndTurnStatusFollowsWhatsShared() async throws {
        let host = FakePhoneHost()
        var now = Date(timeIntervalSince1970: 1_760_400_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "phone-sync-\(UUID().uuidString)")!
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), folder: folder, defaults: defaults,
                                     keys: PhoneKeyBox(), now: { now })
        engine.savePreferences(phonePreferences())
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertNotNil(host.batches.last?["status"])
        let sent = host.batches.count
        // Unchanged a minute later: not sent again.
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent)
        let quiet = sent
        // The host woke the phone for it (conduit_phone's fresh, issue 888): it goes, once.
        engine.sendStatusOnNextPass()
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, quiet + 1)
        XCTAssertNotNil(host.batches.last?["status"])
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, quiet + 1)

        // With each message: only while the status or Focus is shared.
        var choices = PhoneSyncPreferences(calendar: .off, reminders: false, status: true, focus: false)
        XCTAssertEqual(choices.sharingJSON["turn_status"] as? Bool, false)
        choices.turnStatus = true
        XCTAssertEqual(choices.sharingJSON["turn_status"] as? Bool, true)
        choices.status = false
        XCTAssertFalse(choices.turnStatus)
        XCTAssertEqual(choices.sharingJSON["turn_status"] as? Bool, false)
        choices.focus = true
        XCTAssertTrue(choices.turnStatus, "The choice is kept while neither is shared")

        // The voice modes that may use the calendar and phone go with every
        // upload, for Conduit for desktop's calls; none is an empty list.
        XCTAssertEqual(choices.sharingJSON["voice_readers"] as? [String], [])
        choices.voiceReaders = ["grok-live"]
        XCTAssertEqual(choices.sharingJSON["voice_readers"] as? [String], ["grok-live"])
        // Share with this host's other profiles: off until chosen, and in
        // every upload's sharing, so the host's other profiles read it only then.
        XCTAssertEqual(choices.sharingJSON["other_profiles"] as? Bool, false)
        choices.otherProfiles = true
        XCTAssertEqual(choices.sharingJSON["other_profiles"] as? Bool, true)
    }

    func testPhoneSyncPostsNothingNewOnlyAsAKeepalive() async throws {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Dentist")]
        let host = FakePhoneHost()
        var now = Date(timeIntervalSince1970: 1_760_400_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "phone-sync-\(UUID().uuidString)")!
        let keys = PhoneKeyBox()
        let engine = makePhoneEngine(source: source, folder: folder, defaults: defaults, keys: keys, now: { now })
        // Phone status off: its own 15-minute refresh would post anyway.
        var preferences = phonePreferences()
        preferences.status = false
        engine.savePreferences(preferences)

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 1)

        // Nothing new: only the status read, no upload.
        now += 60
        let quiet = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(quiet, .synced)
        XCTAssertEqual(host.batches.count, 1)
        XCTAssertEqual(host.statusRequests, 2)

        // A change Hermes asked for still arrives: the status says it waits.
        host.changes = [["id": "ch_add", "kind": "add_reminder", "auto": false, "fields": ["title": "Buy milk"]]]
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 1)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_add"])

        // Relaunched on the same state (as its writer leaves it): still
        // nothing to send. The first engine's queued writes land first, or
        // one could land over the relaunched engine's state later on.
        engine.waitForStateWrites()
        XCTAssertTrue(PhoneSyncStateStore(url: folder.appendingPathComponent("state.json")).save(engine.state))
        let relaunched = makePhoneEngine(source: source, folder: folder, defaults: defaults, keys: keys, now: { now })
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 1)

        // While the user is there (a message), a quarter hour is enough.
        now += 14 * 60
        _ = await relaunched.sync(deadline: .distantFuture, keepalive: ContextUploadPolicy.phoneKeepalive(for: .messageSent),
                                  request: host.handle)
        XCTAssertEqual(host.batches.count, 2)
        XCTAssertNil(host.batches.last?["events"])
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, keepalive: ContextUploadPolicy.phoneKeepalive(for: .messageSent),
                                  request: host.handle)
        XCTAssertEqual(host.batches.count, 2)

        // In the background, once the last upload is a few hours old.
        now += ContextUploadPolicy.phoneKeepalive - 120
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 2)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 3)
        XCTAssertNil(host.batches.last?["events"])
        XCTAssertNotNil(host.batches.last?["sharing"])

        // Sharing narrowed: the host must hear it at once.
        var narrower = relaunched.preferences
        narrower.details = !narrower.details
        relaunched.savePreferences(narrower)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 4)

        // Share with this host's other profiles changed alone: it goes at
        // once, and once the host has it nothing more goes for it.
        var shared = relaunched.preferences
        shared.otherProfiles = true
        relaunched.savePreferences(shared)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 5)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["other_profiles"] as? Bool, true)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 5)

        // Turned off, but the answer is lost: the host may have it, so
        // turning it back on still goes, with nothing else new.
        shared.otherProfiles = false
        relaunched.savePreferences(shared)
        host.loseAnswers = true
        // The frame is unknown on disk before the upload goes, so an app
        // closed while it waits relaunches knowing it too.
        let stateFile = PhoneSyncStateStore(url: folder.appendingPathComponent("state.json"))
        var frameOnDiskWhileSending: String?? = .none
        host.onIngest = { frameOnDiskWhileSending = .some(stateFile.loadIfReadable()?.frameHash) }
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 6)
        host.onIngest = nil
        XCTAssertEqual(frameOnDiskWhileSending, .some(nil), "Cleared and written before the upload went")
        XCTAssertNotNil(stateFile.loadIfReadable(), "The state file still reads")
        XCTAssertNil(relaunched.state.frameHash)
        host.loseAnswers = false
        shared.otherProfiles = true
        relaunched.savePreferences(shared)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 7)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["other_profiles"] as? Bool, true)

        // A new frame whose cleared hash can't be written holds the upload
        // until it can, though the hash in memory reads cleared (#3143).
        shared.otherProfiles = false
        relaunched.savePreferences(shared)
        let statePath = folder.appendingPathComponent("state.json")
        relaunched.waitForStateWrites()
        try? FileManager.default.removeItem(at: statePath)
        try FileManager.default.createDirectory(at: statePath, withIntermediateDirectories: true)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 7, "Nothing goes while the state can't be written")
        try FileManager.default.removeItem(at: statePath)
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 8, "Written now, it goes")
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["other_profiles"] as? Bool, false)

        // An older plugin's status doesn't say what's waiting: every pass posts.
        host.reportsPending = false
        now += 60
        _ = await relaunched.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 9)
    }

    /// A frame hash cleared in memory whose write didn't land is written
    /// before the upload goes (the frame gate's `saved == nil` arm, issue
    /// 3147): the host starting over clears it, and the pass that did
    /// couldn't write the state.
    func testAClearedFrameHashThatDidntReachDiskHoldsTheUpload() async throws {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Dentist")]
        let host = FakePhoneHost()
        var now = Date(timeIntervalSince1970: 1_760_400_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        let engine = makePhoneEngine(source: source, folder: folder, now: { now })
        engine.savePreferences(phonePreferences())
        func waitUntil(_ what: String, _ condition: () -> Bool) async {
            for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition(), what)
        }

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 1)
        XCTAssertNotNil(engine.state.frameHash)
        let statePath = folder.appendingPathComponent("state.json")
        let stateFile = PhoneSyncStateStore(url: statePath)
        await waitUntil("The first pass's state is on disk") {
            let onDisk = stateFile.loadIfReadable()
            return onDisk?.frameHash == engine.state.frameHash && onDisk?.lastSync == engine.state.lastSync
        }

        // The state can't be written, the host started over, and its
        // upload fails: what was sent is forgotten, the frame's hash too,
        // and the pass's own write doesn't land.
        try FileManager.default.removeItem(at: statePath)
        try FileManager.default.createDirectory(at: statePath, withIntermediateDirectories: true)
        host.generation = "g2"
        host.ingestError = URLError(.timedOut)
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertNil(engine.state.frameHash, "The host started over: the frame it has is unknown")
        XCTAssertEqual(host.batches.count, 1)
        await waitUntil("The pass's write didn't land") { engine.lastStateWriteFailed }

        // The hash already reads cleared in memory, but not on disk:
        // nothing goes until it is.
        host.ingestError = nil
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 1, "Nothing goes while the cleared hash isn't on disk")
        try FileManager.default.removeItem(at: statePath)
        now += 60
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, 2, "Written now, it goes")
        XCTAssertNotNil(engine.state.frameHash)
    }

    func testPhoneChangesAskUnlessTheUserChoseAddWithoutAsking() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        host.changes = [
            ["id": "ch_add", "kind": "add_reminder", "auto": true, "fields": ["title": "Buy milk"]],
            ["id": "ch_del", "kind": "delete_event", "auto": false, "target": ["event_id": "e_1"], "fields": [String: Any]()],
        ]
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        // "Ask me each time": both wait for the user.
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_add", "ch_del"])
        XCTAssertTrue(source.applied.isEmpty)

        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: false)
        XCTAssertEqual(source.applied, ["ch_add"])
        host.changes = []
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.reported.map { $0["id"] as? String }, ["ch_add", "ch_del"])
        XCTAssertEqual(host.reported.map { $0["outcome"] as? String }, ["applied", "dismissed"])
        XCTAssertTrue(engine.state.unreported.isEmpty)

        // "Add without asking": a new item goes straight in, a deletion still asks.
        var preferences = phonePreferences()
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        host.changes = [
            ["id": "ch_add2", "kind": "add_event", "auto": true,
             "fields": ["title": "Lunch", "start": "2026-10-15T12:00:00Z", "end": "2026-10-15T13:00:00Z"]],
            ["id": "ch_del2", "kind": "delete_event", "auto": false, "target": ["event_id": "e_1"], "fields": [String: Any]()],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, ["ch_add", "ch_add2"])
        XCTAssertEqual(engine.autoAdded?.title, "Lunch")
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_del2"])

        // A report the host lost: the change comes back, and isn't applied twice.
        host.ignoreResults = true
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, ["ch_add", "ch_add2"])
        XCTAssertEqual(engine.state.unreported.map(\.id), ["ch_add2"], "Reported again next time")

        // An added item counts as sent, so once it's gone from the phone
        // (Undo, or deleted in Calendar) the next upload deletes it on the host.
        let deletions = host.batches.compactMap { ($0["events"] as? [String: Any])?["delete"] as? [String] }.flatMap { $0 }
        XCTAssertTrue(deletions.contains("item_ch_add2"))
    }

    func testReadOnlyCalendarAndRemindersNeverTakeHermesChanges() async throws {
        let source = FakePhoneCalendarSource()
        source.events = [phoneEvent("e_1", "Team sync")]
        let host = FakePhoneHost()
        host.changes = [
            ["id": "ch_add", "kind": "add_event", "auto": true,
             "fields": ["title": "Lunch", "start": "2026-10-15T12:00:00Z", "end": "2026-10-15T13:00:00Z"]],
            ["id": "ch_del", "kind": "delete_event", "auto": false, "target": ["event_id": "e_1"], "fields": [String: Any]()],
            ["id": "ch_done", "kind": "complete_reminder", "auto": false, "target": ["reminder_id": "r_1"], "fields": [String: Any]()],
        ]
        let engine = makePhoneEngine(source: source)
        var preferences = phonePreferences()
        preferences.calendar = .readOnly
        preferences.remindersReadOnly = true
        preferences.autoAdd = true
        engine.savePreferences(preferences)

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        // Read: events still go to the host, marked read-only in a way a
        // host from before read-only still takes.
        let sharing = try XCTUnwrap(host.batches.first?["sharing"] as? [String: Any])
        XCTAssertEqual(sharing["calendar"] as? String, "full")
        XCTAssertEqual(sharing["calendar_read_only"] as? Bool, true)
        XCTAssertEqual(sharing["reminders_read_only"] as? Bool, true)
        XCTAssertNotNil(host.batches.first?["events"])
        // Never changed: no card, nothing applied, each refused back to Hermes.
        XCTAssertTrue(engine.prompts.isEmpty)
        XCTAssertTrue(source.applied.isEmpty)
        XCTAssertEqual(engine.state.unreported.map(\.id), ["ch_add", "ch_del", "ch_done"])
        XCTAssertTrue(engine.state.unreported.allSatisfy { $0.outcome == .failed })
        XCTAssertNil(engine.state.answered["ch_add"], "A refusal is the setting now, not the user's answer")
        // Nor in a voice call.
        let voiceAdd = try XCTUnwrap(PhoneChange(json: ["id": "v_1", "kind": "add_reminder", "fields": ["title": "Milk"]]))
        do {
            _ = try await engine.applyFromVoice(voiceAdd)
            XCTFail("A read-only list takes no additions")
        } catch {}
        XCTAssertTrue(source.applied.isEmpty)
        XCTAssertEqual(PhoneVoiceTools.tools(for: preferences, access: .full, remindersAuthorized: true).map(\.name),
                       [PhoneVoiceTools.changesTool])

        // A card shown before the user made the calendar read-only isn't applied after.
        var writable = phonePreferences()
        writable.remindersReadOnly = false
        engine.savePreferences(writable)
        host.changes = [["id": "ch_later", "kind": "delete_event", "auto": false, "target": ["event_id": "e_1"],
                         "fields": [String: Any]()]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let card = try XCTUnwrap(engine.prompts.first)
        engine.savePreferences(preferences)
        await engine.answer(card, approve: true)
        XCTAssertTrue(source.applied.isEmpty)
        XCTAssertEqual(engine.state.answered["ch_later"]?.outcome, .failed)

        // Each level allows only its own changes.
        XCTAssertTrue(PhoneSyncPreferences(calendar: .writeOnly).allows(.addEvent))
        XCTAssertFalse(PhoneSyncPreferences(calendar: .writeOnly).allows(.updateEvent))
        XCTAssertFalse(PhoneSyncPreferences(calendar: .readOnly).allows(.addEvent))
        XCTAssertTrue(PhoneSyncPreferences(calendar: .full, reminders: true).allows(.deleteReminder))
        // Read-only without read access in the Settings app leaves nothing.
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(preferences, access: .writeOnly, remindersAuthorized: true)["calendar"] as? String, "off")
        // Saved before read-only (no key): still writable.
        let saved = try JSONEncoder().encode(phonePreferences())
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("remindersReadOnly"))
        XCTAssertTrue(try JSONDecoder().decode(PhoneSyncPreferences.self, from: saved).allows(.completeReminder))
    }

    func testPhoneChangeNeedsWhatItActsOn() throws {
        XCTAssertNil(PhoneChange(json: ["id": "ch_1", "kind": "delete_event", "fields": [String: Any]()]), "A deletion names its event")
        XCTAssertNil(PhoneChange(json: ["id": "ch_1r", "kind": "delete_reminder", "fields": [String: Any]()]), "A deletion names its reminder")
        let deletion = try XCTUnwrap(PhoneChange(json: ["id": "ch_1d", "kind": "delete_reminder", "target": ["reminder_id": "r_1"]]))
        XCTAssertEqual(deletion.reminderID, "r_1")
        XCTAssertFalse(deletion.kind.addsWithoutAsking, "Deleting always asks")
        XCTAssertFalse(deletion.kind.isEvent)
        XCTAssertTrue(PhoneChangeWording.isRemoval(deletion.kind))
        XCTAssertEqual(PhoneChangeWording.approveTitle(deletion), "Delete")
        let named = try XCTUnwrap(PhoneChange(json: ["id": "ch_1n", "kind": "delete_reminder", "target": ["reminder_id": "r_1"],
                                                     "fields": ["title": "Buy milk"]]))
        XCTAssertEqual(PhoneChangeWording.detail(named), "Buy milk", "The card names what it deletes")
        XCTAssertNil(PhoneChange(json: ["id": "ch_2", "kind": "add_event", "fields": ["title": "No time"]]))
        XCTAssertNil(PhoneChange(json: ["id": "ch_3", "kind": "format_disk"]))
        let change = PhoneChange(json: ["id": "ch_4", "kind": "add_reminder", "auto": true,
                                        "fields": ["title": "Call mum", "due": "2026-10-16", "url": "javascript:alert(1)"]])
        XCTAssertEqual(change?.fields.title, "Call mum")
        XCTAssertNotNil(change?.fields.due)
        XCTAssertNil(change?.fields.url, "Only web links")
    }

    func testPhoneDiffSendsChangesAndDeletions() {
        let sent = ["a": PhoneSyncEngine.hash(["id": "a", "title": "A"]), "b": "old"]
        let section = PhoneSyncEngine.diff([["id": "a", "title": "A"], ["id": "c", "title": "C"]], against: sent, full: false)
        XCTAssertEqual(section.upsert.map { $0["id"] as? String }, ["c"])
        XCTAssertEqual(section.delete, ["b"])
        XCTAssertEqual(Set(section.hashes.keys), ["a", "c"])
        let whole = PhoneSyncEngine.diff([["id": "a", "title": "A"]], against: sent, full: true)
        XCTAssertEqual(whole.upsert.count, 1)
        XCTAssertTrue(whole.delete.isEmpty, "A full upload replaces; nothing to delete by id")
        let cut = PhoneSyncEngine.diff([["id": "a", "title": "A"]], against: sent, full: false, truncated: true)
        XCTAssertTrue(cut.delete.isEmpty, "An item past the limit isn't reported deleted")

        // Access taken away in the Settings app narrows what the host is told,
        // and access granted never widens what the user chose.
        let chosen = PhoneSyncPreferences(calendar: .full, reminders: true, status: true, focus: true)
        let narrowed = PhoneSyncEngine.effectiveSharing(chosen, access: .writeOnly, remindersAuthorized: false)
        XCTAssertEqual(narrowed["calendar"] as? String, "write_only")
        XCTAssertEqual(narrowed["reminders"] as? Bool, false)
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(chosen, access: .off, remindersAuthorized: true)["calendar"] as? String, "off")
        let kept = PhoneSyncEngine.effectiveSharing(chosen, access: .full, remindersAuthorized: true)
        XCTAssertEqual(kept["calendar"] as? String, "full")
        XCTAssertEqual(kept["reminders"] as? Bool, true)
        let addOnly = PhoneSyncPreferences(calendar: .writeOnly, reminders: false, status: false, focus: false)
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(addOnly, access: .full, remindersAuthorized: true)["calendar"] as? String, "write_only")
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(addOnly, access: .full, remindersAuthorized: true)["reminders"] as? Bool, false)
        var withEmails = chosen
        withEmails.details = true
        withEmails.attendeeEmails = true
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(withEmails, access: .full, remindersAuthorized: true)["attendee_emails"] as? Bool, true)
        let emailsNarrowed = PhoneSyncEngine.effectiveSharing(withEmails, access: .writeOnly, remindersAuthorized: true)
        XCTAssertEqual(emailsNarrowed["attendee_emails"] as? Bool, false)
        XCTAssertEqual(emailsNarrowed["details"] as? Bool, true, "Details also cover reminder notes")
        XCTAssertEqual(PhoneSyncEngine.effectiveSharing(withEmails, access: .writeOnly, remindersAuthorized: false)["details"] as? Bool,
                       false, "Nothing detailed is sent")
    }

    func testPhoneSettingsLinkOpensOnlyInsideTheApp() throws {
        let url = try XCTUnwrap(URL(string: "conduit://settings/phone"))
        XCTAssertEqual(ConduitAppLink(url: url), .settings(.phone))
        XCTAssertNil(ConduitAppLink(externalURL: url))
    }

    func testPhoneChangesPushIsRecognised() {
        XCTAssertTrue(AppState.isPhoneChangesPush(["conduit": ["type": "phone.changes", "e2e": 1] as [String: Any]]))
        XCTAssertTrue(AppState.isPhoneChangesPush(["body": ["conduit": ["type": "phone.changes"]]]))
        XCTAssertFalse(AppState.isPhoneChangesPush(["conduit": ["type": "response.ready"]]))
    }

    func testPhoneVoiceUsesAreLoggedApart() throws {
        let suite = "PhoneVoiceUses-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        HealthVoiceReadLog.record(mode: .geminiLive, action: "events", key: HealthVoiceReadLog.phoneStorageKey, in: defaults)
        XCTAssertEqual(HealthVoiceReadLog.load(key: HealthVoiceReadLog.phoneStorageKey, from: defaults).entries.map(\.action), ["events"])
        XCTAssertTrue(HealthVoiceReadLog.load(from: defaults).entries.isEmpty, "Health reads keep their own log")
        HealthVoiceReadLog.clear(key: HealthVoiceReadLog.phoneStorageKey, in: defaults)
        XCTAssertTrue(HealthVoiceReadLog.load(key: HealthVoiceReadLog.phoneStorageKey, from: defaults).entries.isEmpty)
    }

    func testPhoneChangeIsNeverAppliedTwice() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        host.changes = [["id": "ch_once", "kind": "add_reminder", "auto": false, "fields": ["title": "Buy milk"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let prompt = try XCTUnwrap(engine.prompts.first)

        // The first approval is still saving when a second one and an
        // exchange land: neither hands the change out again.
        source.holdApply = true
        let first = Task { await engine.answer(prompt, approve: true) }
        for _ in 0..<500 where !source.isHolding { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(source.isHolding)
        await engine.answer(prompt, approve: true)
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(engine.prompts.isEmpty)
        source.releaseApply()
        await first.value
        XCTAssertEqual(source.applied, ["ch_once"])
    }

    /// Add on a Pulse suggestion, or its Undo (0.98.0): the tap was the
    /// asking, so this phone applies that change without its own card, if
    /// the host hands it out within 15 minutes.
    func testAChangeApprovedOnAPulseCardIsAppliedWithoutItsCard() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        var clock = Date(timeIntervalSince1970: 1_760_400_000)
        let engine = makePhoneEngine(source: source, now: { clock })
        engine.savePreferences(phonePreferences())

        // Approved before the host handed it out: applied when it comes, with
        // no card, and reported on the next exchange. Another change still asks.
        await engine.approveFromCard("ch_pulse", kind: .addEvent, sharing: engine.sharingSession)
        host.changes = [
            ["id": "ch_pulse", "kind": "add_event", "auto": false,
             "fields": ["title": "Dinner", "start": "2026-10-25T19:00:00Z", "end": "2026-10-25T21:00:00Z"]],
            ["id": "ch_other", "kind": "add_reminder", "auto": false, "fields": ["title": "Buy milk"]],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, ["ch_pulse"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_other"])
        XCTAssertEqual(engine.state.unreported.map(\.id), ["ch_pulse"])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.reported.map { $0["id"] as? String }, ["ch_pulse"])
        XCTAssertEqual(host.reported.map { $0["outcome"] as? String }, ["applied"])

        // Undo tapped once its delete already waits as a card: applied at once.
        host.changes.append(["id": "ch_undo", "kind": "delete_event", "auto": false,
                             "target": ["event_id": "item_ch_pulse"], "fields": [String: Any]()])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_other", "ch_undo"])
        await engine.approveFromCard("ch_undo", kind: .deleteEvent, sharing: engine.sharingSession)
        XCTAssertEqual(source.applied, ["ch_pulse", "ch_undo"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_other"])

        // One the host doesn't hand out within 15 minutes (another device's,
        // or a relaunch's) gets its card, as any change does.
        await engine.approveFromCard("ch_late", kind: .addReminder, sharing: engine.sharingSession)
        clock = clock.addingTimeInterval(PhoneSyncEngine.cardApprovalWindow + 1)
        host.changes.append(["id": "ch_late", "kind": "add_reminder", "auto": false, "fields": ["title": "Late"]])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, ["ch_pulse", "ch_undo"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_other", "ch_late"])
    }

    /// Issue 2252: a Pulse tap approves the change its card showed. Another
    /// kind under that id, handed out later or already waiting, keeps the
    /// phone's own card.
    func testAPulseApprovalDoesNotApplyAnotherKindOfChangeUnderItsID() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())

        // Shown as a reminder to add; the host hands out a delete under the id.
        await engine.approveFromCard("ch_swap", kind: .addReminder, sharing: engine.sharingSession)
        host.changes = [["id": "ch_swap", "kind": "delete_event", "auto": false,
                         "target": ["event_id": "ev_1"], "fields": [String: Any]()]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, [])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_swap"], "It waits on its card")

        // Its card already waiting: a tap for another kind doesn't answer it.
        await engine.approveFromCard("ch_swap", kind: .addEvent, sharing: engine.sharingSession)
        XCTAssertEqual(source.applied, [])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_swap"])

        // A kind no Pulse card shows is never approved by one.
        await engine.approveFromCard("ch_run", kind: .runShortcut, sharing: engine.sharingSession)
        host.changes.append(["id": "ch_run", "kind": "add_reminder", "auto": false, "fields": ["title": "Buy milk"]])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, [])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_swap", "ch_run"])

        // A tap for another kind while the exchange is still applying another
        // change, after this one was set to get its card: it still gets it.
        var preferences = phonePreferences()
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        host.changes = [
            ["id": "ch_wait", "kind": "delete_event", "auto": false, "target": ["event_id": "ev_2"], "fields": [String: Any]()],
            ["id": "ch_auto", "kind": "add_reminder", "auto": true, "fields": ["title": "Water plants"]],
        ]
        source.holdApply = true
        let exchange = Task { await engine.sync(deadline: .distantFuture, request: host.handle) }
        for _ in 0..<500 where !source.isHolding { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(source.isHolding)
        await engine.approveFromCard("ch_wait", kind: .addEvent, sharing: engine.sharingSession)
        source.releaseApply()
        _ = await exchange.value
        XCTAssertEqual(source.applied, ["ch_auto"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_wait"])

        // Sharing turned off and on again: a tap from before applies nothing,
        // whether it was recorded before the turn-off or its answer came after.
        await engine.approveFromCard("ch_after", kind: .addReminder, sharing: engine.sharingSession)
        let tappedIn = engine.sharingSession
        _ = await engine.turnOff(deleteFromHost: nil)
        await engine.approveFromCard("ch_late_answer", kind: .addReminder, sharing: tappedIn)
        engine.savePreferences(preferences)
        host.changes = [["id": "ch_after", "kind": "add_reminder", "auto": false, "fields": ["title": "Call Sam"]],
                        ["id": "ch_late_answer", "kind": "add_reminder", "auto": false, "fields": ["title": "Book table"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.applied, ["ch_auto"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_after", "ch_late_answer"])
    }

    func testPhoneVoiceCallsReadAnswerAndAdd() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)

        // A read goes sealed to the host with op voice.
        let read = try await engine.voiceRead(tool: "conduit_calendar", arguments: ["action": "next"], provider: "gemini-live",
                                              path: "/api/plugins/conduit_push/voice-tools/call", request: host.handle)
        XCTAssertEqual((read as? [String: Any])?["tool"] as? String, "conduit_calendar")

        // Only what's shared: no reminders shared, no reminder adds.
        var eventsOnly = phonePreferences()
        eventsOnly.reminders = false
        let tools = PhoneVoiceTools.tools(for: eventsOnly, access: .full, remindersAuthorized: true)
        XCTAssertEqual(tools.map(\.name), [PhoneVoiceTools.changesTool, PhoneVoiceTools.addTool, PhoneVoiceTools.updateTool,
                                           PhoneVoiceTools.removeTool])
        let fullAccessAdd = try XCTUnwrap(tools.first { $0.name == PhoneVoiceTools.addTool })
        XCTAssertEqual(((fullAccessAdd.parameters["properties"] as? [String: Any])?["kind"] as? [String: Any])?["enum"] as? [String], ["event"])
        XCTAssertTrue(PhoneVoiceTools.tools(for: PhoneSyncPreferences(), access: .full, remindersAuthorized: true).isEmpty)
        // Nor what iOS no longer allows.
        let noReminders = PhoneVoiceTools.tools(for: phonePreferences(), access: .full, remindersAuthorized: false)
        XCTAssertEqual(((noReminders.first { $0.name == PhoneVoiceTools.addTool }?.parameters["properties"] as? [String: Any])?["kind"] as? [String: Any])?["enum"] as? [String], ["event"])
        XCTAssertEqual(PhoneVoiceTools.tools(for: eventsOnly, access: .off, remindersAuthorized: true).map(\.name), [PhoneVoiceTools.changesTool])
        // Add-only events are never read, so there's no id to delete by.
        let addOnlyTools = PhoneVoiceTools.tools(for: eventsOnly, access: .writeOnly, remindersAuthorized: true)
        XCTAssertEqual(addOnlyTools.map(\.name), [PhoneVoiceTools.changesTool, PhoneVoiceTools.addTool])
        let addOnly = try XCTUnwrap(addOnlyTools.last)
        XCTAssertTrue(addOnly.description.contains("leave the calendar out"))
        XCTAssertFalse(fullAccessAdd.description.contains("leave the calendar out"))

        // A change Hermes asks for is answered out loud.
        host.changes = [["id": "ch_voice", "kind": "add_reminder", "auto": false, "reason": "You asked",
                         "fields": ["title": "Call the plumber"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let changesTool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full, remindersAuthorized: true).first)
        let answer: (PhoneChangePrompt, Bool) async -> Void = { prompt, approve in await engine.answer(prompt, approve: approve) }
        let listed = await PhoneVoiceTools.run(changesTool, arguments: ["action": "list"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertTrue(listed["result"]?.contains("Call the plumber") == true)
        XCTAssertTrue(PhoneVoiceTools.note(for: try XCTUnwrap(engine.prompts.first)).contains("ch_voice"))
        let unconfirmedApproval = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_voice"],
                                                            engine: engine, confirmed: { _, _ in false }, answer: answer)
        XCTAssertNotNil(unconfirmedApproval["error"], "Approving takes the user's own yes")
        XCTAssertTrue(source.applied.isEmpty)
        let approved = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_voice"],
                                                 engine: engine, confirmed: { _, _ in true },
                                                 lastUserTurn: { (UUID(), "yes") }, answer: answer)
        XCTAssertNotNil(approved["result"])
        XCTAssertEqual(source.applied, ["ch_voice"])
        let missing = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_voice"],
                                                engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(missing["error"], "Answered already: not applied twice")

        // An event the user asks for goes in at once and counts as sent.
        let added = await PhoneVoiceTools.run(fullAccessAdd, arguments: ["kind": "event", "title": "Dentist", "start": "2026-10-16T15:00",
                                                                   "calendar": "personal"],
                                              engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(added["result"], added["error"] ?? "")
        let voiceID = try XCTUnwrap(source.applied.last)
        XCTAssertTrue(voiceID.hasPrefix("voice_"))
        XCTAssertEqual(engine.state.eventHashes["item_\(voiceID)"], "")
        let unknown = await PhoneVoiceTools.run(fullAccessAdd, arguments: ["kind": "event", "title": "Gym", "start": "2026-10-16T07:00",
                                                                     "calendar": "Work"],
                                                engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(unknown["error"], "No calendar called Work")
        XCTAssertTrue(added["result"]?.contains("item_\(voiceID)") == true, "The add answers with the new item's id")

        // An event the user asks to delete goes at once, by its id.
        let removeTool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full, remindersAuthorized: true)
            .first { $0.name == PhoneVoiceTools.removeTool })
        XCTAssertEqual(((removeTool.parameters["properties"] as? [String: Any])?["kind"] as? [String: Any])?["enum"] as? [String],
                       ["event", "reminder"])
        let removed = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "event", "id": "e_dentist", "span": "future"],
                                                engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(removed["result"], removed["error"] ?? "")
        let deletion = try XCTUnwrap(source.appliedChanges.last)
        XCTAssertEqual(deletion.kind, .deleteEvent)
        XCTAssertEqual(deletion.eventID, "e_dentist")
        XCTAssertEqual(deletion.span, "future")
        XCTAssertNil(engine.state.eventHashes["item_\(deletion.id)"], "A deletion isn't counted as a new item")
        let reminder = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "reminder", "id": "r_milk"],
                                                 engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(reminder["result"], reminder["error"] ?? "")
        XCTAssertEqual(source.appliedChanges.last?.kind, .deleteReminder)
        XCTAssertEqual(source.appliedChanges.last?.reminderID, "r_milk")
        // Not in a calendar the user left out since the id was read.
        source.itemCalendars["e_hidden"] = "ek_work"
        var leftOut = phonePreferences()
        leftOut.hiddenCalendars = ["ek_work"]
        engine.savePreferences(leftOut)
        let hidden = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "event", "id": "e_hidden"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(hidden["error"])
        XCTAssertNotEqual(source.appliedChanges.last?.eventID, "e_hidden")
        engine.savePreferences(phonePreferences())
        // Only on the user's own yes.
        let unconfirmed = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "event", "id": "e_gym"], engine: engine,
                                                    confirmed: { _, _ in false }, answer: answer)
        XCTAssertNotNil(unconfirmed["error"])
        XCTAssertNotEqual(source.appliedChanges.last?.eventID, "e_gym")
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("Yes, delete it."))
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("remove that one"))
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("Yes, move it."))
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("mark it done"))
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("delete it?"))
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("move it to Friday instead"), "A different change, not a yes")
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("what's on my calendar tomorrow"))
        XCTAssertFalse(PhoneVoiceTools.confirmsChange(""))
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("of the event"), "Agreeing words without a yes or a verb")
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("delete the event"), "The request itself isn't the yes")
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("go ahead and delete that one"))
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("Cancel."), "Cancel is a no to a change or deletion")
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("cancel it"))
        XCTAssertTrue(PhoneVoiceTools.confirmsChange("cancel it", cancelsAlarm: true), "But a yes to cancelling an alarm")
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("No, cancel", cancelsAlarm: true))
        // In each of the app's languages: a yes or a word pointing back,
        // never the request or a no.
        for yes in ["Ja, lösch es.", "Sí, bórralo", "Oui, supprime-le", "Sim, apaga isso", "Да, удали его",
                    "Sì, eliminalo", "Tak, usuń to", "Evet, sil onu", "Ya, hapus itu", "네, 삭제해 주세요", "그거 지워줘",
                    "はい、削除して", "それを消してください", "好的，删掉吧", "把它删了", "好，標記為完成"] {
            XCTAssertTrue(PhoneVoiceTools.confirmsChange(yes), yes)
        }
        for notYes in ["Lösche den Termin", "Nein, lösch es nicht", "Borra la alarma", "No lo borres",
                       "Supprime le rendez-vous", "Ne le supprime pas", "Não apague", "Не удаляй его", "Удали напоминание",
                       "Non cancellarlo", "Nie usuwaj", "Silme", "Jangan hapus itu", "삭제하지 마세요", "削除しないで",
                       "削除してください", "不要删除", "删除这个事件", "好的，取消", "¿Lo borro?"] {
            XCTAssertFalse(PhoneVoiceTools.confirmsChange(notYes), notYes)
        }
        for yes in ["Ja, schalte ihn aus", "Oui, annule-le", "Да, отмени его", "好的，取消"] {
            XCTAssertTrue(PhoneVoiceTools.confirmsChange(yes, cancelsAlarm: true), yes)
        }
        XCTAssertFalse(PhoneVoiceTools.confirmsChange("Отмени", cancelsAlarm: true), "A bare cancel isn't pointed at the alarm")
        let noID = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "event"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(noID["error"])
        let badSpan = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "event", "id": "e_1", "span": "all"],
                                                engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(badSpan["error"])
        var noReminderSharing = phonePreferences()
        noReminderSharing.reminders = false
        engine.savePreferences(noReminderSharing)
        let notShared = await PhoneVoiceTools.run(removeTool, arguments: ["kind": "reminder", "id": "r_milk"],
                                                  engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(notShared["error"], "Reminders turned off mid-call: none deleted")
        XCTAssertNotNil(PhoneVoiceTools.localTime("2026-10-16T15:00"))
        XCTAssertEqual(PhoneVoiceTools.localTime("2026-10-16")?.isDate, true)
        XCTAssertNil(PhoneVoiceTools.localTime("Thursday"))
    }

    func testPhoneChangeApproveWaitsForTheUsersOwnYes() async throws {
        PhoneVoiceTools.arrivalTurns = [:]
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        host.changes = [["id": "ch_yes", "kind": "add_reminder", "auto": false,
                         "fields": ["title": "Call the plumber"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let changesTool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full,
                                                              remindersAuthorized: true).first)
        let answer: (PhoneChangePrompt, Bool) async -> Void = { prompt, approve in await engine.answer(prompt, approve: approve) }
        // The turn current when the model first heard of it can't approve it.
        let arrival = UUID()
        _ = await PhoneVoiceTools.run(changesTool, arguments: ["action": "list"], engine: engine,
                                      lastUserTurn: { (arrival, "what did Hermes ask for") }, answer: answer)
        let stale = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_yes"],
                                              engine: engine, confirmed: { _, _ in true },
                                              lastUserTurn: { (arrival, "yes") }, answer: answer)
        XCTAssertNotNil(stale["error"], "A yes said before the change was known can't approve it")
        XCTAssertFalse(source.applied.contains("ch_yes"))
        // A yes said after it was known does.
        let approved = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_yes"],
                                                 engine: engine, confirmed: { _, _ in true },
                                                 lastUserTurn: { (UUID(), "yes") }, answer: answer)
        XCTAssertNotNil(approved["result"], approved["error"] ?? "")
        XCTAssertEqual(source.applied, ["ch_yes"])
        // Dismissing needs no yes.
        host.changes = [["id": "ch_dismiss", "kind": "add_reminder", "auto": false,
                         "fields": ["title": "Move the car"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let dismissed = await PhoneVoiceTools.run(changesTool, arguments: ["action": "dismiss", "id": "ch_dismiss"],
                                                  engine: engine, answer: answer)
        XCTAssertNotNil(dismissed["result"])
        XCTAssertFalse(source.applied.contains("ch_dismiss"))
    }

    func testPhoneChangeStillWaitingFromAnEarlierCallIsAnchoredToTheNewCall() async throws {
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        host.changes = [["id": "ch_yes", "kind": "add_reminder", "auto": false,
                         "fields": ["title": "Call the plumber"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let changesTool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full,
                                                              remindersAuthorized: true).first)
        let answer: (PhoneChangePrompt, Bool) async -> Void = { prompt, approve in await engine.answer(prompt, approve: approve) }
        // Heard of in an earlier call, and still waiting when the next starts.
        PhoneVoiceTools.arrivalTurns = ["ch_yes": UUID()]
        PhoneVoiceTools.beginWatch(waiting: ["ch_yes"], turn: nil)
        // In the new call, a "yes" the model lists it under is the turn it
        // arrived in, so it can't approve it.
        let v = UUID()
        _ = await PhoneVoiceTools.run(changesTool, arguments: ["action": "list"], engine: engine,
                                      lastUserTurn: { (v, "yes") }, answer: answer)
        let stale = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_yes"],
                                              engine: engine, confirmed: { _, _ in true },
                                              lastUserTurn: { (v, "yes") }, answer: answer)
        XCTAssertNotNil(stale["error"], "A yes from before this call heard of the change can't approve it")
        XCTAssertTrue(source.applied.isEmpty)
    }

    func testPhoneChangeApproveExcludesTheArrivalTurnWhileWaitingForAYes() async throws {
        PhoneVoiceTools.arrivalTurns = [:]
        let source = FakePhoneCalendarSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        host.changes = [["id": "ch_yes", "kind": "add_reminder", "auto": false,
                         "fields": ["title": "Call the plumber"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let changesTool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full,
                                                              remindersAuthorized: true).first)
        let answer: (PhoneChangePrompt, Bool) async -> Void = { prompt, approve in await engine.answer(prompt, approve: approve) }
        let arrival = UUID()
        _ = await PhoneVoiceTools.run(changesTool, arguments: ["action": "list"], engine: engine,
                                      lastUserTurn: { (arrival, "what did Hermes ask for") }, answer: answer)
        // The poll for the yes is told which turn can't be it.
        var excluded: UUID?
        _ = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_yes"],
                                      engine: engine, confirmed: { _, excluding in excluded = excluding; return false },
                                      lastUserTurn: { (UUID(), "yes") }, answer: answer)
        XCTAssertEqual(excluded, arrival)
        XCTAssertTrue(source.applied.isEmpty)
    }

    /// A GPT-Live turn the model's words split is folded into its first
    /// piece: a change noted against a later piece arrived during that turn,
    /// and a check holding the piece's id reads it through the fold.
    func testAFoldedTurnKeepsAChangesArrivalOnTheKeptPiece() {
        let first = UUID(), later = UUID()
        PhoneVoiceTools.beginWatch(waiting: [], turn: nil)
        PhoneVoiceTools.noteArrival("ch_fold", userTurn: later)
        PhoneVoiceTools.usedConfirmation = later
        PhoneVoiceTools.userTurnFolded([later], into: first)
        XCTAssertEqual(PhoneVoiceTools.arrivalTurns["ch_fold"], first)
        XCTAssertEqual(PhoneVoiceTools.usedConfirmation, first)
        XCTAssertEqual(PhoneVoiceTools.keptTurn(later), first)
        XCTAssertEqual(PhoneVoiceTools.keptTurn(first), first)
        PhoneVoiceTools.beginWatch(waiting: [], turn: nil)
        PhoneVoiceTools.usedConfirmation = nil
        XCTAssertEqual(PhoneVoiceTools.keptTurn(later), later, "a new call starts with no folds")
    }

    /// The wait for a change's yes reads its arrival turn through a fold that
    /// lands while it waits: the kept piece's words began before the change.
    func testAFoldDuringTheWaitForAYesStillRefusesTheArrivalTurn() async {
        let first = UUID(), later = UUID()
        PhoneVoiceTools.beginWatch(waiting: [], turn: nil)
        PhoneVoiceTools.usedConfirmation = nil
        defer { PhoneVoiceTools.beginWatch(waiting: [], turn: nil); PhoneVoiceTools.usedConfirmation = nil }
        var reads = 0
        let refused = await PhoneVoiceTools.userSaysYes(cancelsAlarm: false, excluding: later, readOnce: false) {
            reads += 1
            guard reads > 1 else { return (later, "hmm") }
            PhoneVoiceTools.userTurnFolded([later], into: first)
            return (first, "yes")
        }
        XCTAssertFalse(refused)
        XCTAssertGreaterThan(reads, 2, "kept reading until the deadline")

        // A later turn's yes is taken, once.
        let next = UUID()
        let taken = await PhoneVoiceTools.userSaysYes(cancelsAlarm: false, excluding: later, readOnce: true) { (next, "yes") }
        XCTAssertTrue(taken)
        let again = await PhoneVoiceTools.userSaysYes(cancelsAlarm: false, excluding: nil, readOnce: true) { (next, "yes") }
        XCTAssertFalse(again, "one yes answers one change")
    }

    // MARK: Voice mode setting hint

    func testVoiceModeNotAllowedIsToldWhereToAllowIt() {
        var preferences = phonePreferences()
        let hint = PhoneVoiceTools.settingHint(for: preferences, mode: .gptLive)
        XCTAssertTrue(hint.contains("GPT-Live"), "Names the mode the user would allow")
        XCTAssertTrue(hint.contains("Calendar & phone"), "Names where it's turned on")
        XCTAssertTrue(hint.contains("shares their calendar and their reminders with Hermes"), hint)
        var alarmsOnly = PhoneSyncPreferences()
        alarmsOnly.alarms = true
        alarmsOnly.destination = preferences.destination
        let alarmsHint = PhoneVoiceTools.settingHint(for: alarmsOnly, mode: .gptLive)
        XCTAssertTrue(alarmsHint.contains("shares their alarms with Hermes, but hasn't let this call use it"), alarmsHint)
        XCTAssertFalse(alarmsHint.contains("calendar"), "Only what's shared is named")
        var peopleOnly = PhoneSyncPreferences()
        peopleOnly.contacts = true
        peopleOnly.destination = preferences.destination
        let peopleHint = PhoneVoiceTools.settingHint(for: peopleOnly, mode: .gptLive)
        XCTAssertTrue(peopleHint.contains("shares the people they picked with Hermes"), peopleHint)
        preferences.setVoiceUse(.gptLive, allowed: true)
        XCTAssertEqual(PhoneVoiceTools.settingHint(for: preferences, mode: .gptLive), "", "An allowed mode has the tools instead")
        XCTAssertFalse(PhoneVoiceTools.settingHint(for: preferences, mode: .geminiLive).isEmpty, "Each mode is its own consent")
        var statusOnly = PhoneSyncPreferences(status: true, focus: true)
        statusOnly.destination = preferences.destination
        XCTAssertEqual(PhoneVoiceTools.settingHint(for: statusOnly, mode: .geminiLive), "", "Only phone status: no calendar to point at")
        preferences.destination = nil
        XCTAssertEqual(PhoneVoiceTools.settingHint(for: preferences, mode: .geminiLive), "", "Nothing shared, nothing to point at")
    }

    // MARK: Alarms, timers and people (plugin 0.30.0)

    func testPhoneAlarmChangesNeedWhatTheyAct() throws {
        let weekly = try XCTUnwrap(PhoneChange(json: ["id": "ch_a", "kind": "set_alarm", "auto": true,
                                                      "fields": ["label": "Wake up", "time": "06:30",
                                                                 "repeats": ["fri", "MON", "tue", "wed", "thu", "sun?"]]]))
        XCTAssertEqual(weekly.fields.time, PhoneClockTime(hour: 6, minute: 30))
        XCTAssertEqual(weekly.fields.repeats, ["mon", "tue", "wed", "thu", "fri"], "Known days, in week order")
        XCTAssertTrue(weekly.kind.addsWithoutAsking)
        XCTAssertNil(PhoneChange(json: ["id": "ch_b", "kind": "set_alarm", "fields": ["time": "6:30"]]), "HH:MM only")
        XCTAssertNil(PhoneChange(json: ["id": "ch_c", "kind": "set_alarm", "fields": ["label": "No time"]]))
        XCTAssertNil(PhoneChange(json: ["id": "ch_d", "kind": "set_timer", "fields": ["seconds": 2]]))
        XCTAssertNotNil(PhoneChange(json: ["id": "ch_e", "kind": "set_timer", "fields": ["seconds": 600]]))
        XCTAssertNil(PhoneChange(json: ["id": "ch_f", "kind": "cancel_alarm", "fields": [String: Any]()]), "A cancellation names its alarm")
        let cancel = try XCTUnwrap(PhoneChange(json: ["id": "ch_g", "kind": "cancel_alarm", "target": ["alarm_id": "a1"]]))
        XCTAssertEqual(cancel.alarmID, "a1")
        XCTAssertFalse(cancel.kind.addsWithoutAsking, "Cancelling always asks")
        XCTAssertTrue(PhoneChangeWording.isRemoval(cancel.kind))

        XCTAssertTrue(PhoneChangeWording.alarmSummary(weekly.fields, kind: .setAlarm).hasPrefix("Wake up · "))
        XCTAssertEqual(PhoneChangeWording.days(["mon", "tue", "wed", "thu", "fri"]), "weekdays")
        XCTAssertEqual(PhoneChangeWording.days(["sat", "sun"]), "weekends")
        XCTAssertNil(PhoneChangeWording.days(nil))
    }

    func testPhoneAlarmNextRingFollowsItsDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        // Wednesday 15 October 2025, 12:00 UTC.
        let now = Date(timeIntervalSince1970: 1_760_529_600)
        let time = PhoneClockTime(hour: 6, minute: 30)
        let once = try XCTUnwrap(PhoneAlarmSources.nextRing(time, repeats: nil, after: now, calendar: calendar))
        XCTAssertEqual(once, Date(timeIntervalSince1970: 1_760_509_800 + 86_400), "Tomorrow, the time having passed today")
        let monday = try XCTUnwrap(PhoneAlarmSources.nextRing(time, repeats: ["mon"], after: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.weekday, from: monday), 2)
        let soonest = try XCTUnwrap(PhoneAlarmSources.nextRing(time, repeats: ["mon", "fri"], after: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.weekday, from: soonest), 6, "Friday comes before Monday")
    }

    func testPhoneAlarmsUnsupportedWithoutAlarmKit() {
        let source = PhoneAlarmSources.system(hasAlarmKit: false)
        XCTAssertFalse(source.isSupported, "A Vision Pro has no AlarmKit; touching it crashed at launch")
        XCTAssertEqual(source.alarms(now: Date(), calendar: .current)?.count, 0)
        // The symbol check finds AlarmKit where it is, or alarms would be
        // off everywhere.
        if #available(iOS 26.0, *) {
            XCTAssertTrue(PhoneAlarmSources.alarmKitLoaded)
            XCTAssertTrue(PhoneAlarmSources.system().isSupported)
        }
    }

    func testPhoneAlarmsAndPeopleSyncAndApply() async throws {
        let source = FakePhoneCalendarSource()
        let alarms = FakePhoneAlarmSource()
        alarms.list = [["id": "a_old", "kind": "alarm", "label": "Gym", "fires_at": "2026-10-15T06:00:00Z"]]
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source, alarms: alarms)
        var preferences = phonePreferences()
        preferences.alarms = true
        preferences.contacts = true
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        engine.savePeople([PhonePerson(id: "p_1", name: "Sam Lee", relation: "wife",
                                       phones: [.init(number: "+44 7700 900123", label: "mobile")], birthday: "--04-12")])

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let sharing = try XCTUnwrap(host.batches.last?["sharing"] as? [String: Any])
        XCTAssertEqual(sharing["alarms"] as? Bool, true)
        XCTAssertEqual(sharing["contacts"] as? Bool, true)
        XCTAssertEqual((host.batches.last?["alarms"] as? [[String: Any]])?.map { $0["id"] as? String }, ["a_old"])
        let people = try XCTUnwrap(host.batches.last?["contacts"] as? [[String: Any]])
        XCTAssertEqual(people.first?["relation"] as? String, "wife")
        XCTAssertEqual(people.first?["birthday"] as? String, "--04-12")

        // Nothing changed: neither list goes again (nor anything else).
        var sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent)

        // A timer goes straight in with "Add without asking"; a cancellation asks.
        host.changes = [
            ["id": "ch_timer", "kind": "set_timer", "auto": true, "fields": ["label": "Pasta", "seconds": 600]],
            ["id": "ch_cancel", "kind": "cancel_alarm", "auto": false, "target": ["alarm_id": "a_old"]],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(alarms.applied.map(\.id), ["ch_timer"])
        XCTAssertTrue(source.applied.isEmpty, "Alarms never reach the calendar")
        XCTAssertEqual(engine.autoAdded?.isAlarm, true)
        let prompt = try XCTUnwrap(engine.prompts.first)
        XCTAssertEqual(prompt.id, "ch_cancel")
        XCTAssertNil(prompt.calendarTitle)
        XCTAssertTrue(prompt.alarmTitle?.hasPrefix("Gym · ") == true)

        await engine.answer(prompt, approve: true)
        XCTAssertEqual(alarms.cancelled, ["a_old"])
        // Undo takes the timer back.
        await engine.undo(try XCTUnwrap(engine.autoAdded))
        XCTAssertEqual(alarms.cancelled, ["a_old", "alarm_1"])
        host.changes = []
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.reported.first { $0["id"] as? String == "ch_timer" }?["item_id"] as? String, "alarm_1")
        XCTAssertEqual((host.batches.last?["alarms"] as? [[String: Any]])?.count, 0, "Both gone from the phone")
        // AlarmKit unreadable for a pass: nothing is sent, the host keeps its list.
        alarms.list = [["id": "a_new", "kind": "alarm"]]
        alarms.unreadable = true
        sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(host.batches.dropFirst(sent).allSatisfy { $0["alarms"] == nil })
        alarms.unreadable = false
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual((host.batches.last?["alarms"] as? [[String: Any]])?.count, 1)

        // Turned off: the host is told, and nothing more goes.
        preferences.alarms = false
        preferences.contacts = false
        engine.savePreferences(preferences)
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let off = try XCTUnwrap(host.batches.last?["sharing"] as? [String: Any])
        XCTAssertEqual(off["alarms"] as? Bool, false)
        XCTAssertEqual(off["contacts"] as? Bool, false)
        XCTAssertNil(host.batches.last?["contacts"])
    }

    /// Shortcuts Hermes can run: the list goes when it changes, a run of a
    /// listed shortcut waits for the user's yes (or runs without asking only
    /// on screen), and the text it gave back goes with its outcome.
    func testPhoneShortcutsSyncRunAndReportWhatTheyGaveBack() async throws {
        let runner = FakePhoneShortcutRunner()
        runner.results["Log Water"] = "Logged 250 ml"
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), shortcuts: runner)
        var preferences = phonePreferences()
        preferences.shortcuts = true
        preferences.shortcutList = [try XCTUnwrap(PhoneShortcut(name: " Log Water ", note: "Adds a glass to Health"))]
        engine.savePreferences(preferences)

        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let sharing = try XCTUnwrap(host.batches.last?["sharing"] as? [String: Any])
        XCTAssertEqual(sharing["shortcuts"] as? Bool, true)
        XCTAssertEqual(sharing["shortcuts_auto"] as? Bool, false)
        let listed = try XCTUnwrap(host.batches.last?["shortcuts"] as? [[String: Any]])
        XCTAssertEqual(listed.first?["name"] as? String, "Log Water")
        XCTAssertEqual(listed.first?["note"] as? String, "Adds a glass to Health")
        let sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent, "An unchanged list doesn't go again")

        // Asked: a card, even with "Add without asking" for calendar items.
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        host.changes = [
            ["id": "ch_run", "kind": "run_shortcut", "auto": true, "fields": ["shortcut": "log water", "input": "250"]],
            ["id": "ch_other", "kind": "run_shortcut", "auto": false, "fields": ["shortcut": "Delete Everything"]],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(runner.runs.isEmpty)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_run", "ch_other"])
        XCTAssertNil(engine.prompts.first?.calendarTitle)
        XCTAssertEqual(PhoneChangeWording.detail(engine.prompts[0].change), "log water · “250”")

        // Yes: it runs by its listed name; one that isn't listed never runs.
        await engine.answer(engine.prompts[0], approve: true)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        XCTAssertEqual(runner.runs.map(\.name), ["Log Water"])
        XCTAssertEqual(runner.runs.first?.input, "250")
        host.changes = []
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let ran = try XCTUnwrap(host.reported.first { $0["id"] as? String == "ch_run" })
        XCTAssertEqual(ran["outcome"] as? String, "applied")
        XCTAssertEqual(ran["result"] as? String, "Logged 250 ml")
        XCTAssertEqual(host.reported.first { $0["id"] as? String == "ch_other" }?["outcome"] as? String, "failed")

        // Without asking: only when Conduit is on screen.
        preferences.shortcutsRunWithoutAsking = true
        engine.savePreferences(preferences)
        runner.onScreen = false
        // A run without asking reports as soon as it ends, with no other sync to carry it.
        engine.onRanWithoutAsking = { _ = await engine.sync(deadline: .distantFuture, request: host.handle) }
        host.changes = [["id": "ch_auto", "kind": "run_shortcut", "auto": true, "fields": ["shortcut": "Log Water"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_auto"])
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["shortcuts_auto"] as? Bool, true)
        runner.onScreen = true
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        for _ in 0..<200 where !host.reported.contains(where: { $0["id"] as? String == "ch_auto" }) { await Task.yield() }
        XCTAssertEqual(runner.runs.count, 2)
        XCTAssertTrue(engine.prompts.isEmpty)
        XCTAssertTrue(host.reported.contains { $0["id"] as? String == "ch_auto" }, "Reported by the run's own pass")
        engine.onRanWithoutAsking = nil
        preferences.shortcutsRunWithoutAsking = false
        engine.savePreferences(preferences)

        // Cancelled in Shortcuts: Hermes hears the user said no.
        runner.failure = .cancelled
        host.changes = [["id": "ch_cancel", "kind": "run_shortcut", "auto": false, "fields": ["shortcut": "Log Water"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        XCTAssertEqual(engine.state.answered["ch_cancel"]?.outcome, .dismissed)

        // Sharing turned off and on again while a run is going: what it gave
        // back belongs to the sharing that asked, so it's dropped.
        runner.failure = nil
        host.changes = [["id": "ch_late", "kind": "run_shortcut", "auto": false, "fields": ["shortcut": "Log Water"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let late = try XCTUnwrap(engine.prompts.first { $0.id == "ch_late" })
        runner.whileRunning = {
            _ = await engine.turnOff(deleteFromHost: nil)
            engine.savePreferences(preferences)
        }
        await engine.answer(late, approve: true)
        runner.whileRunning = nil
        XCTAssertNil(engine.state.answered["ch_late"], "A late result never reaches the new sharing")

        // Turned off: refused, and the list stops going.
        preferences.shortcuts = false
        engine.savePreferences(preferences)
        host.changes = [["id": "ch_off", "kind": "run_shortcut", "auto": false, "fields": ["shortcut": "Log Water"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(engine.prompts.isEmpty)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["shortcuts"] as? Bool, false)
        XCTAssertNil(host.batches.last?["shortcuts"])
    }

    func testPhoneShortcutRunURLAndAnswers() async throws {
        // What shortcuts gave back shares one exchange's room, so the
        // sealed body stays under the host's cap.
        let long = String(repeating: "y", count: PhoneChangeResult.resultChars + 10)
        let sent = PhoneChangeResult.json(for: (0..<5).map { PhoneChangeResult(id: "c\($0)", outcome: .applied, result: long) })
        let texts = sent.map { $0["result"] as? String ?? "" }
        XCTAssertEqual(texts.map(\.utf8.count).reduce(0, +), PhoneChangeResult.resultsBytes)
        XCTAssertEqual(texts[0].count, PhoneChangeResult.resultChars)
        XCTAssertNil(sent[4]["result"])
        let emoji = PhoneChangeResult.json(for: [PhoneChangeResult(id: "e", outcome: .applied, result: String(repeating: "🎬", count: 5_000))])
        XCTAssertEqual((emoji[0]["result"] as? String)?.utf8.count, PhoneChangeResult.resultsBytes)

        let url = try XCTUnwrap(PhoneShortcutRunner.runURL(name: "Log Water & Tea", input: "250 ml + ünï", scheme: "conduit", token: "t1"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(url.scheme, "shortcuts")
        XCTAssertEqual(url.host, "x-callback-url")
        XCTAssertEqual(items.first { $0.name == "name" }?.value, "Log Water & Tea")
        XCTAssertEqual(items.first { $0.name == "input" }?.value, "text")
        XCTAssertEqual(items.first { $0.name == "text" }?.value, "250 ml + ünï")
        XCTAssertEqual(items.first { $0.name == "x-success" }?.value, "conduit://shortcut-result/done?token=t1")
        XCTAssertNil(PhoneShortcutRunner.runURL(name: "A", input: nil, scheme: "conduit", token: "t")
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "input" } })

        var opened: [URL] = []
        let runner = PhoneShortcutRunner(open: { opened.append($0); return true }, isActive: { true }, scheme: "conduit")
        async let text = runner.run(name: "Log Water", input: nil)
        for _ in 0..<20 where opened.isEmpty { await Task.yield() }
        let success = try XCTUnwrap(URLComponents(url: try XCTUnwrap(opened.first), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "x-success" }?.value)
        XCTAssertFalse(runner.handle(URL(string: "conduit://session/abc")!), "Other links route elsewhere")
        XCTAssertTrue(runner.handle(URL(string: success + "&result=Logged")!))
        let answer = try await text
        XCTAssertEqual(answer, "Logged")

        let away = PhoneShortcutRunner(open: { _ in true }, isActive: { false }, scheme: "conduit")
        do {
            _ = try await away.run(name: "Log Water", input: nil)
            XCTFail("Runs only on screen")
        } catch {
            XCTAssertEqual(error as? PhoneShortcutError, .notOnScreen)
        }
    }

    /// A contact change's phones or emails with nothing usable in them.
    func testAContactListWithNothingUsableChangesNothing() {
        // Nothing dialable or addressable: the card's lists stay as they are.
        let junk = PhoneContactEdit(json: ["nickname": "Jo", "phones": [["number": "call me"]], "emails": [["address": "nope"]]])
        XCTAssertNil(junk?.phones)
        XCTAssertNil(junk?.emails)
        // An empty list is a deliberate clear.
        let cleared = PhoneContactEdit(json: ["phones": [[String: Any]](), "emails": [[String: Any]]()])
        XCTAssertEqual(cleared?.phones, [])
        XCTAssertEqual(cleared?.emails, [])
        // Usable entries are kept, bad ones dropped.
        let mixed = PhoneContactEdit(json: ["phones": [["number": "+1 555 0100"], ["number": "call me"]]])
        XCTAssertEqual(mixed?.phones?.count, 1)
    }

    /// Contacts Hermes asks to add, change or delete: never without a card,
    /// on the picked person's own card, and the picked people follow.
    func testPhoneContactChangesAskThenFollowThePickedPeople() async throws {
        let contacts = FakePhoneContactsSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), contacts: contacts)
        var preferences = phonePreferences()
        preferences.contacts = true
        preferences.contactsEdit = true
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        engine.savePeople([PhonePerson(id: "p_sam", name: "Sam Lee", relation: "wife", contactID: "C-sam"),
                           PhonePerson(id: "p_alex", name: "Alex Kim", contactID: "C-alex")])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["contacts_edit"] as? Bool, true)

        host.changes = [
            ["id": "ch_add", "kind": "add_contact", "auto": true,
             "fields": ["given_name": "Jo", "family_name": "Park", "relation": "dentist", "name": "Jo Park",
                        "phones": [["number": "+1 555 0100", "label": "work"]]]],
            ["id": "ch_change", "kind": "update_contact", "target": ["contact_id": "p_sam"],
             "fields": ["nickname": "Sammy", "relation": "partner", "name": "Sam Lee"]],
            ["id": "ch_delete", "kind": "delete_contact", "target": ["contact_id": "p_alex"], "fields": ["name": "Alexandra"]],
            ["id": "ch_bad", "kind": "update_contact", "target": ["contact_id": "p_sam"], "fields": ["name": "Sam Lee"]],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_add", "ch_change", "ch_delete"], "Each asks; one that sets nothing is dropped")
        XCTAssertTrue(contacts.changes.isEmpty)
        XCTAssertEqual(PhoneChangeWording.detail(engine.prompts[1].change), "Sam Lee → “Sammy” · partner")
        XCTAssertTrue(PhoneChangeWording.isRemoval(engine.prompts[2].change.kind))
        // The card and a call name the person the phone will delete, not the name Hermes sent.
        XCTAssertEqual(engine.prompts[2].personName, "Alex Kim")
        XCTAssertEqual(PhoneChangeWording.detail(engine.prompts[2].change, personName: engine.prompts[2].personName), "Alex Kim")
        XCTAssertEqual(PhoneVoiceTools.describe(engine.prompts[2])["person"] as? String, "Alex Kim")
        XCTAssertEqual(PhoneVoiceTools.describe(engine.prompts[0])["person"] as? String, "Jo Park",
                       "A new contact the phone has no card for yet goes by the name Hermes gave")

        // Without Contacts access, a yes fails and says why.
        await engine.answer(engine.prompts[0], approve: true)
        XCTAssertEqual(engine.state.answered["ch_add"]?.outcome, .failed)
        contacts.granted = .limited
        _ = await contacts.requestAccess()
        host.changes = Array(host.changes[1...2])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        for prompt in engine.prompts { await engine.answer(prompt, approve: true) }
        XCTAssertEqual(contacts.changes.map(\.contactID), ["C-sam", "C-alex"], "On the picked person's own card")
        XCTAssertEqual(engine.people.map(\.id), ["p_sam"])
        XCTAssertEqual(engine.people.first?.relation, "partner")

        // A new contact joins the picked people with its relation.
        host.changes = [["id": "ch_add2", "kind": "add_contact", "fields": ["given_name": "Jo", "relation": "dentist", "name": "Jo"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        let added = try XCTUnwrap(engine.people.last)
        XCTAssertEqual(added.id, PhonePerson.id(forContact: "C-new"))
        XCTAssertEqual(added.name, "Jo")
        XCTAssertEqual(added.relation, "dentist")
        host.changes = []
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual((host.batches.last?["contacts"] as? [[String: Any]])?.count, 2)

        // Turned off: refused without a card.
        preferences.contactsEdit = false
        engine.savePreferences(preferences)
        host.changes = [["id": "ch_off", "kind": "delete_contact", "target": ["contact_id": "p_sam"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(engine.prompts.isEmpty)
    }

    func testPhonePeoplePickedAgainKeepTheirRelation() {
        let picked = [PhonePerson(id: "p_1", name: "Sam Lee (new)"), PhonePerson(id: "p_2", name: "Alex")]
        let people = PhonePeopleStore.merging(picked, into: [PhonePerson(id: "p_1", name: "Sam Lee", relation: "wife")])
        XCTAssertEqual(people.map(\.name), ["Sam Lee (new)", "Alex"])
        XCTAssertEqual(people.first?.relation, "wife")
        let long = PhonePerson(id: "p_3", name: "Kim", relation: String(repeating: "x", count: 60))
        XCTAssertEqual((long.json["relation"] as? String)?.count, PhonePerson.relationLength)
        XCTAssertNil(PhonePerson(id: "p_4", name: "Lee", relation: "  ").json["relation"])
        XCTAssertEqual(PhonePerson.birthday(DateComponents(year: 1990, month: 4, day: 12)), "1990-04-12")
        XCTAssertEqual(PhonePerson.birthday(DateComponents(month: 4, day: 12)), "--04-12")
        XCTAssertEqual(PhonePerson.id(forContact: "ABC"), PhonePerson.id(forContact: "ABC"))
        XCTAssertNotEqual(PhonePerson.id(forContact: "ABC"), PhonePerson.id(forContact: "ABD"))
        XCTAssertEqual(PhonePerson.plainNumber("+44\u{00A0}7700\u{2011}900123 "), "+44 7700-900123")
        XCTAssertTrue(PhonePerson.isDialable("+44 7700-900123"))
        XCTAssertFalse(PhonePerson.isDialable("1-800-FLOWERS"), "The host takes only dialling signs")
        XCTAssertFalse(PhonePerson.isDialable("--- ..."))
    }

    /// Issue: a contact edited in Contacts after it was picked never reached
    /// Hermes. With Contacts access each sync reads the picked people again;
    /// someone it can't read keeps their last copy and is flagged.
    func testPhonePeopleAreReadAgainFromContactsAtEachSync() async throws {
        let contacts = FakePhoneContactsSource()
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), contacts: contacts)
        var preferences = phonePreferences()
        preferences.contacts = true
        engine.savePreferences(preferences)
        let samID = PhonePerson.id(forContact: "C-sam")
        engine.savePeople([PhonePerson(id: samID, name: "Sam Lee", relation: "wife", contactID: "C-sam")])

        // Not asked yet: nothing is read, and the picked copy goes.
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.contactsAccess, .notAsked)
        XCTAssertTrue(contacts.readIdentifiers.isEmpty)
        XCTAssertNil((host.batches.last?["contacts"] as? [[String: Any]])?.first?["emails"])

        // Allowed, and an email added in Contacts: the next sync sends it, keeping the relation.
        var edited = PhonePerson(id: PhonePerson.id(forContact: "C-sam"), name: "Sam Lee",
                                 emails: [.init(address: "sam@example.com", label: "home")])
        edited.contactID = "C-sam"
        contacts.people["C-sam"] = .person(edited)
        contacts.granted = .limited
        await engine.requestContactsAccess()
        XCTAssertEqual(engine.contactsAccess, .limited)
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let sent = try XCTUnwrap((host.batches.last?["contacts"] as? [[String: Any]])?.first)
        XCTAssertEqual(sent["id"] as? String, samID)
        XCTAssertEqual(sent["relation"] as? String, "wife")
        XCTAssertEqual((sent["emails"] as? [[String: Any]])?.first?["address"] as? String, "sam@example.com")
        XCTAssertNil(sent["contact_id"], "The identifier stays on the phone")
        XCTAssertTrue(engine.peopleProblems.isEmpty)

        // Left out of limited access: flagged, and the host keeps the last copy (nothing new goes).
        contacts.people["C-sam"] = .problem(.notShared)
        let count = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.peopleProblems[samID], .notShared)
        XCTAssertEqual(engine.people.first?.emails.first?.address, "sam@example.com")
        XCTAssertTrue(host.batches.dropFirst(count).allSatisfy { $0["contacts"] == nil })

        // Removed in Conduit: the flag goes with them.
        engine.savePeople([])
        XCTAssertTrue(engine.peopleProblems.isEmpty)
    }

    /// A date on a picked person's card beside the birthday reaches the host
    /// only once turned on for them, and leaves with the next sync after it's
    /// turned off.
    func testAPickedPersonsDateGoesOnlyWhileTurnedOn() async throws {
        let contacts = FakePhoneContactsSource()
        contacts.granted = .full
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), contacts: contacts)
        var preferences = phonePreferences()
        preferences.contacts = true
        engine.savePreferences(preferences)
        let id = PhonePerson.id(forContact: "C-mei")
        engine.savePeople([PhonePerson(id: id, name: "Mei", relation: "sister", contactID: "C-mei")])
        await engine.requestContactsAccess()
        var card = PhonePerson(id: id, name: "Mei")
        card.otherDates = [try XCTUnwrap(PhoneContactDate(kind: .birthday, parts: DateComponents(
            calendar: Calendar(identifier: .chinese), month: 8, day: 15)))]
        contacts.people["C-mei"] = .person(card)

        // On the card, so the row can offer it, but not on its way.
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.people.first?.otherDates, card.otherDates)
        XCTAssertNil(try XCTUnwrap((host.batches.last?["contacts"] as? [[String: Any]])?.first)["dates"])

        func turn(_ on: Bool) async throws -> [String: Any] {
            var people = engine.people
            people[0].share(try XCTUnwrap(people[0].otherDates?.first), on)
            engine.savePeople(people)
            _ = await engine.sync(deadline: .distantFuture, request: host.handle)
            return try XCTUnwrap((host.batches.last?["contacts"] as? [[String: Any]])?.first)
        }
        let on = try await turn(true)
        let sent = try XCTUnwrap((on["dates"] as? [[String: Any]])?.first)
        XCTAssertEqual(sent["calendar"] as? String, "chinese")
        XCTAssertEqual((sent["occurrences"] as? [String])?.count, PhoneContactDate.daysSent)
        // Nothing changed: nothing more goes.
        let count = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, count)
        let off = try await turn(false)
        XCTAssertNil(off["dates"])
        XCTAssertEqual(off["relation"] as? String, "sister")
    }

    /// A switch turned off while the phone can't write is said, and written
    /// at the next sync, so a relaunch doesn't turn it back on.
    func testATurnedOffDateThatCouldntBeSavedIsSavedLater() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        let url = folder.appendingPathComponent("people.json")
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), folder: folder)
        let date = try XCTUnwrap(PhoneContactDate(kind: .anniversary, parts: DateComponents(month: 6, day: 12)))
        var person = PhonePerson(id: "p_mei", name: "Mei")
        person.otherDates = [date]
        person.share(date, true)
        engine.savePeople([person])
        XCTAssertFalse(engine.peopleUnsaved)

        // A folder where the file goes: nothing can be written there.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        person.share(date, false)
        engine.savePeople([person])
        XCTAssertTrue(engine.peopleUnsaved)
        XCTAssertNil(engine.people.first?.json["dates"])

        try FileManager.default.removeItem(at: url)
        await engine.refreshPeople()
        XCTAssertFalse(engine.peopleUnsaved)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "phone-sync-\(UUID().uuidString)"))
        XCTAssertEqual(PhonePeopleStore.load(from: defaults, url: url), [person])
    }

    /// Someone picked before Conduit kept the contact's identifier is found
    /// by their hashed id, then read like the rest; one not found is flagged.
    func testPhonePeoplePickedBeforeTheIdentifierAreFoundByTheirID() async {
        let contacts = FakePhoneContactsSource()
        contacts.granted = .full
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), contacts: contacts)
        let samID = PhonePerson.id(forContact: "C-sam")
        let alexID = PhonePerson.id(forContact: "C-alex")
        engine.savePeople([PhonePerson(id: samID, name: "Sam Lee", relation: "wife"),
                           PhonePerson(id: alexID, name: "Alex", relation: "father")])
        contacts.found = [samID: "C-sam"]
        contacts.people["C-sam"] = .person(PhonePerson(id: "ignored", name: "Sam Lee-Park"))
        await engine.requestContactsAccess()
        XCTAssertEqual(engine.people.map(\.name), ["Sam Lee-Park", "Alex"])
        XCTAssertEqual(engine.people.map(\.id), [samID, alexID])
        XCTAssertEqual(engine.people.map(\.relation), ["wife", "father"])
        XCTAssertEqual(engine.people.first?.contactID, "C-sam")
        XCTAssertEqual(engine.peopleProblems, [alexID: .notFound])
        XCTAssertEqual(contacts.searchedIDs, [samID, alexID])

        // A search that fails says so, never that Alex left Contacts.
        contacts.searchFails = true
        await engine.refreshPeople()
        XCTAssertEqual(engine.peopleProblems, [alexID: .unreadable])

        // A person picked while Contacts was read keeps the picker's copy.
        let (people, problems) = PhonePeopleStore.refreshed(
            [PhonePerson(id: "p_new", name: "Kim", contactID: "C-kim")], reads: [:], found: [:], access: .full)
        XCTAssertEqual(people.first?.name, "Kim")
        XCTAssertTrue(problems.isEmpty)
    }

    func testPhonePeopleStoreMigratesFromUserDefaultsToProtectedFile() throws {
        let suite = "PhonePeopleStoreMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-people-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileURL = folder.appendingPathComponent("people.json")

        let legacy = [PhonePerson(id: "p_1", name: "Sam Lee", relation: "wife", contactID: "C-sam")]
        defaults.set(try JSONEncoder().encode(legacy), forKey: PhonePeopleStore.storageKey)

        let loaded = PhonePeopleStore.load(from: defaults, url: fileURL)
        XCTAssertEqual(loaded, legacy)
        XCTAssertNil(defaults.object(forKey: PhonePeopleStore.storageKey), "Migration must delete the legacy UserDefaults key")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let values = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        // Subsequent loads read from the protected file store without touching UserDefaults.
        XCTAssertEqual(PhonePeopleStore.load(from: defaults, url: fileURL), legacy)

        // Saving an empty list removes the file and keeps UserDefaults clean.
        XCTAssertTrue(PhonePeopleStore.save([], to: defaults, url: fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(defaults.object(forKey: PhonePeopleStore.storageKey))
    }

    /// An update that names another calendar or list moves the item there,
    /// or fails: one that's gone or can't be changed is never silently
    /// skipped while the rest of the change is applied.
    func testPhoneUpdateMovesOrRefusesItsNamedCalendar() throws {
        let calendars = ["work": true, "shared": false]
        func destination(_ id: String?) throws -> Bool? {
            try EventKitPhoneSource.moveDestination(id, find: { calendars[$0] }, isWritable: { $0 })
        }
        XCTAssertNil(try destination(nil), "No calendar named: it stays where it is")
        XCTAssertEqual(try destination("work"), true)
        // The item is still there: the reason names the missing calendar,
        // not the item (#876).
        XCTAssertThrowsError(try destination("deleted")) { error in
            guard case PhoneCalendarSourceError.noSuchCalendar = error else { return XCTFail("\(error)") }
            XCTAssertNotEqual(error.localizedDescription, PhoneCalendarSourceError.notFound.localizedDescription)
        }
        XCTAssertThrowsError(try destination("shared")) { error in
            guard case PhoneCalendarSourceError.readOnly = error else { return XCTFail("\(error)") }
        }
    }

    /// An all-day event lasts whole calendar days: a day with a clock
    /// change (23 or 25 hours) never stretches it into the next date.
    func testPhoneAllDayEventEndsOnItsOwnDayAcrossAClockChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        func day(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day)))
        }
        // New on the 23-hour day the clocks go forward: ends at the next midnight.
        XCTAssertEqual(EventKitPhoneSource.allDayEnd(start: try day(2026, 3, 29), previousLength: nil, calendar: calendar), try day(2026, 3, 30))
        // A one-day event moved onto it keeps one day.
        XCTAssertEqual(EventKitPhoneSource.allDayEnd(start: try day(2026, 3, 29), previousLength: 86_400, calendar: calendar), try day(2026, 3, 30))
        // One moved off the 25-hour day the clocks go back keeps one day too.
        XCTAssertEqual(EventKitPhoneSource.allDayEnd(start: try day(2026, 11, 2), previousLength: 25 * 3600, calendar: calendar), try day(2026, 11, 3))
        // A week across the change keeps its seven days.
        XCTAssertEqual(EventKitPhoneSource.allDayEnd(start: try day(2026, 3, 26), previousLength: 7 * 86_400, calendar: calendar), try day(2026, 4, 2))
        // A short timed event made all-day: one day.
        XCTAssertEqual(EventKitPhoneSource.allDayEnd(start: try day(2026, 3, 29), previousLength: 3600, calendar: calendar), try day(2026, 3, 30))
    }

    /// A due-date update moves only the due alarm: the user's own alarms
    /// on the reminder (a place, another time, an offset) stay (#1001).
    func testPhoneReminderDueUpdateKeepsTheUsersOwnAlarms() throws {
        let oldDue = Date(timeIntervalSince1970: 1_760_400_000)
        let newDue = oldDue.addingTimeInterval(2 * 3600)
        let dueAlarm = EKAlarm(absoluteDate: oldDue)
        let earlier = EKAlarm(absoluteDate: oldDue.addingTimeInterval(-86_400))
        let offset = EKAlarm(relativeOffset: -900)
        let place = EKAlarm()
        place.structuredLocation = EKStructuredLocation(title: "Home")
        place.proximity = .enter

        let moved = EventKitPhoneSource.dueAlarms([dueAlarm, earlier, offset, place], oldDue: oldDue, newDue: newDue)
        XCTAssertFalse(moved.contains { $0 === dueAlarm })
        XCTAssertTrue(moved.contains { $0 === earlier })
        XCTAssertTrue(moved.contains { $0 === offset })
        XCTAssertTrue(moved.contains { $0 === place })
        XCTAssertEqual(moved.compactMap(\.absoluteDate).filter { $0 == newDue }.count, 1)
        XCTAssertEqual(moved.count, 4)

        // Made date-only: the due alarm goes, nothing else does.
        let dateOnly = EventKitPhoneSource.dueAlarms([dueAlarm, earlier, place], oldDue: oldDue, newDue: nil)
        XCTAssertEqual(dateOnly.count, 2)
        XCTAssertTrue(dateOnly.contains { $0 === earlier } && dateOnly.contains { $0 === place })

        // Sent again unchanged: still one due alarm.
        let resent = EventKitPhoneSource.dueAlarms([dueAlarm, place], oldDue: oldDue, newDue: oldDue)
        XCTAssertEqual(resent.compactMap(\.absoluteDate), [oldDue])
        XCTAssertEqual(resent.count, 2)

        // An offset counts from the start date, which may not be the due
        // date: it stays, and the new due time still gets its alarm.
        let atStart = EKAlarm(relativeOffset: 0)
        let following = EventKitPhoneSource.dueAlarms([atStart], oldDue: oldDue, newDue: newDue)
        XCTAssertEqual(following.count, 2)
        XCTAssertIdentical(following.first, atStart)
        XCTAssertEqual(following.last?.absoluteDate, newDue)

        // Only one alarm is the due alarm: the user's second one half a
        // minute later stays.
        let halfMinute = EKAlarm(absoluteDate: oldDue.addingTimeInterval(30))
        let pair = EventKitPhoneSource.dueAlarms([halfMinute, dueAlarm], oldDue: oldDue, newDue: newDue)
        XCTAssertFalse(pair.contains { $0 === dueAlarm })
        XCTAssertTrue(pair.contains { $0 === halfMinute })
        XCTAssertEqual(pair.count, 2)

        // A reminder with no due time before: the user's alarm at that
        // moment is theirs, and the new due time gets its own alarm.
        let mine = EKAlarm(absoluteDate: oldDue)
        let fresh = EventKitPhoneSource.dueAlarms([mine], oldDue: nil, newDue: newDue)
        XCTAssertTrue(fresh.contains { $0 === mine })
        XCTAssertEqual(fresh.count, 2)
    }

    // MARK: - Location alarm tests (D1–D5, D10)

    func testPlaceAlarmResolvesSavedPlaceCaseInsensitive() async throws {
        let places = [
            LocationSavedPlace(id: "1", name: "Office", kind: .work, latitude: 37.3, longitude: -122.0, radius: 200),
            LocationSavedPlace(id: "2", name: "Home",   kind: .home, latitude: 37.4, longitude: -122.1, radius: 100),
        ]
        // Exact match, different case.
        let home = try await EventKitPhoneSource.resolvePlace(name: "home", savedPlaces: places, geocode: { _ in nil })
        XCTAssertEqual(home.latitude,  places[1].latitude,  accuracy: 0.0001)
        XCTAssertEqual(home.longitude, places[1].longitude, accuracy: 0.0001)
        XCTAssertEqual(home.radius, 100)

        // Mixed case finds the right entry and uses its radius.
        let office = try await EventKitPhoneSource.resolvePlace(name: "OFFICE", savedPlaces: places, geocode: { _ in nil })
        XCTAssertEqual(office.latitude, places[0].latitude, accuracy: 0.0001)
        XCTAssertEqual(office.radius, 200)
    }

    func testPlaceAlarmGeocoderPathUsesDefaultRadius() async throws {
        let place = try await EventKitPhoneSource.resolvePlace(
            name: "London",
            savedPlaces: [],
            geocode: { _ in PhoneResolvedPlace(name: "London", latitude: 51.5, longitude: -0.1) }
        )
        XCTAssertEqual(place.latitude, 51.5, accuracy: 0.0001)
        XCTAssertEqual(place.radius, LocationSavedPlace.defaultRadius)
    }

    func testPlaceAlarmProximityDefaultsToArrive() {
        let alarm = EventKitPhoneSource.makeLocationAlarm(
            location: CLLocation(latitude: 37.0, longitude: -122.0),
            radius: 150,
            title: "Home",
            proximity: "arrive"
        )
        XCTAssertEqual(alarm.proximity, .enter)
        let leaveAlarm = EventKitPhoneSource.makeLocationAlarm(
            location: CLLocation(latitude: 37.0, longitude: -122.0),
            radius: 150,
            title: "Work",
            proximity: "leave"
        )
        XCTAssertEqual(leaveAlarm.proximity, .leave)
        // Unknown value → enter (treat as arrive).
        let unknownAlarm = EventKitPhoneSource.makeLocationAlarm(
            location: CLLocation(latitude: 37.0, longitude: -122.0),
            radius: 150,
            title: "X",
            proximity: "unknown"
        )
        XCTAssertEqual(unknownAlarm.proximity, .enter)
    }

    func testPlaceAlarmNotFoundThrows() async {
        do {
            _ = try await EventKitPhoneSource.resolvePlace(
                name: "Nowhere",
                savedPlaces: [],
                geocode: { _ in nil }
            )
            XCTFail("Expected locationNotFound")
        } catch PhoneCalendarSourceError.locationNotFound(let name) {
            XCTAssertEqual(name, "Nowhere")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// CLGeocoder reports a name it doesn't know as an error, not as no placemarks.
    func testPlaceAlarmGeocoderNoResultIsNotFound() async {
        do {
            _ = try await EventKitPhoneSource.resolvePlace(
                name: "Nowhere",
                savedPlaces: [],
                geocode: { _ in throw CLError(.geocodeFoundNoResult) }
            )
            XCTFail("Expected locationNotFound")
        } catch PhoneCalendarSourceError.locationNotFound(let name) {
            XCTAssertEqual(name, "Nowhere")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPlaceAlarmLookupFailedThrows() async {
        struct FakeNetworkError: Error {}
        do {
            _ = try await EventKitPhoneSource.resolvePlace(
                name: "Anywhere",
                savedPlaces: [],
                geocode: { _ in throw FakeNetworkError() }
            )
            XCTFail("Expected locationLookupFailed")
        } catch PhoneCalendarSourceError.locationLookupFailed(let name) {
            XCTAssertEqual(name, "Anywhere")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// The place the card showed is the one applied, not a new lookup.
    func testPlaceAlarmUsesThePlaceChosenOnTheCard() async throws {
        let chosen = PhoneResolvedPlace(name: "City Clinic", address: "1 High St", latitude: 51.5, longitude: -0.1, radius: 200)
        let used = try await EventKitPhoneSource.place(for: PhonePlaceAlarm(name: "clinic", proximity: "arrive", chosen: chosen))
        XCTAssertEqual(used, chosen)

        let host = FakePhoneHost()
        let source = FakePhoneCalendarSource()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        host.changes = [
            ["id": "ch_place", "kind": "add_reminder",
             "fields": ["title": "Call", "location_alarm": ["name": "clinic", "proximity": "leave"]]],
            ["id": "ch_plain", "kind": "add_reminder", "fields": ["title": "Buy milk"]],
        ]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        // What a call holds from before the card showed a place.
        let before = engine.prompts
        for prompt in before { engine.showPlace(chosen, for: prompt.id) }
        // The host asks again while the card waits: the pick stays.
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.first { $0.id == "ch_place" }?.change.fields.placeAlarm?.chosen, chosen)
        for prompt in before { await engine.answer(prompt, approve: true) }
        let placed = try XCTUnwrap(source.appliedChanges.first { $0.id == "ch_place" })
        XCTAssertEqual(placed.fields.placeAlarm, PhonePlaceAlarm(name: "clinic", proximity: "leave", chosen: chosen))
        let plain = try XCTUnwrap(source.appliedChanges.first { $0.id == "ch_plain" })
        XCTAssertNil(plain.fields.placeAlarm, "A place never adds an alarm nobody asked for")
    }

    /// A new reminder whose place alarm isn't there after the save is taken
    /// back, so trying again can't leave two.
    func testPlaceAlarmMissingAfterSaveTakesTheNewReminderBack() async throws {
        struct StoreError: Error {}
        var removals = 0
        try await EventKitPhoneSource.confirmNewPlaceAlarm(isSaved: { true }, remove: { removals += 1 })
        XCTAssertEqual(removals, 0)

        let unreadable: () async throws -> Bool = { throw StoreError() }
        for isSaved in [{ false }, unreadable] {
            do {
                try await EventKitPhoneSource.confirmNewPlaceAlarm(isSaved: isSaved, remove: { removals += 1 })
                XCTFail("Expected locationAlarmNotSaved")
            } catch PhoneCalendarSourceError.locationAlarmNotSaved {}
        }
        XCTAssertEqual(removals, 2)

        do {
            try await EventKitPhoneSource.confirmNewPlaceAlarm(isSaved: { false }, remove: { throw StoreError() })
            XCTFail("Expected locationAlarmNotVerified")
        } catch PhoneCalendarSourceError.locationAlarmNotVerified {}
    }

    /// A place's name can match the wrong place, so no yes is taken before
    /// the card has shown it: not "add without asking", a Pulse card's Add
    /// or a spoken one.
    func testPlaceAlarmAlwaysWaitsForItsCard() async throws {
        let host = FakePhoneHost()
        let source = FakePhoneCalendarSource()
        let engine = makePhoneEngine(source: source)
        var preferences = phonePreferences()
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        let place: [String: Any] = ["title": "Call", "location_alarm": ["name": "clinic", "proximity": "arrive"]]
        host.changes = [
            ["id": "ch_auto", "kind": "add_reminder", "auto": true, "fields": place],
            ["id": "ch_pulse", "kind": "add_reminder", "fields": place],
            ["id": "ch_plain", "kind": "add_reminder", "auto": true, "fields": ["title": "Buy milk", "location_alarm": NSNull()]],
        ]
        await engine.approveFromCard("ch_pulse", kind: .addReminder, sharing: engine.sharingSession)
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(source.appliedChanges.map(\.id), ["ch_plain"], "A reminder without a place is added as before")
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_auto", "ch_pulse"])

        // The same Add with its card already up, and a yes said before a place shows.
        await engine.approveFromCard("ch_pulse", kind: .addReminder, sharing: engine.sharingSession)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        XCTAssertEqual(source.appliedChanges.map(\.id), ["ch_plain"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_auto", "ch_pulse"])

        let shown = PhoneResolvedPlace(name: "City Clinic", address: "1 High St", latitude: 51.5, longitude: -0.1)
        engine.showPlace(shown, for: "ch_auto")
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        XCTAssertEqual(source.appliedChanges.last?.fields.placeAlarm?.chosen, shown)
        // No is taken at any time.
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: false)
        XCTAssertTrue(engine.prompts.isEmpty)
    }

    /// Picking another place renames the alarm; the name's own match keeps the name asked for.
    func testAPickedPlaceNamesTheAlarm() throws {
        var alarm = PhonePlaceAlarm(name: "clinic", proximity: "arrive")
        XCTAssertEqual(alarm.title, "clinic")
        alarm.chosen = PhoneResolvedPlace(name: "City Clinic", address: "1 High St", latitude: 51.5, longitude: -0.1)
        XCTAssertEqual(alarm.title, "clinic")
        alarm.chosen = PhoneResolvedPlace(name: "Central Station", address: "2 Low St", latitude: 51.6, longitude: -0.1, isPicked: true)
        XCTAssertEqual(alarm.title, "Central Station")

        var change = try XCTUnwrap(PhoneChange(json: [
            "id": "c1", "kind": "add_reminder", "fields": ["title": "Call", "location_alarm": ["name": "clinic", "proximity": "arrive"]]
        ]))
        // Before its place shows, a call sends the user to the card.
        XCTAssertTrue(PhoneVoiceTools.note(for: PhoneChangePrompt(change: change)).contains("lets them pick another"))
        change.fields.placeAlarm = alarm
        XCTAssertFalse(PhoneVoiceTools.note(for: PhoneChangePrompt(change: change)).contains("lets them pick another"))
        let said = PhoneVoiceTools.describe(PhoneChangePrompt(change: change))
        XCTAssertEqual(said["place_alarm"] as? [String: String], ["name": "Central Station", "when": "arriving"], "Its address isn't said")
    }

    /// Before its card shows a place, a spoken no puts the reminder away and a yes does nothing.
    func testASpokenNoAnswersAReminderStillLookingUpItsPlace() {
        var waiting = SpokenApprovals.Waiting()
        waiting.phoneChanges = ["c1"]
        waiting.waitingForPlace = ["c1"]
        XCTAssertNil(SpokenApprovals.answer("yes", waiting: waiting))
        let no = SpokenApprovals.answer("no", waiting: waiting)
        XCTAssertEqual(no?.target, .phoneChange(id: "c1"))
        XCTAssertEqual(no?.approve, false)
        waiting.waitingForPlace = []
        XCTAssertEqual(SpokenApprovals.answer("yes", waiting: waiting)?.approve, true)
    }

    /// A yes that came before the place showed doesn't keep the no right after it from working.
    func testASpokenNoAfterAYesTooSoonPutsThePlaceReminderAway() {
        var waiting = SpokenApprovals.Waiting()
        waiting.phoneChanges = ["c1"]
        waiting.waitingForPlace = ["c1"]
        XCTAssertEqual(SpokenApprovals.heldForPlace("yes", waiting: waiting), ["c1"])
        XCTAssertEqual(SpokenApprovals.heldForPlace("what's the weather", waiting: waiting), [])

        // The next words: the place has shown meanwhile, and the change is stale.
        waiting.staleChanges = ["c1"]
        waiting.heldForPlace = ["c1"]
        waiting.waitingForPlace = []
        let no = SpokenApprovals.answer("no", waiting: waiting)
        XCTAssertEqual(no?.target, .phoneChange(id: "c1"))
        XCTAssertEqual(no?.approve, false)
        XCTAssertNil(SpokenApprovals.answer("yes", waiting: waiting), "a yes to a later question adds nothing")
        // After other words it's as stale as any change.
        waiting.heldForPlace = []
        XCTAssertNil(SpokenApprovals.answer("no", waiting: waiting))
    }

    /// The same two answers said to the app itself: the yes is kept for the
    /// no after it, though the yes made the change stale.
    func testANoSaidAfterAYesTooSoonDeclinesThroughTheApp() async throws {
        let host = FakePhoneHost()
        let source = FakePhoneCalendarSource()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        let state = AppState(defaults: makeScratchDefaults("PhoneSyncYesTooSoon"), loadSavedConnection: false)
        state.phoneSync = engine
        state.noteUserWordsSent()
        host.changes = [["id": "ch_place", "kind": "add_reminder",
                         "fields": ["title": "Call", "location_alarm": ["name": "clinic", "proximity": "arrive"]]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_place"])

        let early = await state.answerWaitingBySpeech("yes")
        XCTAssertFalse(early)
        XCTAssertTrue(state.spokenApprovalsWaiting().staleChanges.contains("ch_place"))
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_place"])
        engine.showPlace(PhoneResolvedPlace(name: "City Clinic", address: "1 High St", latitude: 51.5, longitude: -0.1), for: "ch_place")
        let declined = await state.answerWaitingBySpeech("no")
        XCTAssertTrue(declined)
        XCTAssertTrue(engine.prompts.isEmpty)
        XCTAssertTrue(source.appliedChanges.isEmpty)
    }

    func testPlaceSummarySaysTheNameOnce() {
        func summary(_ name: String?, _ address: String?) -> String {
            PhoneResolvedPlace(name: name, address: address, latitude: 0, longitude: 0).summary
        }
        XCTAssertEqual(summary("City Clinic", "1 High St, London"), "City Clinic · 1 High St, London")
        XCTAssertEqual(summary("1 High St", "1 High St, London"), "1 High St, London")
        XCTAssertEqual(summary("Home", nil), "Home")
        XCTAssertEqual(summary(nil, "London"), "London")
    }

    /// Apple Maps results are kept in WGS-84, as the saved places are.
    func testPlaceAlarmMapResultIsKeptInWGS84() {
        let beijing = CLLocationCoordinate2D(latitude: 39.9087, longitude: 116.3975)
        let place = PhoneResolvedPlace(item: MapsKit.item(at: MapDatum.toMap(beijing), name: "Square"))
        XCTAssertEqual(place.name, "Square")
        XCTAssertEqual(place.latitude, beijing.latitude, accuracy: 0.00001)
        XCTAssertEqual(place.longitude, beijing.longitude, accuracy: 0.00001)
    }

    func testReplacePlaceAlarmsAddWhenNoneExist() {
        let timeAlarm = EKAlarm(absoluteDate: Date())
        let placeAlarm = EKAlarm()
        placeAlarm.structuredLocation = EKStructuredLocation(title: "Office")
        placeAlarm.proximity = .enter

        let result = EventKitPhoneSource.replacePlaceAlarms(in: [timeAlarm], with: placeAlarm)
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result.contains { $0 === timeAlarm })
        XCTAssertTrue(result.contains { $0 === placeAlarm })
    }

    func testReplacePlaceAlarmsReplacesExistingKeepingTimeAlarm() {
        let timeAlarm = EKAlarm(absoluteDate: Date())
        let oldPlace = EKAlarm()
        oldPlace.structuredLocation = EKStructuredLocation(title: "Home")
        oldPlace.proximity = .enter
        let newPlace = EKAlarm()
        newPlace.structuredLocation = EKStructuredLocation(title: "Office")
        newPlace.proximity = .leave

        let result = EventKitPhoneSource.replacePlaceAlarms(in: [timeAlarm, oldPlace], with: newPlace)
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result.contains { $0 === timeAlarm })
        XCTAssertFalse(result.contains { $0 === oldPlace })
        XCTAssertTrue(result.contains { $0 === newPlace })
    }

    func testReplacePlaceAlarmsClearRemovesOnlyPlaceAlarms() {
        let timeAlarm = EKAlarm(absoluteDate: Date())
        let offsetAlarm = EKAlarm(relativeOffset: -600)
        let placeAlarm = EKAlarm()
        placeAlarm.structuredLocation = EKStructuredLocation(title: "Home")
        placeAlarm.proximity = .enter

        let result = EventKitPhoneSource.replacePlaceAlarms(in: [timeAlarm, offsetAlarm, placeAlarm], with: nil)
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result.contains { $0 === timeAlarm })
        XCTAssertTrue(result.contains { $0 === offsetAlarm })
        XCTAssertFalse(result.contains { $0 === placeAlarm })
    }

    func testPhoneChangeFieldsPlaceAlarmParsing() throws {
        // Key absent → mentionsPlaceAlarm = false, placeAlarm = nil.
        let absent = PhoneChangeFields(json: [:])
        XCTAssertFalse(absent.mentionsPlaceAlarm)
        XCTAssertNil(absent.placeAlarm)

        // Key present as null (NSNull) → mentionsPlaceAlarm = true, placeAlarm = nil.
        let nulled = PhoneChangeFields(json: ["location_alarm": NSNull()])
        XCTAssertTrue(nulled.mentionsPlaceAlarm)
        XCTAssertNil(nulled.placeAlarm)

        // Neither null nor a place: nothing is taken away.
        for unusable in [[String: Any](), ["name": ""], "clinic"] as [Any] {
            let fields = PhoneChangeFields(json: ["location_alarm": unusable])
            XCTAssertFalse(fields.mentionsPlaceAlarm)
            XCTAssertNil(fields.placeAlarm)
        }

        // Key present with value → both set.
        let present = PhoneChangeFields(json: ["location_alarm": ["name": "house", "proximity": "arrive"]])
        XCTAssertTrue(present.mentionsPlaceAlarm)
        XCTAssertEqual(present.placeAlarm?.name, "house")
        XCTAssertEqual(present.placeAlarm?.proximity, "arrive")

        // Missing proximity → defaults to "arrive".
        let noProx = PhoneChangeFields(json: ["location_alarm": ["name": "office"]])
        XCTAssertEqual(noProx.placeAlarm?.proximity, "arrive")

        // "leave" proximity is kept.
        let leaving = PhoneChangeFields(json: ["location_alarm": ["name": "gym", "proximity": "leave"]])
        XCTAssertEqual(leaving.placeAlarm?.proximity, "leave")

        // A street address as long as the host allows is looked up whole.
        let address = String(repeating: "a", count: 100)
        let long = PhoneChangeFields(json: ["location_alarm": ["name": address, "proximity": "arrive"]])
        XCTAssertEqual(long.placeAlarm?.name, address)
    }

    func testPhoneChangeWordingDetailIncludesPlaceText() throws {
        // The assertions read English, whatever language the tests run in.
        let defaults = UserDefaults.standard
        let previousLanguage = defaults.string(forKey: AppLanguageStore.defaultsKey)
        defaults.set(AppLanguage.source.rawValue, forKey: AppLanguageStore.defaultsKey)
        defer {
            if let previousLanguage {
                defaults.set(previousLanguage, forKey: AppLanguageStore.defaultsKey)
            } else {
                defaults.removeObject(forKey: AppLanguageStore.defaultsKey)
            }
        }

        let addJSON: [String: Any] = [
            "id": "c1", "kind": "add_reminder",
            "fields": ["title": "Call dentist", "location_alarm": ["name": "clinic", "proximity": "arrive"]]
        ]
        let addChange = try XCTUnwrap(PhoneChange(json: addJSON))
        let detail = PhoneChangeWording.detail(addChange)
        XCTAssertEqual(detail, "Call dentist · arriving at clinic")

        let leaveJSON: [String: Any] = [
            "id": "c2", "kind": "add_reminder",
            "fields": ["title": "Pack bags", "location_alarm": ["name": "hotel", "proximity": "leave"]]
        ]
        let leaveChange = try XCTUnwrap(PhoneChange(json: leaveJSON))
        let leaveDetail = PhoneChangeWording.detail(leaveChange)
        XCTAssertEqual(leaveDetail, "Pack bags · leaving hotel")

        // No place alarm → no place text in detail.
        let noPlaceJSON: [String: Any] = [
            "id": "c3", "kind": "add_reminder",
            "fields": ["title": "Buy milk"]
        ]
        let noPlaceChange = try XCTUnwrap(PhoneChange(json: noPlaceJSON))
        XCTAssertEqual(PhoneChangeWording.detail(noPlaceChange), "Buy milk")

        // The host sends a new reminder without one as null: nothing is removed.
        let nullAdd = try XCTUnwrap(PhoneChange(json: [
            "id": "c4", "kind": "add_reminder", "fields": ["title": "Buy milk", "location_alarm": NSNull()]
        ]))
        XCTAssertEqual(PhoneChangeWording.detail(nullAdd), "Buy milk")

        // An update that only clears the place alarm says so.
        let clear = try XCTUnwrap(PhoneChange(json: [
            "id": "c5", "kind": "update_reminder", "target": ["reminder_id": "r_1"],
            "fields": ["location_alarm": NSNull()]
        ]))
        XCTAssertEqual(PhoneChangeWording.detail(clear), "removes the place alarm")

        // One that doesn't mention it says nothing about it.
        let untouched = try XCTUnwrap(PhoneChange(json: [
            "id": "c6", "kind": "update_reminder", "target": ["reminder_id": "r_1"], "fields": ["title": "Buy oat milk"]
        ]))
        XCTAssertEqual(PhoneChangeWording.detail(untouched), "Buy oat milk")
    }

    /// A call's model hears the place alarm before it asks for a yes.
    func testPhoneVoiceDescribesPlaceAlarms() throws {
        func described(_ kind: String, _ fields: [String: Any]) throws -> [String: Any] {
            let change = try XCTUnwrap(PhoneChange(json: [
                "id": "c1", "kind": kind, "target": ["reminder_id": "r_1"], "fields": fields
            ]))
            return PhoneVoiceTools.describe(PhoneChangePrompt(change: change))
        }
        let arriving = try described("update_reminder", ["location_alarm": ["name": "clinic", "proximity": "arrive"]])
        XCTAssertEqual(arriving["place_alarm"] as? [String: String], ["name": "clinic", "when": "arriving"])
        let leaving = try described("add_reminder", ["title": "Pack", "location_alarm": ["name": "hotel", "proximity": "leave"]])
        XCTAssertEqual(leaving["place_alarm"] as? [String: String], ["name": "hotel", "when": "leaving"])

        // Null on an update removes it; on an add, or left out, it says nothing.
        let cleared = try described("update_reminder", ["location_alarm": NSNull()])
        XCTAssertEqual(cleared["place_alarm"] as? String, "removed")
        XCTAssertNil(try described("add_reminder", ["title": "Buy milk", "location_alarm": NSNull()])["place_alarm"])
        XCTAssertNil(try described("update_reminder", ["title": "Buy oat milk"])["place_alarm"])
    }

    func testPhoneReminderTimedDueReadsOnlyATime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        XCTAssertNil(EventKitPhoneSource.timedDue(nil, calendar: calendar))
        XCTAssertNil(EventKitPhoneSource.timedDue(DateComponents(year: 2026, month: 10, day: 20), calendar: calendar))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let parts = DateComponents(timeZone: tokyo, year: 2026, month: 10, day: 20, hour: 9, minute: 30)
        var expected = Calendar(identifier: .gregorian)
        expected.timeZone = tokyo
        XCTAssertEqual(EventKitPhoneSource.timedDue(parts, calendar: calendar), expected.date(from: parts))
    }

    func testPhoneVoiceCallsSetAlarmsAndTimers() async throws {
        let alarms = FakePhoneAlarmSource()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), alarms: alarms)
        var preferences = phonePreferences()
        preferences.alarms = true
        engine.savePreferences(preferences)
        XCTAssertFalse(PhoneVoiceTools.tools(for: preferences, access: .full, remindersAuthorized: true).map(\.name)
            .contains(PhoneVoiceTools.alarmTool), "Not without AlarmKit access")
        let tool = try XCTUnwrap(PhoneVoiceTools.tools(for: preferences, access: .full, remindersAuthorized: true,
                                                       alarmsAuthorized: true).last)
        XCTAssertEqual(tool.name, PhoneVoiceTools.alarmTool)
        let answer: (PhoneChangePrompt, Bool) async -> Void = { _, _ in }

        let timer = await PhoneVoiceTools.run(tool, arguments: ["kind": "timer", "minutes": 10, "label": "Pasta"],
                                              engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(timer["result"], timer["error"] ?? "")
        XCTAssertEqual(alarms.applied.last?.fields.seconds, 600)
        let alarm = await PhoneVoiceTools.run(tool, arguments: ["kind": "alarm", "time": "6:45", "days": ["sun", " Sat ", "sun"]],
                                              engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(alarm["result"], alarm["error"] ?? "")
        XCTAssertEqual(alarms.applied.last?.fields.time, PhoneClockTime(hour: 6, minute: 45))
        XCTAssertEqual(alarms.applied.last?.fields.repeats, ["sat", "sun"])
        let bad = await PhoneVoiceTools.run(tool, arguments: ["kind": "timer", "minutes": 0], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(bad["error"])
        // Past what an Int holds: refused as out of range, not trapped on.
        let short = await PhoneVoiceTools.run(tool, arguments: ["kind": "timer", "minutes": 0.01], engine: engine, confirmed: { _, _ in true }, answer: answer)
        let huge = await PhoneVoiceTools.run(tool, arguments: ["kind": "timer", "minutes": 1e30], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(huge["error"])
        XCTAssertEqual(huge["error"], short["error"], "The same range error as a too-short timer")
        let both = await PhoneVoiceTools.run(tool, arguments: ["kind": "alarm", "time": "07:00", "date": "2030-01-05",
                                                           "days": ["mon"]], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(both["error"], "A date and days together is asked about, not half-dropped")
        let funday = await PhoneVoiceTools.run(tool, arguments: ["kind": "alarm", "time": "07:00", "days": ["funday"]],
                                               engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(funday["error"], "Not turned into a one-off")
        let dateTime = await PhoneVoiceTools.run(tool, arguments: ["kind": "alarm", "time": "07:00", "date": "2030-01-05T10:00"],
                                                 engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(dateTime["error"], "Not turned into a daily alarm")
        XCTAssertEqual(alarms.applied.count, 2)
    }

    func testPhoneVoiceCallsChangeAndCompleteOnThePhone() async throws {
        let source = FakePhoneCalendarSource()
        let engine = makePhoneEngine(source: source)
        engine.savePreferences(phonePreferences())
        let answer: (PhoneChangePrompt, Bool) async -> Void = { _, _ in }
        let tool = try XCTUnwrap(PhoneVoiceTools.tools(for: phonePreferences(), access: .full, remindersAuthorized: true)
            .first { $0.name == PhoneVoiceTools.updateTool })
        XCTAssertTrue(tool.description.contains("not Hermes"), "A change never goes to Hermes as a job")
        let properties = try XCTUnwrap(tool.parameters["properties"] as? [String: Any])
        XCTAssertNotNil(properties["due"])
        XCTAssertNotNil(properties["completed"])

        // Moving a reminder: an update, by its id.
        let moved = await PhoneVoiceTools.run(tool, arguments: ["kind": "reminder", "id": "r_milk", "due": "2026-10-16T17:00"],
                                              engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(moved["result"], moved["error"] ?? "")
        let update = try XCTUnwrap(source.appliedChanges.last)
        XCTAssertEqual(update.kind, .updateReminder)
        XCTAssertEqual(update.reminderID, "r_milk")
        XCTAssertNotNil(update.fields.due)
        XCTAssertEqual(update.fields.dueAllDay, false)

        // Marking it done alone is a completion.
        let done = await PhoneVoiceTools.run(tool, arguments: ["kind": "reminder", "id": "r_milk", "completed": true],
                                             engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(done["result"], done["error"] ?? "")
        XCTAssertEqual(source.appliedChanges.last?.kind, .completeReminder)
        XCTAssertEqual(source.appliedChanges.last?.fields.completed, true)

        // An event moved for this one of a series, keeping the rest.
        let event = await PhoneVoiceTools.run(tool, arguments: ["kind": "event", "id": "e_dentist", "start": "2026-10-16T16:00",
                                                                "title": "Dentist (moved)"],
                                              engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(event["result"], event["error"] ?? "")
        let eventChange = try XCTUnwrap(source.appliedChanges.last)
        XCTAssertEqual(eventChange.kind, .updateEvent)
        XCTAssertEqual(eventChange.eventID, "e_dentist")
        XCTAssertEqual(eventChange.span, "this")
        XCTAssertEqual(eventChange.fields.title, "Dentist (moved)")
        XCTAssertNil(eventChange.fields.end, "Moving the start keeps its length")

        let count = source.appliedChanges.count
        let nothing = await PhoneVoiceTools.run(tool, arguments: ["kind": "event", "id": "e_dentist"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(nothing["error"], "Nothing to change")
        let both = await PhoneVoiceTools.run(tool, arguments: ["kind": "reminder", "id": "r_milk", "completed": true, "title": "Oat milk"],
                                             engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(both["error"], "Done and renamed at once is asked about")
        let badTime = await PhoneVoiceTools.run(tool, arguments: ["kind": "event", "id": "e_dentist", "start": "Friday"],
                                                engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(badTime["error"])
        // Only on the user's own yes.
        let unconfirmed = await PhoneVoiceTools.run(tool, arguments: ["kind": "reminder", "id": "r_milk", "title": "Oat milk"],
                                                    engine: engine, confirmed: { _, _ in false }, answer: answer)
        XCTAssertNotNil(unconfirmed["error"])
        // Not in a calendar the user left out since the id was read.
        source.itemCalendars["e_hidden"] = "ek_work"
        var leftOut = phonePreferences()
        leftOut.hiddenCalendars = ["ek_work"]
        engine.savePreferences(leftOut)
        let hidden = await PhoneVoiceTools.run(tool, arguments: ["kind": "event", "id": "e_hidden", "title": "Moved"],
                                               engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(hidden["error"])
        XCTAssertEqual(source.appliedChanges.count, count, "None of those reached the phone's calendar")
        // Add-only events are never read: nothing to change them by.
        var eventsOnly = phonePreferences()
        eventsOnly.reminders = false
        XCTAssertFalse(PhoneVoiceTools.tools(for: eventsOnly, access: .writeOnly, remindersAuthorized: true).map(\.name)
            .contains(PhoneVoiceTools.updateTool))
    }

    func testPhoneVoiceCallsListAndCancelAlarms() async throws {
        let alarms = FakePhoneAlarmSource()
        alarms.list = [["id": "alarm_wake", "kind": "alarm", "label": "Wake up"]]
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), alarms: alarms)
        var preferences = phonePreferences()
        preferences.alarms = true
        engine.savePreferences(preferences)
        let tool = try XCTUnwrap(PhoneVoiceTools.tools(for: preferences, access: .full, remindersAuthorized: true,
                                                       alarmsAuthorized: true).last)
        XCTAssertTrue(tool.description.contains("not Hermes"))
        let answer: (PhoneChangePrompt, Bool) async -> Void = { _, _ in }

        let listed = await PhoneVoiceTools.run(tool, arguments: ["kind": "list"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertTrue(listed["result"]?.contains("alarm_wake") == true, listed["error"] ?? "")
        let unconfirmed = await PhoneVoiceTools.run(tool, arguments: ["kind": "cancel", "id": "alarm_wake"], engine: engine,
                                                    confirmed: { _, _ in false }, answer: answer)
        XCTAssertNotNil(unconfirmed["error"])
        XCTAssertEqual(alarms.cancelled, [], "Not without the user's yes")
        let noID = await PhoneVoiceTools.run(tool, arguments: ["kind": "cancel"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(noID["error"])
        let cancelled = await PhoneVoiceTools.run(tool, arguments: ["kind": "cancel", "id": "alarm_wake"], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertNotNil(cancelled["result"], cancelled["error"] ?? "")
        XCTAssertEqual(alarms.cancelled, ["alarm_wake"])
        // A timer set in the call answers with its id, to cancel it by.
        let timer = await PhoneVoiceTools.run(tool, arguments: ["kind": "timer", "minutes": 5], engine: engine, confirmed: { _, _ in true }, answer: answer)
        XCTAssertTrue(timer["result"]?.contains("alarm_1") == true, timer["error"] ?? "")
    }

    func testClassicVoiceAnswersTheOneCardWaiting() throws {
        let words = SpokenApprovals.Waiting(phoneChanges: ["ch_1"])
        XCTAssertEqual(SpokenApprovals.answer("Yes", waiting: words)?.target, .phoneChange(id: "ch_1"))
        XCTAssertEqual(SpokenApprovals.answer("Yes, change it.", waiting: words)?.approve, true)
        XCTAssertEqual(SpokenApprovals.answer("No", waiting: words)?.approve, false)
        XCTAssertEqual(SpokenApprovals.answer("No thanks", waiting: words)?.approve, false)
        XCTAssertNil(SpokenApprovals.answer("No, make it five instead", waiting: words), "A change is Hermes' to make")
        XCTAssertNil(SpokenApprovals.answer("What's on my calendar tomorrow?", waiting: words))
        XCTAssertNil(SpokenApprovals.answer("yes?", waiting: words), "Never a question")
        XCTAssertEqual(SpokenApprovals.answer("Cancel", waiting: words)?.approve, false, "Cancel declines a change")
        XCTAssertEqual(SpokenApprovals.answer("Cancel it", waiting: words)?.approve, false)
        XCTAssertEqual(SpokenApprovals.answer("Never mind", waiting: words)?.approve, false)
        let alarm = SpokenApprovals.Waiting(phoneChanges: ["ch_2"], cancellingAlarms: ["ch_2"])
        XCTAssertEqual(SpokenApprovals.answer("Cancel it", waiting: alarm)?.approve, true, "Cancelling an alarm: cancel it is the yes")

        let approval = SpokenApprovals.Waiting(chatApprovals: ["m_1"])
        XCTAssertEqual(SpokenApprovals.answer("go ahead", waiting: approval)?.target, .chatApproval(messageID: "m_1"))
        XCTAssertEqual(SpokenApprovals.answer("go ahead", waiting: approval)?.approve, true)
        XCTAssertNil(SpokenApprovals.answer("go to the store", waiting: approval))

        let confirm = PresentedConfirm(id: "p_1", title: "Send the email", preview: "Hi Sam", actionLabel: "Send",
                                       spokenYes: ["send it"], sessionID: nil, expiresAt: nil, maps: nil)
        let presented = SpokenApprovals.Waiting(presented: [confirm])
        XCTAssertEqual(SpokenApprovals.answer("send it", waiting: presented)?.target, .presented(id: "p_1"))
        XCTAssertEqual(SpokenApprovals.answer("no", waiting: presented)?.approve, false)
        XCTAssertEqual(SpokenApprovals.answer("don't send it", waiting: presented)?.approve, false, "A no-led phrase never confirms")
        // A Link's ask with an answer takes "share it"; their question waits for the panel: it counts as
        // waiting, but no yes or no answers it.
        let linkShare = PresentedConfirm(id: "p_2", title: "Free on 2026-11-22?", preview: "Busy 10:00-11:00.",
                                         actionLabel: "Share", spokenYes: ["share it"],
                                         link: PresentedLink(id: "l", name: "Laifu", share: true))
        let linkQuestion = PresentedConfirm(id: "p_3", title: "Laifu's Hermes asks", preview: "Tent?", actionLabel: "Share",
                                            link: PresentedLink(id: "l", name: "Laifu", share: false))
        let shared = SpokenApprovals.Waiting(presented: [linkShare])
        XCTAssertEqual(SpokenApprovals.answer("share it", waiting: shared)?.approve, true)
        XCTAssertEqual(SpokenApprovals.answer("yes, share it", waiting: shared)?.approve, true)
        XCTAssertNil(SpokenApprovals.answer("yes", waiting: shared), "a bare yes may mean something else")
        XCTAssertEqual(SpokenApprovals.answer("no", waiting: shared)?.approve, false)
        let question = SpokenApprovals.Waiting(presented: [linkQuestion])
        XCTAssertEqual(question.count, 1)
        XCTAssertNil(SpokenApprovals.answer("no", waiting: question))
        XCTAssertNil(SpokenApprovals.answer("yes", waiting: question))

        // A change already waiting when the user last spoke or typed wasn't
        // asked for in the reply this yes answers: it answers nothing, so a
        // yes to something else can't delete.
        let stale = SpokenApprovals.Waiting(phoneChanges: ["ch_old"], staleChanges: ["ch_old"])
        XCTAssertNil(SpokenApprovals.answer("Yes", waiting: stale))
        XCTAssertNil(SpokenApprovals.answer("Yes, delete it.", waiting: stale))
        XCTAssertNil(SpokenApprovals.answer("No", waiting: stale))
        // One asked for since still counts: a yes with a stale one waiting
        // too is ambiguous.
        let both = SpokenApprovals.Waiting(phoneChanges: ["ch_new", "ch_old"], staleChanges: ["ch_old"])
        XCTAssertNil(SpokenApprovals.answer("Yes", waiting: both))
        let fresh = SpokenApprovals.Waiting(phoneChanges: ["ch_new"], staleChanges: ["ch_old"])
        XCTAssertEqual(SpokenApprovals.answer("Yes", waiting: fresh)?.target, .phoneChange(id: "ch_new"))

        // A photo or a shortcut run (issue 2253) is answered only on its
        // card: Classic voice counts it as stale, so a yes leaves it waiting.
        XCTAssertTrue(SpokenApprovals.answeredOnlyOnCard(.sendPhoto))
        XCTAssertTrue(SpokenApprovals.answeredOnlyOnCard(.runShortcut))
        XCTAssertFalse(SpokenApprovals.answeredOnlyOnCard(.addEvent))
        XCTAssertFalse(SpokenApprovals.answeredOnlyOnCard(.deleteContact))

        // Nothing waiting, or more than one: a yes answers nothing.
        XCTAssertNil(SpokenApprovals.answer("Yes", waiting: SpokenApprovals.Waiting()))
        XCTAssertNil(SpokenApprovals.answer("Yes", waiting: SpokenApprovals.Waiting(phoneChanges: ["ch_1"], chatApprovals: ["m_1"])))
        XCTAssertNil(SpokenApprovals.answer("Yes", waiting: SpokenApprovals.Waiting(phoneChanges: ["ch_1", "ch_2"])))
    }

    func testPhonePhotosShareDescriptionsAndSendOnlyFromTheCard() async throws {
        let photos = FakePhonePhotoSource()
        photos.entries = [
            ["id": "ph_0000000000000001", "taken": "2026-10-12T15:00:00Z", "labels": ["beach", "dog"], "place": "Brighton"],
        ]
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: FakePhoneCalendarSource(), photos: photos)
        var preferences = phonePreferences()
        preferences.photos = true
        engine.savePreferences(preferences)

        // The descriptions go, never a picture.
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["photos"] as? Bool, true)
        let section = try XCTUnwrap(host.batches.last?["photos"] as? [String: Any])
        XCTAssertEqual((section["upsert"] as? [[String: Any]])?.first?["id"] as? String, "ph_0000000000000001")
        XCTAssertNil(host.batches.last?["photo_files"])
        XCTAssertEqual(photos.described, 1)
        let sent = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertNil(host.batches.dropFirst(sent).first { $0["photos"] != nil }, "Unchanged descriptions don't go again")

        // Asked: always a card, even with Add without asking; never a spoken yes.
        preferences.autoAdd = true
        engine.savePreferences(preferences)
        host.changes = [["id": "ch_photo", "kind": "send_photo", "auto": true, "target": ["photo_id": "ph_0000000000000001"],
                         "fields": ["taken": "2026-10-12T15:00:00Z", "place": "Brighton"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_photo"])
        XCTAssertEqual(PhoneChangeWording.headline(engine.prompts[0].change), "Hermes wants to see a photo")

        // Neither a voice call nor a Pulse card sends it, before or after it arrives; a call can dismiss one.
        let changesTool = try XCTUnwrap(PhoneVoiceTools.tools(for: preferences, access: .full, remindersAuthorized: true)
            .first { $0.name == PhoneVoiceTools.changesTool })
        let voiceAnswer: (PhoneChangePrompt, Bool) async -> Void = { prompt, approve in await engine.answer(prompt, approve: approve) }
        let spoken = await PhoneVoiceTools.run(changesTool, arguments: ["action": "approve", "id": "ch_photo"], engine: engine,
                                               confirmed: { _, _ in true }, lastUserTurn: { (UUID(), "yes") }, answer: voiceAnswer)
        XCTAssertNotNil(spoken["error"])
        await engine.approveFromCard("ch_photo", kind: .sendPhoto, sharing: engine.sharingSession)
        await engine.approveFromCard("ch_early", kind: .addEvent, sharing: engine.sharingSession)
        host.changes.append(["id": "ch_early", "kind": "send_photo", "auto": false, "target": ["photo_id": "ph_0000000000000001"]])
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(Set(engine.prompts.map(\.id)), ["ch_photo", "ch_early"])
        XCTAssertNil(host.batches.first { $0["photo_files"] != nil })
        let dismissed = await PhoneVoiceTools.run(changesTool, arguments: ["action": "dismiss", "id": "ch_early"], engine: engine,
                                                  confirmed: { _, _ in true }, answer: voiceAnswer)
        XCTAssertNil(dismissed["error"])
        XCTAssertEqual(engine.prompts.map(\.id), ["ch_photo"])
        host.changes = [host.changes[0]]

        // Yes: the picture goes in an upload of its own, and Hermes hears it went.
        photos.jpegs["ph_0000000000000001"] = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        await engine.answer(engine.prompts[0], approve: true)
        XCTAssertTrue(engine.prompts.isEmpty)
        host.changes = []
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let file = try XCTUnwrap(host.batches.compactMap { $0["photo_files"] as? [[String: Any]] }.first?.first)
        XCTAssertEqual(file["change_id"] as? String, "ch_photo")
        XCTAssertEqual(file["data"] as? String, Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]).base64EncodedString())
        XCTAssertEqual(host.reported.first { $0["id"] as? String == "ch_photo" }?["outcome"] as? String, "applied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: PhoneSyncEngine.photoUploadURL("ch_photo").path))

        // Gone from the library: Hermes hears why, and nothing goes.
        host.changes = [["id": "ch_gone", "kind": "send_photo", "auto": false, "target": ["photo_id": "ph_ffffffffffffffff"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        await engine.answer(try XCTUnwrap(engine.prompts.first), approve: true)
        XCTAssertEqual(engine.state.answered["ch_gone"]?.outcome, .failed)

        // Turned off while a pass runs: nothing more is described or sent, and the host hears it's off.
        photos.entries.append(["id": "ph_0000000000000002", "taken": "2026-10-13T09:00:00Z", "labels": ["cat"]])
        photos.whileDescribing = { [unowned engine, unowned photos] in
            var off = engine.preferences
            off.photos = false
            engine.savePreferences(off)
            photos.forget()
        }
        let beforeOff = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        photos.whileDescribing = nil
        let midPass = host.batches.dropFirst(beforeOff)
        XCTAssertNil(midPass.first { $0["photos"] != nil })
        XCTAssertEqual((midPass.last?["sharing"] as? [String: Any])?["photos"] as? Bool, false)
        XCTAssertEqual(photos.described, 0, "Nothing more is described once Photos is off")

        // Turned off: asked photos are refused, the descriptions stop and are forgotten.
        preferences.photos = false
        engine.savePreferences(preferences)
        host.changes = [["id": "ch_off", "kind": "send_photo", "auto": false, "target": ["photo_id": "ph_0000000000000001"]]]
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(engine.prompts.isEmpty)
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["photos"] as? Bool, false)
        let forgetsBeforeTurnOff = photos.forgets
        _ = await engine.turnOff(deleteFromHost: nil)
        XCTAssertGreaterThan(photos.forgets, forgetsBeforeTurnOff, "Turning sharing off forgets the descriptions")

        // A photo request names its photo.
        XCTAssertEqual(PhoneChange(json: ["id": "ch_x", "kind": "send_photo", "target": ["photo_id": "ph_1"]])?.kind, .sendPhoto)
        XCTAssertNil(PhoneChange(json: ["id": "ch_y", "kind": "send_photo"]))
    }

    func testPhotoAccessTakenAwayBetweenPartsSendsTheRestWithoutPhotos() async throws {
        // Events with long notes fill more than one part; the photo goes in the last.
        let source = FakePhoneCalendarSource()
        source.events = longPhoneEvents()
        let photos = FakePhonePhotoSource()
        photos.entries = [["id": "ph_0000000000000001", "taken": "2026-10-12T15:00:00Z", "labels": ["beach"]]]
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source, photos: photos)
        var preferences = phonePreferences()
        preferences.photos = true
        engine.savePreferences(preferences)

        // Access is taken away in Settings once the first part is in.
        _ = await engine.sync(deadline: .distantFuture) { [unowned photos] path, method, body in
            let answer = try await host.handle(path: path, method: method, body: body)
            if host.batches.count == 1 { photos.granted = .denied }
            return answer
        }
        let parts = host.batches
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertEqual((parts.first?["sharing"] as? [String: Any])?["photos"] as? Bool, true)
        for part in parts.dropFirst() {
            XCTAssertNil(part["photos"], "What's left goes without descriptions")
            XCTAssertEqual((part["sharing"] as? [String: Any])?["photos"] as? Bool, false)
        }
        XCTAssertNil(engine.state.photoHashes, "The next pass sends descriptions again once access is back")
    }

    /// Issue 2254: access given back while a pass that began without it
    /// reads the calendar. Its upload says Photos is on with the
    /// descriptions it carries, and what it sent is what's recorded.
    func testPhotoAccessGivenBackMidPassSaysPhotosIsOnWithItsDescriptions() async throws {
        let source = FakePhoneCalendarSource()
        let photos = FakePhonePhotoSource()
        photos.entries = [["id": "ph_0000000000000001", "taken": "2026-10-12T15:00:00Z", "labels": ["beach"]]]
        photos.granted = .denied
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source, photos: photos)
        var preferences = phonePreferences()
        preferences.photos = true
        engine.savePreferences(preferences)

        source.whileReadingEvents = { [unowned photos] in photos.granted = .full }
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        source.whileReadingEvents = nil
        let carrying = host.batches.filter { $0["photos"] != nil }
        XCTAssertFalse(carrying.isEmpty, "Access came back before the photos were read: they go")
        for part in host.batches {
            XCTAssertEqual((part["sharing"] as? [String: Any])?["photos"] as? Bool, true,
                           "No part says Photos is off while the pass sends descriptions")
        }
        XCTAssertNotNil(engine.state.photoHashes)
    }

    func testAPhotosOffPartTheHostTookThenARefusedPartSendsDescriptionsAgain() async throws {
        let source = FakePhoneCalendarSource()
        let photos = FakePhonePhotoSource()
        photos.entries = [["id": "ph_0000000000000001", "taken": "2026-10-12T15:00:00Z", "labels": ["beach"]]]
        let host = FakePhoneHost()
        let engine = makePhoneEngine(source: source, photos: photos)
        var preferences = phonePreferences()
        preferences.photos = true
        engine.savePreferences(preferences)
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        XCTAssertNotNil(engine.state.photoHashes)

        // Three parts: access goes after the first, the host takes the
        // second (Photos off, so it drops the descriptions) and refuses the third.
        source.events = longPhoneEvents()
        let before = host.batches.count
        host.failIngest = 3
        let failed = await engine.sync(deadline: .distantFuture) { [unowned photos] path, method, body in
            let answer = try await host.handle(path: path, method: method, body: body)
            if host.batches.count == before + 1 { photos.granted = .denied }
            return answer
        }
        XCTAssertNotEqual(failed, .synced)
        XCTAssertEqual(host.batches.count, before + 2)
        XCTAssertNil(engine.state.photoHashes, "The host dropped the descriptions, so the phone forgets it sent them")

        // Access back: the descriptions go again.
        host.failIngest = nil
        photos.granted = .full
        let retried = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let upserts = host.batches.dropFirst(retried).compactMap { ($0["photos"] as? [String: Any])?["upsert"] as? [[String: Any]] }
        XCTAssertEqual(upserts.flatMap { $0 }.compactMap { $0["id"] as? String }, ["ph_0000000000000001"])
        XCTAssertEqual((host.batches.dropFirst(retried).first { $0["photos"] != nil }?["photos"] as? [String: Any])?["full"] as? Bool,
                       true, "Nothing recorded as sent: the host's photos are replaced whole")

        // The host takes the Photos-off part but its answer is lost: the
        // descriptions still go again once access is back.
        photos.granted = .denied
        let lostAt = host.batches.count
        _ = await engine.sync(deadline: .distantFuture) { path, method, body in
            let answer = try await host.handle(path: path, method: method, body: body)
            if host.batches.count == lostAt + 1 { throw URLError(.networkConnectionLost) }
            return answer
        }
        XCTAssertEqual((host.batches.last?["sharing"] as? [String: Any])?["photos"] as? Bool, false)
        XCTAssertNil(engine.state.photoHashes)
        photos.granted = .full
        let again = host.batches.count
        _ = await engine.sync(deadline: .distantFuture, request: host.handle)
        let resent = host.batches.dropFirst(again).compactMap { ($0["photos"] as? [String: Any])?["upsert"] as? [[String: Any]] }
        XCTAssertEqual(resent.flatMap { $0 }.compactMap { $0["id"] as? String }, ["ph_0000000000000001"])
    }

    // MARK: Helpers

    private func makePhoneEngine(source: FakePhoneCalendarSource,
                                 alarms: PhoneAlarmSource = FakePhoneAlarmSource(),
                                 contacts: PhoneContactsSource = FakePhoneContactsSource(),
                                 shortcuts: PhoneShortcutRunning? = nil,
                                 photos: PhonePhotoSource? = nil,
                                 folder given: URL? = nil, defaults givenDefaults: UserDefaults? = nil,
                                 keys box: PhoneKeyBox = PhoneKeyBox(),
                                 now: @escaping () -> Date = { Date(timeIntervalSince1970: 1_760_400_000) },
                                 focusReader: (@MainActor () async -> PhoneFocusSnapshot?)? = nil) -> PhoneSyncEngine {
        let folder = given ?? FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let defaults = givenDefaults ?? UserDefaults(suiteName: "phone-sync-\(UUID().uuidString)")!
        PhoneFocusSnapshot(active: true, label: "Work", holdCalls: true, at: Date(timeIntervalSince1970: 1_760_000_000))
            .save(to: defaults)
        let keys = PhoneSyncKeyStore(load: { box.key }, save: { box.key = $0 }, clear: { box.key = nil })
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return PhoneSyncEngine(calendarSource: source, statusSource: FakePhoneStatusSource(), alarmSource: alarms,
                               contactsSource: contacts, shortcutRunner: shortcuts ?? FakePhoneShortcutRunner(),
                               photoSource: photos ?? FakePhonePhotoSource(), store: PhoneSyncStateStore(url: folder.appendingPathComponent("state.json")),
                               keys: keys, defaults: defaults, calendar: calendar, now: now,
                               focusReader: focusReader)
    }

    private func phonePreferences() -> PhoneSyncPreferences {
        var preferences = PhoneSyncPreferences(calendar: .full, reminders: true, status: true, focus: true)
        preferences.destination = PhoneSyncDestination(dashboardID: UUID(), profile: "default", host: "hermes.local")
        return preferences
    }

    /// As many events as a pass reads, each with the longest notes: about
    /// three parts' worth of bytes.
    private func longPhoneEvents() -> [[String: Any]] {
        let notes = String(repeating: "n", count: PhoneSyncLimits.notesChars)
        return (0..<PhoneSyncLimits.maxEvents).map { index in
            var event = phoneEvent("e_\(index)", "Meeting \(index)")
            event["notes"] = notes
            return event
        }
    }

    private func phoneEvent(_ id: String, _ title: String) -> [String: Any] {
        ["id": id, "calendar_id": "c_1", "title": title, "start": "2026-10-15T09:00:00Z", "end": "2026-10-15T10:00:00Z",
         "all_day": false]
    }

    @MainActor
    func testCalendarChangedPhoneSyncDebounceCoalescesBursts() async throws {
        let suite = "PhoneSyncDebounceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)

        appState.scheduleCalendarChangedPhoneSync(delay: .seconds(5))
        let firstTask = try XCTUnwrap(appState.phoneCalendarDebounceTask)

        appState.scheduleCalendarChangedPhoneSync(delay: .seconds(5))
        let secondTask = try XCTUnwrap(appState.phoneCalendarDebounceTask)

        XCTAssertTrue(firstTask.isCancelled, "a burst notification must cancel the previous pending debounce task")
        XCTAssertFalse(secondTask.isCancelled)
        secondTask.cancel()
    }
}

@MainActor
private final class FakePhoneShortcutRunner: PhoneShortcutRunning {
    var onScreen = true
    var results: [String: String] = [:]
    var failure: PhoneShortcutError?
    /// What happens while the shortcut runs, before it answers.
    var whileRunning: (@MainActor () async -> Void)?
    private(set) var runs: [(name: String, input: String?)] = []

    var canRun: Bool { onScreen }

    func run(name: String, input: String?) async throws -> String? {
        guard onScreen else { throw PhoneShortcutError.notOnScreen }
        runs.append((name, input))
        if let whileRunning { await whileRunning() }
        if let failure { throw failure }
        return results[name]
    }
}

@MainActor
private final class FakePhonePhotoSource: PhonePhotoSource {
    var granted: PhonePhotoAccess = .full
    var entries: [[String: Any]] = []
    var jpegs: [String: Data] = [:]
    private(set) var described = 0
    private(set) var forgotten = false
    private(set) var forgets = 0

    var access: PhonePhotoAccess { granted }
    func requestAccess() async -> PhonePhotoAccess { granted }
    /// What happens while a pass describes photos (the user turning Photos off).
    var whileDescribing: (() -> Void)?
    func describeMore(budget: Int, until deadline: Date) async {
        let before = forgets
        whileDescribing?()
        // Forgotten meanwhile: nothing more is described, as the real library's generation check does.
        guard forgets == before else { return }
        described = min(entries.count, described + budget)
    }
    func descriptions() -> [[String: Any]] { Array(entries.prefix(described)) }
    var progress: (described: Int, total: Int) { (described, entries.count) }
    func thumbnail(photoID: String, side: CGFloat) async -> UIImage? { nil }
    func jpeg(photoID: String, maxBytes: Int) async -> Data? { jpegs[photoID] }
    func forget() {
        forgotten = true
        forgets += 1
        described = 0
    }
}

private final class FakePhoneAlarmSource: PhoneAlarmSource {
    var isSupported: Bool { true }
    var authorized = true
    var list: [[String: Any]] = []
    var unreadable = false
    private(set) var applied: [PhoneChange] = []
    private(set) var cancelled: [String] = []

    func requestAccess() async throws {}
    func alarms(now: Date, calendar: Calendar) -> [[String: Any]]? { unreadable ? nil : list }
    func apply(_ change: PhoneChange, now: Date) async throws -> String {
        // Like AlarmKitPhoneSource: a cancellation takes the alarm back.
        if change.kind == .cancelAlarm {
            let id = change.alarmID ?? ""
            try cancel(id: id)
            return id
        }
        applied.append(change)
        let id = "alarm_\(applied.count)"
        list.append(["id": id, "kind": change.kind == .setTimer ? "timer" : "alarm"])
        return id
    }
    func cancel(id: String) throws {
        cancelled.append(id)
        list.removeAll { $0["id"] as? String == id }
    }
}

private final class FakePhoneContactsSource: PhoneContactsSource, @unchecked Sendable {
    var granted: PhoneContactsAccess = .notAsked
    private var asked = false
    var people: [String: PhoneContactRead] = [:]
    var found: [String: String] = [:]
    private(set) var readIdentifiers: [String] = []
    private(set) var searchedIDs: Set<String> = []

    var access: PhoneContactsAccess { asked ? granted : .notAsked }
    func requestAccess() async -> PhoneContactsAccess {
        asked = true
        return access
    }
    func read(_ identifiers: [String]) async -> [String: PhoneContactRead] {
        readIdentifiers += identifiers
        return people.filter { identifiers.contains($0.key) }
    }
    var searchFails = false
    func identifiers(for ids: Set<String>) async -> [String: String]? {
        searchedIDs.formUnion(ids)
        return searchFails ? nil : found.filter { ids.contains($0.key) }
    }
    private(set) var changes: [(kind: PhoneChange.Kind, contactID: String?)] = []
    var newIdentifier = "C-new"
    func applyChange(_ change: PhoneChange, contactID: String?) async throws -> String {
        guard access.canRead else { throw PhoneContactChangeError.noAccess }
        changes.append((change.kind, contactID))
        return change.kind == .addContact ? newIdentifier : (contactID ?? "")
    }
}

private final class PhoneKeyBox {
    var key: PhoneSyncCrypto.SessionKey?
}

private final class FakePhoneCalendarSource: PhoneCalendarSource {
    var events: [[String: Any]] = []
    var reminderItems: [[String: Any]] = []
    private(set) var applied: [String] = []
    private(set) var appliedChanges: [PhoneChange] = []

    var eventAccess: PhoneCalendarAccess { .full }
    var remindersAuthorized: Bool { true }
    func requestAccess(calendar: PhoneCalendarAccess, reminders: Bool) async throws {}
    func calendars(eventsReadable: Bool, reminders: Bool) -> [[String: Any]] {
        [["id": "c_1", "title": "Personal", "kind": "event", "writable": true, "shared": false, "default": true]]
    }
    /// What happens while a pass reads the calendar (the user giving Photos access back).
    var whileReadingEvents: (() -> Void)?
    func events(from: Date, to: Date, hidden: Set<String>, details: Bool, emails: Bool, limit: Int) -> [[String: Any]] {
        whileReadingEvents?()
        return events
    }
    func reminders(hidden: Set<String>, details: Bool, completedSince: Date, limit: Int) async -> [[String: Any]] { reminderItems }
    /// Holds each apply until releaseApply, to land something in between.
    var holdApply = false
    private let holdLock = NSLock()
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { holdLock.withLock { held != nil } }
    func releaseApply() {
        holdApply = false
        holdLock.withLock { held }?.resume()
        holdLock.withLock { held = nil }
    }

    func apply(_ change: PhoneChange, window: (from: Date, to: Date)) async throws -> String? {
        if holdApply {
            await withCheckedContinuation { continuation in holdLock.withLock { held = continuation } }
        }
        applied.append(change.id)
        appliedChanges.append(change)
        return "item_\(change.id)"
    }
    func removeAdded(itemID: String, isEvent: Bool, window: (from: Date, to: Date)) async throws {}
    /// Item id to EventKit calendar id, for left-out calendars.
    var itemCalendars: [String: String] = [:]
    func itemCalendar(itemID: String, isEvent: Bool, window: (from: Date, to: Date)) async -> String? { itemCalendars[itemID] }
    func calendarTitle(id: String?, forEvents: Bool) -> String? { "Personal" }
    func eventKitCalendarID(forShared id: String) -> String? { id }
    func startObservingChanges(_ handler: @escaping @Sendable () -> Void) {}
}

@MainActor
private final class FakePhoneStatusSource: PhoneStatusSource {
    func snapshot() async -> [String: Any] {
        ["at": "2026-10-14T00:00:00Z", "battery": 0.5, "charging": false, "carplay": false, "activity": "stationary"]
    }
    func requestMotionAccess() async {}
}

/// The notifier's phone routes, enough to agree keys, open uploads and
/// answer exchanges.
@MainActor
private final class FakePhoneHost {
    private let hostKey = Curve25519.KeyAgreement.PrivateKey()
    private var keys: PhoneSyncCrypto.SessionKey?
    private(set) var keyRequests = 0
    private(set) var statusRequests = 0
    private(set) var batches: [[String: Any]] = []
    private(set) var reported: [[String: Any]] = []
    var changes: [[String: Any]] = []
    var ignoreResults = false
    var reportsPending = true
    /// The store's generation: a new one says the host started over.
    var generation = "g1"
    /// The serialized size of each upload's body.
    private(set) var ingestBodyBytes: [Int] = []
    /// Answers this upload (1-based, counted from when it's set) with a 503.
    var failIngest: Int? { didSet { ingestsSinceFail = 0 } }
    private var ingestsSinceFail = 0
    /// Thrown by every upload while set, as the notifier's refusals are.
    var ingestError: Error?
    /// Uploads kept, but their answer never reaches the phone.
    var loseAnswers = false
    /// Runs as each upload arrives, before it's taken.
    var onIngest: (() -> Void)?

    func forgetKey() {
        keys = nil
    }

    /// What phone_store counts against MAX_ITEMS.
    static func items(in batch: [String: Any]) -> Int {
        let events = batch["events"] as? [String: Any] ?? [:]
        let reminders = batch["reminders"] as? [String: Any] ?? [:]
        let photos = batch["photos"] as? [String: Any] ?? [:]
        return (batch["calendars"] as? [Any] ?? []).count + (events["upsert"] as? [Any] ?? []).count
            + (events["delete"] as? [Any] ?? []).count + (reminders["upsert"] as? [Any] ?? []).count
            + (reminders["delete"] as? [Any] ?? []).count + (batch["alarms"] as? [Any] ?? []).count
            + (batch["contacts"] as? [Any] ?? []).count + (batch["shortcuts"] as? [Any] ?? []).count
            + (photos["upsert"] as? [Any] ?? []).count + (photos["delete"] as? [Any] ?? []).count
    }

    func handle(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        let base = PhoneSyncEngine.base
        if path.hasPrefix("\(base)/status") {
            statusRequests += 1
            var answer: [String: Any] = ["generation": generation]
            if let keys {
                // phone_store status: the changes still waiting, unless an
                // older plugin's.
                var device: [String: Any] = ["kid": keys.kid]
                if reportsPending {
                    let answered = Set(reported.compactMap { $0["id"] as? String })
                    device["pending"] = changes.filter { !answered.contains($0["id"] as? String ?? "") }.count
                }
                answer["device"] = device
            }
            return answer
        }
        if path == "\(base)/key" {
            keyRequests += 1
            let deviceID = try XCTUnwrap(body?["device_id"] as? String)
            let devicePublic = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body?["public_key"] as? String)))
            let hostPublic = hostKey.publicKey.rawRepresentation
            let kid = PhoneSyncCrypto.keyID(devicePublic: devicePublic, hostPublic: hostPublic)
            let shared = try hostKey.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePublic))
            func derive(_ purpose: Data) -> Data {
                let info = purpose + Data("\n\(deviceID)\n".utf8) + devicePublic + hostPublic
                return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: PhoneSyncCrypto.salt, sharedInfo: info, outputByteCount: 32)
                    .withUnsafeBytes { Data($0) }
            }
            keys = PhoneSyncCrypto.SessionKey(kid: kid, ingest: derive(PhoneSyncCrypto.ingestInfo),
                                              request: derive(PhoneSyncCrypto.exchangeRequestInfo),
                                              answer: derive(PhoneSyncCrypto.exchangeAnswerInfo))
            return ["host_public_key": NotificationE2E.base64URL(hostPublic), "kid": kid, "generation": generation]
        }
        let body = try XCTUnwrap(body)
        guard let keys, body["kid"] as? String == keys.kid else {
            throw DashboardTicketBridgeError.http(status: 409, detail: "unknown_key")
        }
        let deviceID = try XCTUnwrap(body["device_id"] as? String)
        let nonce = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body["nonce"] as? String)))
        let sealed = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body["ct"] as? String)))
        let box = try ChaChaPoly.SealedBox(combined: nonce + sealed)
        if path == "\(base)/ingest" {
            if let ingestError { throw ingestError }
            ingestsSinceFail += 1
            if let failIngest, ingestsSinceFail == failIngest {
                throw DashboardTicketBridgeError.http(status: 503, detail: "busy")
            }
            let size = try JSONSerialization.data(withJSONObject: body).count
            ingestBodyBytes.append(size)
            // dashboard/api/phone_data.py PHONE_MAX_INGEST_BODY_BYTES
            if size > 4 * 1024 * 1024 {
                throw DashboardTicketBridgeError.http(status: 413, detail: "Request body is too large")
            }
            let aad = PhoneSyncCrypto.ingestAAD(kid: keys.kid, deviceID: deviceID, batchID: try XCTUnwrap(body["batch_id"] as? String))
            let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: keys.ingest), authenticating: aad)
            let batch = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
            // phone_store MAX_ITEMS
            if Self.items(in: batch) > 5_000 {
                throw DashboardTicketBridgeError.http(status: 413, detail: "At most 5000 items per batch")
            }
            onIngest?()
            batches.append(batch)
            if loseAnswers { throw URLError(.networkConnectionLost) }
            // phone_store: a picture the host waits for is taken.
            let files = (batch["photo_files"] as? [[String: Any]] ?? []).compactMap { $0["change_id"] as? String }
            return ["ok": true, "pending": changes.count, "photos_sent": files]
        }
        if path == "\(base)/exchange" {
            let op = try XCTUnwrap(body["op"] as? String)
            let callID = try XCTUnwrap(body["call_id"] as? String)
            let aad = PhoneSyncCrypto.exchangeAAD(direction: "request", op: op, kid: keys.kid, deviceID: deviceID, callID: callID)
            let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: keys.request), authenticating: aad)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
            if !ignoreResults { reported.append(contentsOf: request["results"] as? [[String: Any]] ?? []) }
            let answered = Set(reported.compactMap { $0["id"] as? String })
            let waiting = changes.filter { !answered.contains($0["id"] as? String ?? "") }
            let answerJSON: [String: Any] = ["call_id": callID, "changes": waiting]
            let answer = try JSONSerialization.data(withJSONObject: answerJSON)
            let answerAAD = PhoneSyncCrypto.exchangeAAD(direction: "answer", op: op, kid: keys.kid, deviceID: deviceID, callID: callID)
            let sealedAnswer = try ChaChaPoly.seal(answer, using: SymmetricKey(data: keys.answer), authenticating: answerAAD)
            return ["ok": true, "v": 1, "nonce": NotificationE2E.base64URL(Data(sealedAnswer.nonce)),
                    "ct": NotificationE2E.base64URL(sealedAnswer.ciphertext + sealedAnswer.tag)]
        }
        if path.hasSuffix("/voice-tools/call") {
            let callID = try XCTUnwrap(body["call_id"] as? String)
            XCTAssertEqual(body["op"] as? String, "voice")
            let aad = PhoneSyncCrypto.exchangeAAD(direction: "request", op: "voice", kid: keys.kid, deviceID: deviceID, callID: callID)
            let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: keys.request), authenticating: aad)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
            let result: [String: Any] = ["ok": true, "tool": request["tool"] ?? "", "args": request["args"] ?? [:]]
            let answer = try JSONSerialization.data(withJSONObject: ["call_id": callID, "result": result])
            let answerAAD = PhoneSyncCrypto.exchangeAAD(direction: "answer", op: "voice", kid: keys.kid, deviceID: deviceID, callID: callID)
            let sealedAnswer = try ChaChaPoly.seal(answer, using: SymmetricKey(data: keys.answer), authenticating: answerAAD)
            return ["ok": true, "v": 1, "nonce": NotificationE2E.base64URL(Data(sealedAnswer.nonce)),
                    "ct": NotificationE2E.base64URL(sealedAnswer.ciphertext + sealedAnswer.tag)]
        }
        throw DashboardTicketBridgeError.http(status: 404, detail: path)
    }
}
