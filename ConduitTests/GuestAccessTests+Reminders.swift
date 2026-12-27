//  GuestAccessTests+Reminders.swift
//  ConduitTests
//
//  Guest access stage 5: reminders, their decoding, the requests' zone,
//  the feature gate, actions and refusals, arrived cards and their words.

import Foundation
import UIKit
import XCTest
@testable import Conduit

/// A zone the test can change between sends, so it proves the zone is read at send time.
final class GuestTestZone: @unchecked Sendable {
    var value: String

    init(_ value: String) { self.value = value }
}

extension GuestAccessTests {
    // MARK: - Fixtures

    @MainActor
    func remindersFixture(features: [String]? = ["reminders"], zone: GuestTestZone = GuestTestZone("America/New_York"),
                          respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { _ in [] })
        throws -> (GuestRemindersModel, GuestSession, GuestFakeOwnerMailbox, GuestAccessStore, GuestTestClock) {
        let clock = GuestTestClock()
        var record = try Self.access()
        record.featureList = features
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(record))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: record.keys)
        mailbox.respond = respond
        let session = GuestSession(access: record, store: store, mailbox: mailbox, now: { clock.now },
                                   requestWait: 0.3, zone: { zone.value })
        let model = GuestRemindersModel(session: session)
        return (model, session, mailbox, store, clock)
    }

    static func reminderRow(id: String = "0123456789abcdef", bot: String = "furina", text: String = "Pick up the kids",
                            how: String = "notification", at: Int? = 1_797_620_000, zone: String = "America/New_York",
                            start: String = "2026-12-26T17:00", repeatJSON: GuestJSON = .null,
                            paused: Bool = false) -> GuestJSON {
        .obj([
            "id": .string(id), "bot": .string(bot), "text": .string(text), "how": .string(how),
            "at": at.map { .int($0) } ?? .null, "zone": .string(zone), "start": .string(start),
            "repeat": repeatJSON, "paused": .bool(paused),
        ])
    }

    static func remindersList(_ rows: [GuestJSON], others: [GuestJSON] = []) -> GuestJSON {
        .obj(["reminders": .array(rows), "others": .array(others)])
    }

    static func remindersOK(_ opened: RoomEnvelope.Opened, _ rows: [GuestJSON], others: [GuestJSON] = []) -> [(String, GuestJSON)] {
        ok(opened, remindersList(rows, others: others))
    }

    // MARK: - Decoding

    func testReminderRowsDecodeUnknownHowAndUnitAndDropMalformedOnes() throws {
        let unknown = GuestJSON.obj([
            "id": .string("0123456789abcdef"), "bot": .string("furina"), "text": .string("Water the plants"),
            "how": .string("sound"), "at": .int(1_797_620_000), "zone": .string("Europe/Paris"),
            "start": .string("2026-12-26T17:00"),
            "repeat": .obj(["unit": .string("fortnight"), "interval": .int(2)]), "paused": .bool(false),
            "newer_field": .string("ignored"),
        ])
        let row = try XCTUnwrap(GuestReminderRow(json: unknown))
        XCTAssertEqual(row.how, .other("sound"))
        XCTAssertEqual(row.repeatRule?.unit, .other("fortnight"))
        XCTAssertEqual(row.repeatRule?.interval, 2)
        XCTAssertEqual(row.at, Date(timeIntervalSince1970: 1_797_620_000))

        let message = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow(how: "message",
            repeatJSON: .obj(["unit": .string("week"), "interval": .int(2), "days": .array([.int(4), .int(1), .int(1)])]))))
        XCTAssertEqual(message.how, .message)
        XCTAssertEqual(message.repeatRule?.unit, .week)
        XCTAssertEqual(message.repeatRule?.days, [1, 4])

        // A single malformed row is dropped, and the good rows stay.
        for bad in [
            Self.reminderRow(id: ""),
            GuestJSON.obj(["id": .string("abc")]),
            GuestJSON.obj(["id": .string("0123456789abcdef"), "bot": .string("furina"), "text": .string("x"),
                           "how": .string("notification"), "at": .string("soon"), "zone": .string("UTC"),
                           "start": .string("2026-12-26T17:00"), "repeat": .null, "paused": .bool(false)]),
            Self.reminderRow(repeatJSON: .obj(["unit": .string("day"), "interval": .int(0)])),
            Self.reminderRow(repeatJSON: .obj(["unit": .string("week"), "interval": .int(1), "days": .array([.int(7)])])),
        ] {
            XCTAssertNil(GuestReminderRow(json: bad), bad.text())
        }

        let list = try GuestRemindersList.decode(Self.remindersList([unknown, Self.reminderRow(id: ""), Self.reminderRow(), GuestJSON.obj([:])]))
        XCTAssertEqual(list.reminders.map(\.id), ["0123456789abcdef", "0123456789abcdef"])
        XCTAssertEqual(list.reminders.first?.text, "Water the plants")
        XCTAssertTrue(list.others.isEmpty)

        // Missing or wrongly typed lists are errors, never an empty list.
        for bad in [GuestJSON.obj([:]), GuestJSON.obj(["reminders": .string("none")]), .array([]),
                    GuestJSON.obj(["reminders": .array([]), "others": .string("none")])] {
            XCTAssertThrowsError(try GuestRemindersList.decode(bad), bad.text()) {
                XCTAssertEqual(($0 as? GuestRequestError)?.code, "unavailable")
            }
        }
    }

    func testReminderJobsDecodeAndMalformedOnesDrop() throws {
        let list = try GuestRemindersList.decode(.obj([
            "reminders": .array([]),
            "others": .array([
                .obj(["bot": .string("furina"), "name": .string("Evening check"), "at": .null, "paused": .bool(true)]),
                .obj(["bot": .string("furina"), "name": .string("bad"), "at": .string("soon"), "paused": .bool(false)]),
            ]),
        ]))
        XCTAssertTrue(list.reminders.isEmpty)
        XCTAssertEqual(list.others.count, 1)
        XCTAssertEqual(list.others.first?.name, "Evening check")
        XCTAssertNil(list.others.first?.at)
        XCTAssertEqual(list.others.first?.paused, true)
    }

    // MARK: - Zone in bodies

    @MainActor
    func testSendClassicAndReminderBodiesCarryTheZoneReadAtSendTime() async throws {
        let zone = GuestTestZone("America/New_York")
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            switch opened.kind {
            case "guest.reminders":
                return Self.remindersOK(opened, [])
            case "guest.send", "guest.classic":
                return Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_1")]))
            default:
                return []
            }
        }
        let (_, session, mailbox, _, _) = try remindersFixture(zone: zone, respond: respond)
        session.start()
        defer { session.stop() }

        _ = try await session.reminders()
        var body = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(mailbox.sent.last?.opened.kind, "guest.reminders")
        XCTAssertEqual(body["zone"]?.string, "America/New_York")
        XCTAssertNil(body["do"])
        XCTAssertNil(body["id"])

        // Changed between sends: the next request carries the new current zone.
        zone.value = "Asia/Tokyo"
        _ = try await session.pauseReminder(id: "0123456789abcdef")
        body = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(body["zone"]?.string, "Asia/Tokyo")
        XCTAssertEqual(body["do"]?.string, "pause")
        XCTAssertEqual(body["id"]?.string, "0123456789abcdef")

        _ = try await session.resumeReminder(id: "0123456789abcdef")
        XCTAssertEqual(mailbox.sent.last?.opened.body["do"]?.string, "resume")
        _ = try await session.deleteReminder(id: "0123456789abcdef")
        XCTAssertEqual(mailbox.sent.last?.opened.body["do"]?.string, "delete")

        zone.value = "Europe/Paris"
        _ = try await session.send(chat: "c_1", bot: "furina", text: "Hi")
        let sentBody = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(mailbox.sent.last?.opened.kind, "guest.send")
        XCTAssertEqual(sentBody["zone"]?.string, "Europe/Paris")

        zone.value = "Pacific/Auckland"
        _ = try await session.send(chat: "c_1", bot: "furina", text: "Call", classic: String(repeating: "a", count: 64))
        let classicBody = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(mailbox.sent.last?.opened.kind, "guest.classic")
        XCTAssertEqual(classicBody["zone"]?.string, "Pacific/Auckland")
    }

    // MARK: - Feature gate

    @MainActor
    func testRemindersFeatureGateHidesTheRowAndSendsNoRequest() async throws {
        var record = try Self.access()
        record.featureList = nil
        XCTAssertFalse(record.takesReminders)
        record.featureList = ["files", "push"]
        XCTAssertFalse(record.takesReminders)
        record.featureList = ["files", "push", "reminders"]
        XCTAssertTrue(record.takesReminders)

        let (model, session, mailbox, _, _) = try remindersFixture(features: nil)
        let row = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow()))
        XCTAssertFalse(session.access.takesReminders)
        await model.load()
        XCTAssertTrue(mailbox.sent.isEmpty)
        let paused = await model.pause(row)
        XCTAssertFalse(paused)
        XCTAssertTrue(mailbox.sent.isEmpty)

        // On: loading asks for the list.
        let (onModel, onSession, onMailbox, _, _) = try remindersFixture(features: ["reminders"], respond: { opened in
            opened.kind == "guest.reminders" ? Self.remindersOK(opened, [Self.reminderRow()]) : []
        })
        onSession.start()
        defer { onSession.stop() }
        await onModel.load()
        XCTAssertEqual(onMailbox.kinds, ["guest.reminders"])
        XCTAssertEqual(onModel.reminders.count, 1)
    }

    // MARK: - Actions and refusals

    @MainActor
    func testPauseResumeAndDeleteReplaceTheShownList() async throws {
        let row = Self.reminderRow()
        let pausedRow = Self.reminderRow(at: nil, paused: true)
        let resumedRow = Self.reminderRow(at: 1_797_700_000)
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            switch opened.body["do"]?.string {
            case "pause": return Self.remindersOK(opened, [pausedRow])
            case "resume": return Self.remindersOK(opened, [resumedRow])
            case "delete": return Self.remindersOK(opened, [])
            default: return Self.remindersOK(opened, [row])
            }
        }
        let (model, session, mailbox, _, _) = try remindersFixture(respond: respond)
        session.start()
        defer { session.stop() }

        await model.load()
        let shown = try XCTUnwrap(model.reminders.first)
        XCTAssertEqual(shown.text, "Pick up the kids")
        XCTAssertFalse(shown.paused)

        let didPause = await model.pause(shown)
        XCTAssertTrue(didPause)
        XCTAssertEqual(mailbox.sent.last?.opened.body["do"]?.string, "pause")
        XCTAssertEqual(mailbox.sent.last?.opened.body["id"]?.string, shown.id)
        XCTAssertEqual(model.reminders.first?.paused, true)
        XCTAssertNil(model.reminders.first?.at)
        XCTAssertTrue(model.inFlight.isEmpty)

        let resumed = await model.resume(try XCTUnwrap(model.reminders.first))
        XCTAssertTrue(resumed)
        XCTAssertEqual(mailbox.sent.last?.opened.body["do"]?.string, "resume")
        XCTAssertEqual(model.reminders.first?.paused, false)
        XCTAssertEqual(model.reminders.first?.at, Date(timeIntervalSince1970: 1_797_700_000))

        let deleted = await model.delete(try XCTUnwrap(model.reminders.first))
        XCTAssertTrue(deleted)
        XCTAssertEqual(mailbox.sent.last?.opened.body["do"]?.string, "delete")
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertNil(model.actionError)
    }

    @MainActor
    func testReminderRefusalsKeepTheRowAndSayWhy() async throws {
        let row = Self.reminderRow()
        func respond(_ code: String) -> (RoomEnvelope.Opened) -> [(String, GuestJSON)] {
            { opened in
                guard opened.kind == "guest.reminders" else { return [] }
                if opened.body["do"] == nil { return Self.remindersOK(opened, [row]) }
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
            }
        }
        // Pause refused as not yours.
        let first = try remindersFixture(respond: respond("not_yours"))
        first.1.start()
        defer { first.1.stop() }
        await first.0.load()
        let shown = try XCTUnwrap(first.0.reminders.first)
        let refusedPause = await first.0.pause(shown)
        XCTAssertFalse(refusedPause)
        XCTAssertEqual(first.0.reminders, [shown])
        XCTAssertEqual(first.0.actionError, GuestReminders.refusal("not_yours", owner: "Eric"))
        XCTAssertTrue(first.0.inFlight.isEmpty)

        // Resume of a one-time reminder whose time passed.
        let second = try remindersFixture(respond: respond("past"))
        second.1.start()
        defer { second.1.stop() }
        await second.0.load()
        let resumeRow = try XCTUnwrap(second.0.reminders.first)
        let refusedResume = await second.0.resume(resumeRow)
        XCTAssertFalse(refusedResume)
        XCTAssertEqual(second.0.reminders, [resumeRow])
        XCTAssertEqual(second.0.actionError, "That reminder's time has passed.")

        // Delete refused too large: the row stays.
        let third = try remindersFixture(respond: respond("too_large"))
        third.1.start()
        defer { third.1.stop() }
        await third.0.load()
        let deleteRow = try XCTUnwrap(third.0.reminders.first)
        let refusedDelete = await third.0.delete(deleteRow)
        XCTAssertFalse(refusedDelete)
        XCTAssertEqual(third.0.reminders, [deleteRow])
        XCTAssertEqual(third.0.actionError, "That reminder is too large to change.")
    }

    @MainActor
    func testGoneReminderReloadsAndTreatsDeleteAsDone() async throws {
        let row = Self.reminderRow()
        var lists = 0
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if opened.body["do"] == nil {
                lists += 1
                return Self.remindersOK(opened, lists == 1 ? [row] : [])
            }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("gone")]))]
        }
        let (model, session, mailbox, _, _) = try remindersFixture(respond: respond)
        session.start()
        defer { session.stop() }
        await model.load()
        let shown = try XCTUnwrap(model.reminders.first)
        let deleted = await model.delete(shown)
        XCTAssertTrue(deleted)
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertEqual(lists, 2, "gone reloads the list")
        XCTAssertEqual(mailbox.sent.filter { $0.opened.kind == "guest.reminders" }.count, 3)
        XCTAssertEqual(model.actionError, "That reminder is gone.")
    }

    @MainActor
    func testOfflineRefreshKeepsTheLastListAndSaysSo() async throws {
        let row = Self.reminderRow()
        var fail = false
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if fail {
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false),
                                              "code": .string("unavailable")]))]
            }
            return Self.remindersOK(opened, [row])
        }
        let (model, session, _, _, _) = try remindersFixture(respond: respond)
        session.start()
        defer { session.stop() }
        await model.load()
        XCTAssertEqual(model.reminders.count, 1)
        fail = true
        await model.load()
        XCTAssertEqual(model.reminders.count, 1, "keeps the last list")
        XCTAssertEqual(model.refreshFailed,
                       "Couldn't reach Eric's Hermes. Check your connection and try again.")
    }

    @MainActor
    func testAFirstLoadThatFailsIsNeverNoRemindersYet() async throws {
        var fail = true
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if fail {
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false),
                                              "code": .string("unavailable")]))]
            }
            return Self.remindersOK(opened, [])
        }
        let (model, session, _, _, _) = try remindersFixture(respond: respond)
        session.start()
        defer { session.stop() }
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertFalse(model.loaded)
        XCTAssertNotNil(model.refreshFailed)
        fail = false
        await model.load()
        XCTAssertTrue(model.loaded)
        XCTAssertNil(model.refreshFailed)
    }

    // MARK: - Stale answers

    @MainActor
    func testStaleReminderAnswerAfterRevokeOrLeaveChangesNothing() async throws {
        let row = Self.reminderRow()
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if opened.body["do"] == nil { return Self.remindersOK(opened, [row]) }
            return Self.remindersOK(opened, [Self.reminderRow(paused: true)])
        }

        // Revoke while an action is in flight: its late answer changes nothing.
        let revokedFixture = try remindersFixture(respond: respond)
        let revokedModel = revokedFixture.0, revokedSession = revokedFixture.1
        let revokedMailbox = revokedFixture.2, revokedStore = revokedFixture.3
        revokedSession.start()
        await revokedModel.load()
        let shown = try XCTUnwrap(revokedModel.reminders.first)
        revokedMailbox.sendDelay = 0.15
        let paused = Task { await revokedModel.pause(shown) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let revoked = try revokedMailbox.sealedForGuest(kind: "guest.revoked", body: .obj([:]), link: revokedSession.access.deviceID, seq: 100)
        revokedSession.handle(revoked)
        let changed = await paused.value
        XCTAssertFalse(changed)
        XCTAssertEqual(revokedModel.reminders, [shown])
        XCTAssertNil(revokedModel.actionError)
        XCTAssertNil(revokedStore.access(ownerInbox: revokedSession.access.ownerInbox))
        XCTAssertFalse(revokedSession.isLive)

        // Left (record removed and session stopped) while an action is in flight.
        let leftFixture = try remindersFixture(respond: respond)
        let leftModel = leftFixture.0, leftSession = leftFixture.1
        let leftMailbox = leftFixture.2, leftStore = leftFixture.3
        leftSession.start()
        await leftModel.load()
        let leftShown = try XCTUnwrap(leftModel.reminders.first)
        leftMailbox.sendDelay = 0.15
        let late = Task { await leftModel.pause(leftShown) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(leftStore.remove(ownerInbox: leftSession.access.ownerInbox, deviceID: leftSession.access.deviceID))
        leftSession.stop()
        let lateChanged = await late.value
        XCTAssertFalse(lateChanged)
        XCTAssertEqual(leftModel.reminders, [leftShown])
        XCTAssertNil(leftModel.actionError)
        XCTAssertNil(leftStore.access(ownerInbox: leftSession.access.ownerInbox))
    }

    /// The owner takes a bot away and shares it again: nothing of the first time shows, and an answer or a tap from
    /// it does nothing.
    @MainActor
    func testRemindersNeverCarryIntoANewGrant() async throws {
        var shared = true
        let furina = GuestJSON.obj(["id": .string("furina"), "name": .string("Furina")])
        let klee = GuestJSON.obj(["id": .string("klee"), "name": .string("Klee")])
        let respond: (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
            switch opened.kind {
            case "guest.bots":
                return Self.ok(opened, .obj(["bots": .array(shared ? [furina, klee] : [klee]),
                                             "features": .array([.string("reminders")])]))
            case "guest.reminders":
                return Self.remindersOK(opened, opened.body["do"] == nil ? [Self.reminderRow()] : [Self.reminderRow(paused: true)])
            default:
                return []
            }
        }
        let (model, session, mailbox, store, _) = try remindersFixture(respond: respond)
        session.start()
        defer { session.stop() }
        await session.refreshBots()
        await model.load()
        let shown = try XCTUnwrap(model.reminders.first)
        let body = GuestJSON.obj(["id": .string("0123456789abcdef.1797617000"), "bot": .string("furina"),
                                  "text": .string("Pick up the kids"), "due": .int(1_797_617_000)])
        session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: session.access.deviceID, seq: 900))
        XCTAssertEqual(session.access.arrivedReminders?.count, 1)

        shared = false
        await session.refreshBots()
        XCTAssertNil(session.access.arrivedReminders)
        XCTAssertNil(store.access(ownerInbox: session.access.ownerInbox)?.arrivedReminders)
        // A tap on a row still on screen sends nothing.
        let asked = mailbox.sent.count
        let tapped = await model.pause(shown)
        XCTAssertFalse(tapped)
        XCTAssertEqual(mailbox.sent.count, asked)
        // One of that bot that comes late isn't shown.
        let late = GuestJSON.obj(["id": .string("0123456789abcdef.1797700000"), "bot": .string("furina"),
                                  "text": .string("Late"), "due": .int(1_797_700_000)])
        session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: late, link: session.access.deviceID, seq: 901))
        XCTAssertNil(session.access.arrivedReminders)

        shared = true
        await session.refreshBots()
        XCTAssertNil(session.access.arrivedReminders)
        await model.load()
        XCTAssertTrue(model.loaded)
    }

    // MARK: - Arrived reminder cards

    @MainActor
    func testArrivedReminderDedupesAcrossRelaunchAndAfterDismissal() throws {
        let (_, session, mailbox, store, clock) = try remindersFixture()
        let envelopeID = "0123456789abcdef.1797617000"
        let body = GuestJSON.obj([
            "id": .string(envelopeID), "bot": .string("furina"), "text": .string("Pick up the kids"),
            "due": .int(1_797_617_000), "chat": .string("c_1"),
        ])
        let delivered = try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: session.access.deviceID, seq: 1)
        session.handle(delivered)
        let arrived = try XCTUnwrap(session.access.arrivedReminders)
        XCTAssertEqual(arrived.count, 1)
        XCTAssertEqual(arrived.first?.id, envelopeID)
        XCTAssertEqual(arrived.first?.text, "Pick up the kids")
        XCTAssertEqual(arrived.first?.bot, "furina")
        XCTAssertEqual(arrived.first?.due, Date(timeIntervalSince1970: 1_797_617_000))
        XCTAssertEqual(arrived.first?.chat, "c_1")
        XCTAssertNotNil(session.reminderChatAt["c_1"])
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.arrivedReminders?.count, 1)
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.seenReminderIDs, [envelopeID])

        // A redelivery never shows twice.
        session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: session.access.deviceID, seq: 2))
        XCTAssertEqual(session.access.arrivedReminders?.count, 1)

        // Across a relaunch the saved record keeps both the card and the seen id.
        let saved = try XCTUnwrap(store.access(ownerInbox: session.access.ownerInbox))
        let relaunched = GuestSession(access: saved, store: store, mailbox: mailbox, now: { clock.now })
        relaunched.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: saved.deviceID, seq: 3))
        XCTAssertEqual(relaunched.access.arrivedReminders?.count, 1)
        XCTAssertEqual(relaunched.access.seenReminderIDs, [envelopeID])

        // Dismissing removes the card, not the seen id: redelivery stays hidden.
        relaunched.dismissArrivedReminder(id: envelopeID)
        XCTAssertNil(relaunched.access.arrivedReminders)
        XCTAssertEqual(relaunched.access.seenReminderIDs, [envelopeID])
        XCTAssertNil(store.access(ownerInbox: saved.ownerInbox)?.arrivedReminders)
        relaunched.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: saved.deviceID, seq: 4))
        XCTAssertNil(relaunched.access.arrivedReminders)
    }

    static func reminderEnvelopeID(_ index: Int, due: Int) -> String {
        let hex = String(index, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex + "." + String(due)
    }

    @MainActor
    func testArrivedRemindersKeepNewestTwentyAndFiftySeenIDs() throws {
        let (_, session, mailbox, store, _) = try remindersFixture()
        for index in 0..<55 {
            let body = GuestJSON.obj([
                "id": .string(Self.reminderEnvelopeID(index, due: 1_797_617_000 + index)),
                "bot": .string("furina"), "text": .string("Reminder \(index)"), "due": .int(1_797_617_000 + index),
            ])
            session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: session.access.deviceID, seq: index + 1))
        }
        let arrived = try XCTUnwrap(session.access.arrivedReminders)
        XCTAssertEqual(arrived.count, 20)
        XCTAssertEqual(arrived.first?.text, "Reminder 54")
        XCTAssertEqual(arrived.last?.text, "Reminder 35")
        let seen = try XCTUnwrap(session.access.seenReminderIDs)
        XCTAssertEqual(seen.count, 50)
        XCTAssertEqual(seen.last, Self.reminderEnvelopeID(54, due: 1_797_617_000 + 54))
        // Only the newest 50 ids stay seen: the oldest can show again.
        let old = GuestJSON.obj([
            "id": .string(Self.reminderEnvelopeID(0, due: 1_797_617_000)),
            "bot": .string("furina"), "text": .string("Reminder 0"), "due": .int(1_797_617_000),
        ])
        session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: old, link: session.access.deviceID, seq: 100))
        XCTAssertEqual(session.access.arrivedReminders?.count, 20)
        XCTAssertEqual(session.access.arrivedReminders?.first?.text, "Reminder 0")
        XCTAssertEqual(session.access.seenReminderIDs?.count, 50)
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.arrivedReminders?.first?.text, "Reminder 0")
    }

    /// A Keychain that can't write now loses no reminder: its page stays in the inbox and is read again.
    @MainActor
    func testAReminderThatCantBeSavedStaysInTheInbox() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let (_, session, mailbox, store, _) = try remindersFixture()
        let body = GuestJSON.obj(["id": .string("0123456789abcdef.1797617000"), "bot": .string("furina"),
                                  "text": .string("Pick up the kids"), "due": .int(1_797_617_000)])
        try mailbox.deliver(kind: "guest.reminder", body: body, link: session.access.deviceID)
        backend.failingAccounts.insert(KeychainHelper.guestAccessKey)
        session.start()
        defer { session.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(mailbox.acks.isEmpty)
        XCTAssertNil(session.access.arrivedReminders)
        backend.failingAccounts.removeAll()
        try await waitUntil(timeout: 8) { !mailbox.acks.isEmpty }
        XCTAssertEqual(store.access(ownerInbox: session.access.ownerInbox)?.arrivedReminders?.map(\.text), ["Pick up the kids"])
    }

    /// A read asked for before a delete and answered after it doesn't bring the reminder back.
    @MainActor
    func testAnOlderAnswerNeverReplacesANewerList() async throws {
        let (model, session, mailbox, _, _) = try remindersFixture(respond: { opened in
            opened.kind == "guest.reminders" ? Self.remindersOK(opened, [Self.reminderRow()]) : []
        })
        session.start()
        defer { session.stop() }
        await model.load()
        let shown = try XCTUnwrap(model.reminders.first)
        mailbox.respond = { opened in
            opened.body["do"]?.string == "delete" ? Self.remindersOK(opened, []) : []
        }
        let read = Task { await model.load() }
        try await waitUntil { mailbox.kinds.count == 2 }
        let asked = try XCTUnwrap(mailbox.sent.last?.opened)
        let deleted = await model.delete(shown)
        XCTAssertTrue(deleted)
        XCTAssertTrue(model.reminders.isEmpty)
        for (kind, body) in Self.remindersOK(asked, [Self.reminderRow()]) {
            try mailbox.deliver(kind: kind, body: body, link: asked.link)
        }
        await read.value
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertNil(model.refreshFailed)
    }

    /// A read that fails as a reminder is written into the open chat is tried again, and one that worked isn't.
    @MainActor
    func testAnOpenChatReadsAgainUntilItHasTheReminder() async throws {
        let (_, session, mailbox, _, clock) = try remindersFixture()
        session.start()
        defer { session.stop() }
        let chat = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_1",
                                  isShared: false, now: { clock.now })
        let body = GuestJSON.obj(["id": .string("0123456789abcdef.1797617000"), "bot": .string("furina"),
                                  "text": .string("Pick up the kids"), "due": .int(1_797_617_000), "chat": .string("c_1")])
        session.handle(try mailbox.sealedForGuest(kind: "guest.reminder", body: body, link: session.access.deviceID, seq: 900))
        mailbox.respond = { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        await chat.tick()
        await chat.tick()
        XCTAssertEqual(mailbox.kinds, ["guest.page"], "a failed read waits before the next")
        let row = GuestJSON.obj(["id": .int(7), "role": .string("assistant"), "text": .string("Pick up the kids"), "at": .int(1_797_617_000)])
        mailbox.respond = { Self.ok($0, .obj(["messages": .array([row]), "more": .bool(false)])) }
        clock.advance(GuestChatModel.sharedRefreshEvery + 1)
        await chat.tick()
        XCTAssertEqual(chat.messages.map(\.text), ["Pick up the kids"])
        await chat.tick()
        XCTAssertEqual(mailbox.kinds.count, 2)
    }

    // MARK: - Saved records

    func testOldSavedGuestRecordDecodesWithoutReminderFields() throws {
        let access = try Self.access()
        let encoded = try JSONEncoder().encode([access])
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        rows[0].removeValue(forKey: "arrivedReminders")
        rows[0].removeValue(forKey: "seenReminderIDs")
        let old = try JSONSerialization.data(withJSONObject: rows)
        let decoded = try JSONDecoder().decode([GuestAccess].self, from: old)
        let record = try XCTUnwrap(decoded.first)
        XCTAssertNil(record.arrivedReminders)
        XCTAssertNil(record.seenReminderIDs)
        XCTAssertFalse(record.takesReminders)
        XCTAssertEqual(record, access)

        var withArrived = access
        withArrived.featureList = ["reminders"]
        withArrived.seenReminderIDs = ["0123456789abcdef.1797617000"]
        withArrived.arrivedReminders = [GuestArrivedReminder(id: "0123456789abcdef.1797617000", bot: "furina",
                                                              text: "Pick up the kids",
                                                              due: Date(timeIntervalSince1970: 1_797_617_000), chat: "c_1")]
        let roundTrip = try JSONDecoder().decode(GuestAccess.self, from: JSONEncoder().encode(withArrived))
        XCTAssertEqual(roundTrip, withArrived)
        XCTAssertTrue(roundTrip.takesReminders)
    }

    // MARK: - Words

    /// Monday 00:30 in Tokyo is Sunday in Los Angeles: beside a time read there, "Mon" says whose Monday it is.
    func testRepeatDaysNameTheirZoneWhereTheReadersClockDiffers() throws {
        func words(days: [Int]?, unit: GuestReminderRow.Repeat.Unit = .week, zone: String = "Asia/Tokyo", reader: String) throws -> String? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: reader))
            let row = GuestReminderRow(id: "0123456789abcdef", bot: "furina", text: "Call Mum", how: .notification,
                                       at: Date(timeIntervalSince1970: 1_798_385_400), zone: zone, start: "2026-12-28T00:30",
                                       repeatRule: .init(unit: unit, interval: 1, days: days), paused: false)
            return GuestReminders.repeatText(for: row, locale: Locale(identifier: "en_US"), calendar: calendar, language: .source)
        }
        XCTAssertEqual(try words(days: [0], reader: "America/Los_Angeles"), "Every week on Mon (Asia/Tokyo)")
        XCTAssertEqual(try words(days: [0, 1, 2, 3, 4], reader: "America/Los_Angeles"), "Every weekday (Asia/Tokyo)")
        // The same clock, words that name no day, and a zone nobody knows.
        XCTAssertEqual(try words(days: [0], reader: "Asia/Tokyo"), "Every week on Mon")
        XCTAssertEqual(try words(days: nil, unit: .day, reader: "America/Los_Angeles"), "Every day")
        XCTAssertEqual(try words(days: [0], zone: "Mars/Base", reader: "America/Los_Angeles"), "Every week on Mon")
    }

    /// The guest home reads its next reminder again after a change made on the list, which has a model of its own.
    @MainActor
    func testTheHomeReadsAgainAfterAChangeOnTheList() async throws {
        let row = Self.reminderRow(), other = Self.reminderRow(id: "fedcba9876543210", text: "Water the plants", at: 1_797_700_000)
        var rows = [row, other]
        let (list, session, _, _, _) = try remindersFixture(respond: { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if opened.body["do"]?.string == "pause" { rows = [other, Self.reminderRow(at: nil, paused: true)] }
            return Self.remindersOK(opened, rows)
        })
        session.start()
        defer { session.stop() }
        let home = GuestRemindersModel(session: session)
        await home.load()
        await list.load()
        XCTAssertEqual(GuestReminders.next(home.reminders)?.text, "Pick up the kids")
        let before = session.remindersHomeKey, listKey = session.remindersKey
        let paused = await list.pause(try XCTUnwrap(list.reminders.first))
        XCTAssertTrue(paused)
        XCTAssertNotEqual(session.remindersHomeKey, before)
        XCTAssertEqual(session.remindersKey, listKey, "the list has the answer already")
        await home.load()
        XCTAssertEqual(GuestReminders.next(home.reminders)?.text, "Water the plants")
    }

    /// Why a change was refused goes with the next list that's read, and not with the read the refusal itself asks for.
    @MainActor
    func testARefusalGoesOnceANewerListIsShown() async throws {
        var code = "past"
        let (model, session, _, _, _) = try remindersFixture(respond: { opened in
            guard opened.kind == "guest.reminders" else { return [] }
            if opened.body["do"] == nil { return Self.remindersOK(opened, [Self.reminderRow()]) }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
        })
        session.start()
        defer { session.stop() }
        await model.load()
        let row = try XCTUnwrap(model.reminders.first)
        _ = await model.resume(row)
        XCTAssertEqual(model.actionError, "That reminder's time has passed.")
        await model.load()
        XCTAssertNil(model.actionError)
        code = "gone"
        _ = await model.pause(row)
        XCTAssertEqual(model.actionError, "That reminder is gone.")
    }

    @MainActor
    func testANewDayOrZoneDrawsTheTimesAgain() async throws {
        let center = NotificationCenter()
        let day = GuestDayChange(center: center)
        XCTAssertEqual(day.count, 0)
        center.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        for _ in 0..<200 where day.count == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(day.count, 1)
    }

    /// A chat a notification opened, before the owner's list is read: nothing says whose it is until the owner has.
    @MainActor
    func testAChatOpenedByANotificationLearnsWhoStartedIt() async throws {
        func row(_ id: String, mine: Bool) -> GuestJSON {
            .obj(["id": .string(id), "title": .string("Trip"), "updated_at": .int(1_797_600_000),
                  "started_by": mine ? .obj(["id": .string("g_mei"), "name": .string("Mei")]) : .string("owner"), "mine": .bool(mine)])
        }
        var answers = false
        let (_, session, mailbox, _, clock) = try remindersFixture(respond: { opened in
            switch opened.kind {
            case "guest.page": return Self.ok(opened, .obj(["messages": .array([]), "more": .bool(false)]))
            case "guest.chats" where answers: return Self.ok(opened, .obj(["chats": .array([row("c_mine", mine: true), row("c_owner", mine: false)])]))
            default: return []
            }
        })
        session.start()
        defer { session.stop() }
        let bot = GuestBot(id: "furina", name: "Furina")
        let shared = GuestChatModel(session: session, bot: bot, chat: "c_owner", isShared: nil, now: { clock.now })
        shared.learnWhoStartedIt()
        await shared.asking?.value
        XCTAssertNil(shared.shared)
        XCTAssertFalse(shared.isShared)
        XCTAssertTrue(shared.shouldRefresh(at: clock.now), "read again as a Shared one until it's known")
        answers = true
        await shared.tick()
        XCTAssertNotNil(shared.asking, "the chat's clock doesn't wait for the answer")
        await shared.asking?.value
        XCTAssertTrue(shared.isShared)
        let mine = GuestChatModel(session: session, bot: bot, chat: "c_mine", isShared: nil, now: { clock.now })
        mine.learnWhoStartedIt()
        await mine.asking?.value
        XCTAssertEqual(mine.shared, false)
        XCTAssertFalse(mine.shouldRefresh(at: clock.now.addingTimeInterval(120)))
        // Known already: nothing is asked.
        let asked = mailbox.sent.filter { $0.opened.kind == "guest.chats" }.count
        mine.learnWhoStartedIt()
        XCTAssertNil(mine.asking)
        XCTAssertEqual(mailbox.sent.filter { $0.opened.kind == "guest.chats" }.count, asked)

        let listed = [GuestChatRow(id: "c_owner", title: "", updatedAt: clock.now, startedBy: .owner, mine: false)]
        let arrived = [GuestArrivedReminder(id: "r.1", bot: "furina", text: "Hi", due: clock.now, chat: "c_mine")]
        XCTAssertEqual(GuestOwnerSection.isShared(chat: "c_owner", chats: listed, arrived: arrived), true)
        XCTAssertEqual(GuestOwnerSection.isShared(chat: "c_mine", chats: listed, arrived: arrived), false)
        XCTAssertNil(GuestOwnerSection.isShared(chat: "c_other", chats: listed, arrived: nil))
    }

    /// The guest's own chat, opened by a notification while its first read got no answer: read again, not left empty.
    @MainActor
    func testAChatWhoseFirstReadFailedIsReadAgain() async throws {
        var answers = false
        let (_, session, mailbox, _, clock) = try remindersFixture(respond: { opened in
            switch opened.kind {
            case "guest.page" where answers:
                return Self.ok(opened, .obj(["messages": .array([.obj(["id": .int(1), "role": .string("user"), "text": .string("Hi"),
                                                                       "at": .int(1_797_600_000)])]), "more": .bool(false)]))
            case "guest.chats":
                return Self.ok(opened, .obj(["chats": .array([.obj(["id": .string("c_mine"), "title": .string("Trip"),
                    "updated_at": .int(1_797_600_000), "started_by": .obj(["id": .string("g_mei"), "name": .string("Mei")]), "mine": .bool(true)])])]))
            default: return []
            }
        })
        session.start()
        defer { session.stop() }
        let chat = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: "c_mine", isShared: nil, now: { clock.now })
        await chat.load()
        chat.learnWhoStartedIt()
        await chat.asking?.value
        XCTAssertEqual(chat.shared, false)
        XCTAssertTrue(chat.messages.isEmpty)
        answers = true
        await chat.tick()
        XCTAssertTrue(chat.messages.isEmpty, "not every second")
        clock.advance(31)
        await chat.tick()
        XCTAssertEqual(chat.messages.map(\.text), ["Hi"])
        // Read once: a chat of one's own isn't read again by the clock.
        let reads = mailbox.sent.filter { $0.opened.kind == "guest.page" }.count
        clock.advance(31)
        await chat.tick()
        XCTAssertEqual(mailbox.sent.filter { $0.opened.kind == "guest.page" }.count, reads)
    }

    /// A change overtaken by a newer list, with another refused in between: the list read after both takes the words away.
    @MainActor
    func testAnOvertakenChangeReadsAListThatTakesAnOlderRefusalAway() async throws {
        let rows = [Self.reminderRow(), Self.reminderRow(id: "fedcba9876543210", text: "Water the plants")]
        let (model, session, mailbox, _, _) = try remindersFixture(respond: { opened in
            switch opened.body["do"]?.string {
            case "pause": return []
            case "delete": return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("past")]))]
            default: return Self.remindersOK(opened, rows)
            }
        })
        session.start()
        defer { session.stop() }
        await model.load()
        let one = try XCTUnwrap(model.reminders.first), two = try XCTUnwrap(model.reminders.last)
        let pausing = Task { await model.pause(one) }
        try await waitUntil { mailbox.kinds.count == 2 }
        let asked = try XCTUnwrap(mailbox.sent.last?.opened)
        await model.load()
        _ = await model.delete(two)
        XCTAssertEqual(model.actionError, "That reminder's time has passed.")
        for (kind, body) in Self.remindersOK(asked, rows) { try mailbox.deliver(kind: kind, body: body, link: asked.link) }
        let paused = await pausing.value
        XCTAssertTrue(paused)
        XCTAssertNil(model.actionError)
        XCTAssertEqual(mailbox.kinds.count, 5, "read again after both")
    }

    func testRepeatWordsAndArrivalWords() {
        let locale = Locale(identifier: "en_US")
        func repeatText(_ unit: GuestReminderRow.Repeat.Unit, interval: Int, days: [Int]? = nil) -> String? {
            GuestReminders.repeatText(GuestReminderRow.Repeat(unit: unit, interval: interval, days: days),
                                      locale: locale, language: .source)
        }
        XCTAssertEqual(repeatText(.hour, interval: 1), "Every hour")
        XCTAssertEqual(repeatText(.hour, interval: 3), "Every 3 hours")
        XCTAssertEqual(repeatText(.day, interval: 1), "Every day")
        XCTAssertEqual(repeatText(.day, interval: 2), "Every 2 days")
        XCTAssertEqual(repeatText(.week, interval: 1, days: [0, 1, 2, 3, 4]), "Every weekday")
        XCTAssertEqual(repeatText(.week, interval: 1), "Every week")
        XCTAssertEqual(repeatText(.week, interval: 2, days: [1, 4]), "Every 2 weeks on Tue, Fri")
        XCTAssertEqual(repeatText(.week, interval: 1, days: [1, 4]), "Every week on Tue, Fri")
        XCTAssertEqual(repeatText(.month, interval: 1), "Every month")
        XCTAssertEqual(repeatText(.month, interval: 2), "Every 2 months")
        XCTAssertEqual(repeatText(.year, interval: 1), "Every year")
        XCTAssertEqual(repeatText(.year, interval: 2), "Every 2 years")
        XCTAssertEqual(repeatText(.other("fortnight"), interval: 2), "Repeats")

        XCTAssertEqual(GuestReminders.howText(.notification, language: .source), "Notification")
        XCTAssertEqual(GuestReminders.howText(.message, language: .source), "Notification and message")
        XCTAssertEqual(GuestReminders.howText(.other("sound"), language: .source), "Reminder")
    }

    func testTodayTomorrowAndHomeWordsInAFixedLocaleAndCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let locale = Locale(identifier: "en_US")
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12, minute: 0)))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 17, minute: 0)))
        let tomorrow = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 17, minute: 0)))
        let later = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 17, minute: 0)))

        func normalized(_ text: String) -> String {
            text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        func timeText(_ date: Date) -> String {
            normalized(GuestReminders.timeText(for: date, now: now, locale: locale, calendar: calendar, language: .source))
        }
        XCTAssertEqual(timeText(today), "Today, 5:00 PM")
        XCTAssertEqual(timeText(tomorrow), "Tomorrow, 5:00 PM")
        let laterText = timeText(later)
        XCTAssertFalse(laterText.hasPrefix("Today"))
        XCTAssertFalse(laterText.hasPrefix("Tomorrow"))
        XCTAssertTrue(laterText.contains("Dec"), laterText)
        XCTAssertTrue(laterText.contains("5:00 PM"), laterText)

        let rowToday = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow(
            text: "Pick up the kids", at: Int(today.timeIntervalSince1970))))
        let subtitle = normalized(GuestReminders.homeSubtitle(reminders: [rowToday], now: now, locale: locale,
                                                               calendar: calendar, botName: "Furina", language: .source))
        XCTAssertEqual(subtitle, "Pick up the kids · Today, 5:00 PM")
        XCTAssertEqual(normalized(GuestReminders.homeSubtitle(reminders: [], now: now, locale: locale, calendar: calendar,
                                                              botName: "Furina", language: .source)),
                       "Ask Furina to remind you of something")

        // A row paused with no `at` shows its wall clock `start` in its own zone.
        let paused = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow(at: nil, zone: "America/New_York",
                                                                          start: "2026-12-25T17:00", paused: true)))
        let pausedDate = try XCTUnwrap(GuestReminders.date(for: paused))
        XCTAssertEqual(pausedDate, today)
        func whenText(_ row: GuestReminderRow) -> String? {
            GuestReminders.whenText(for: row, now: now, locale: locale, calendar: calendar, language: .source).map(normalized)
        }
        XCTAssertEqual(whenText(paused), "Today, 5:00 PM")
        // One that repeats says its time of day, not the date it first came months ago.
        let pausedDaily = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow(
            at: nil, start: "2026-08-01T17:00", repeatJSON: .obj(["unit": .string("day"), "interval": .int(1)]), paused: true)))
        XCTAssertEqual(try XCTUnwrap(whenText(pausedDaily)).contains("5:00 PM"), true)
        XCTAssertEqual(try XCTUnwrap(whenText(pausedDaily)).contains("Aug"), false)
        let nextYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 12, day: 30, hour: 17, minute: 0)))
        XCTAssertTrue(timeText(nextYear).contains("2027"), timeText(nextYear))
    }
}
