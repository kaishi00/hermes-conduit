import XCTest
@testable import Conduit

/// Preferences shared through the plugin (#1089). Its own class, so a PR
/// that edits these tests runs exactly them in smoke.
final class SyncedPreferencesTests: XCTestCase {
    private final class SyncedBox {
        var values: [String: Any] = [:]
        var holds = false

        func slot(_ key: String, merge: SyncedPreferenceSlot.Merge = .replace) -> SyncedPreferenceSlot {
            SyncedPreferenceSlot(
                key: key,
                read: { self.values[key] },
                write: { self.values[key] = $0 },
                merge: merge,
                canApply: { !self.holds }
            )
        }
    }

    private func syncedDefaults() -> UserDefaults {
        let name = "SyncedPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testSyncedFirstSyncTakesHostValuesAndFillsWhatHostLacks() {
        let box = SyncedBox()
        box.values = ["app.accent": "green", "app.haptics": false]
        let slots = [box.slot("app.accent"), box.slot("app.haptics"), box.slot("app.chat_text_size")]
        let host: [String: Any] = ["app.accent": "violet", "app.chat_text_size": 3]

        let changes = SyncedPreferencesEngine.changes(slots: slots, ledger: nil, host: host, start: .useHost)
        XCTAssertEqual(Set(changes.keys), ["app.haptics"])

        let entry = SyncedPreferencesEngine.apply(host: host.merging(changes) { $1 }, slots: slots,
                                                  uploaded: Set(changes.keys), ledger: nil)
        XCTAssertEqual(box.values["app.accent"] as? String, "violet")
        XCTAssertEqual(box.values["app.chat_text_size"] as? Int, 3)
        XCTAssertEqual(box.values["app.haptics"] as? Bool, false)
        XCTAssertEqual(entry.lastLocal["app.accent"], "\"violet\"")
    }

    func testSyncedUseDeviceUploadsEverythingAndClearsDefaults() {
        let box = SyncedBox()
        box.values = ["app.accent": "green"]
        let slots = [box.slot("app.accent"), box.slot("app.haptics")]
        let changes = SyncedPreferencesEngine.changes(slots: slots, ledger: nil, host: ["app.haptics": false], start: .useDevice)
        XCTAssertEqual(changes["app.accent"] as? String, "green")
        XCTAssertTrue(changes["app.haptics"] is NSNull)
    }

    func testSyncedLaterSyncUploadsOnlyWhatChangedHere() {
        let box = SyncedBox()
        box.values = ["app.accent": "green", "app.haptics": true]
        let slots = [box.slot("app.accent"), box.slot("app.haptics")]
        let ledger = SyncedPreferencesEngine.apply(host: box.values, slots: slots, uploaded: [], ledger: nil)
        XCTAssertTrue(SyncedPreferencesEngine.changes(slots: slots, ledger: ledger, host: nil, start: .useHost).isEmpty)

        box.values["app.haptics"] = false
        box.values["app.accent"] = nil
        let changes = SyncedPreferencesEngine.changes(slots: slots, ledger: ledger, host: nil, start: .useHost)
        XCTAssertEqual(changes["app.haptics"] as? Bool, false)
        XCTAssertTrue(changes["app.accent"] is NSNull)
    }

    func testSyncedHostChangesApplyExceptJustUploadedAndHeldKeys() {
        let box = SyncedBox()
        box.values = ["app.accent": "green", "voice.preferences": ["tone": "calm"]]
        let accent = box.slot("app.accent")
        let voice = box.slot("voice.preferences")
        let ledger = SyncedPreferencesEngine.apply(host: box.values, slots: [accent, voice], uploaded: [], ledger: nil)

        box.holds = true
        let host: [String: Any] = ["app.accent": "violet", "voice.preferences": ["tone": "lively"]]
        let entry = SyncedPreferencesEngine.apply(host: host, slots: [accent, voice], uploaded: ["app.accent"], ledger: ledger)
        XCTAssertEqual(box.values["app.accent"] as? String, "green")
        XCTAssertEqual((box.values["voice.preferences"] as? [String: String])?["tone"], "calm")
        // Held back, not changed here: the next sync tries again, uploads nothing.
        XCTAssertTrue(SyncedPreferencesEngine.changes(slots: [voice], ledger: entry, host: nil, start: .useHost).isEmpty)
        XCTAssertEqual(entry.held, ["voice.preferences"])

        box.holds = false
        let released = SyncedPreferencesEngine.apply(host: host, slots: [voice], uploaded: [], ledger: entry)
        XCTAssertEqual((box.values["voice.preferences"] as? [String: String])?["tone"], "lively")
        XCTAssertNil(released.held)
    }

    func testSyncedChangeWhileTheRequestIsOutIsKeptAndUploadedNext() {
        let box = SyncedBox()
        box.values = ["app.text": 2, "app.accent": "green"]
        let text = box.slot("app.text")
        let accent = box.slot("app.accent")
        let ledger = SyncedPreferencesEngine.apply(host: box.values, slots: [text, accent], uploaded: [], ledger: nil)

        box.values["app.text"] = 3
        let before = SyncedPreferencesEngine.snapshot([text, accent])
        let changes = SyncedPreferencesEngine.changes(slots: [text, accent], ledger: ledger, host: nil, start: .useHost)
        XCTAssertEqual(changes["app.text"] as? Int, 3)
        // Changed again, and the accent too, while the request was out.
        box.values["app.text"] = 4
        box.values["app.accent"] = "violet"
        let entry = SyncedPreferencesEngine.apply(host: ["app.text": 3, "app.accent": "green"], slots: [text, accent],
                                                  uploaded: Set(changes.keys), ledger: ledger, before: before)
        XCTAssertEqual(box.values["app.text"] as? Int, 4)
        XCTAssertEqual(box.values["app.accent"] as? String, "violet")
        let next = SyncedPreferencesEngine.changes(slots: [text, accent], ledger: entry, host: nil, start: .useHost)
        XCTAssertEqual(next["app.text"] as? Int, 4)
        XCTAssertEqual(next["app.accent"] as? String, "violet")
    }

    func testSyncedHostClearingAKeyGoesBackToTheDefault() {
        let box = SyncedBox()
        box.values = ["app.accent": "green"]
        SyncedPreferencesEngine.apply(host: [:], slots: [box.slot("app.accent")], uploaded: [], ledger: SyncedPreferencesLedgerEntry())
        XCTAssertNil(box.values["app.accent"])
    }

    func testSyncedDashboardsOnlyGrowAndARemovalHereSticks() {
        let box = SyncedBox()
        box.values = ["app.dashboards": ["https://a", "https://b"]]
        let slot = box.slot("app.dashboards", merge: .addOnly)
        var ledger = SyncedPreferencesEngine.apply(host: ["app.dashboards": ["https://a", "https://b"]], slots: [slot],
                                                   uploaded: [], ledger: nil)

        // Another device added c and removed b.
        ledger = SyncedPreferencesEngine.apply(host: ["app.dashboards": ["https://a", "https://c"]], slots: [slot],
                                               uploaded: [], ledger: ledger)
        XCTAssertEqual(box.values["app.dashboards"] as? [String], ["https://a", "https://b", "https://c"])

        // Removed here: the host still listing it doesn't bring it back.
        box.values["app.dashboards"] = ["https://a", "https://c"]
        let changes = SyncedPreferencesEngine.changes(slots: [slot], ledger: ledger, host: nil, start: .useHost)
        XCTAssertEqual(changes["app.dashboards"] as? [String], ["https://a", "https://c"])
        ledger = SyncedPreferencesEngine.apply(host: ["app.dashboards": ["https://a", "https://b", "https://c"]],
                                               slots: [slot], uploaded: [], ledger: ledger)
        XCTAssertEqual(box.values["app.dashboards"] as? [String], ["https://a", "https://c"])
    }

    func testSyncedHostValuesSkipNullsAndMalformedEntries() {
        let response: [String: Any] = ["values": [
            "app.accent": ["value": "violet", "at": 1.0],
            "app.haptics": ["value": NSNull()],
            "app.bad": "not an entry",
        ]]
        let values = SyncedPreferencesEngine.hostValues(response)
        XCTAssertEqual(values.map { Set($0.keys) }, ["app.accent"])
        // Not the plugin's answer: never an empty host.
        XCTAssertNil(SyncedPreferencesEngine.hostValues(["ok": true]))
        XCTAssertEqual(SyncedPreferencesEngine.hostValues(["values": [String: Any]()])?.isEmpty, true)
    }

    func testSyncedDefaultsSlotsRoundTripEachKind() {
        let defaults = syncedDefaults()
        defaults.set(true, forKey: "b")
        defaults.set(3, forKey: "i")
        defaults.set(1.25, forKey: "d")
        defaults.set("violet", forKey: "s")
        defaults.set(["one", "two"], forKey: "l")
        defaults.set(try! JSONSerialization.data(withJSONObject: [["title": "Home"]]), forKey: "j")
        let slots: [(SyncedPreferenceSlot.Kind, String)] = [(.bool, "b"), (.int, "i"), (.double, "d"), (.string, "s"), (.strings, "l"), (.json, "j")]
        for (kind, key) in slots {
            let slot = SyncedPreferenceSlot.defaults(key, key, kind, in: defaults)
            let read = slot.read()
            XCTAssertNotNil(read, key)
            // Through JSON, as the host returns it.
            let wire = try! JSONSerialization.jsonObject(
                with: JSONSerialization.data(withJSONObject: ["v": read!]), options: []) as! [String: Any]
            slot.write(wire["v"])
            XCTAssertEqual(SyncedPreferencesEngine.canonical(slot.read()), SyncedPreferencesEngine.canonical(read), key)
            slot.write(nil)
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }

    @MainActor
    func testSyncedLedgerIsKeptPerScope() {
        let controller = SyncedPreferencesController(defaults: syncedDefaults())
        XCTAssertFalse(controller.isEnabled)
        controller.setLedger(SyncedPreferencesLedgerEntry(lastLocal: ["app.accent": "\"violet\""]), for: "a|default")
        XCTAssertEqual(controller.ledger(for: "a|default")?.lastLocal["app.accent"], "\"violet\"")
        XCTAssertNil(controller.ledger(for: "a|work"))
        controller.setLedger(SyncedPreferencesLedgerEntry(), for: "gone|default")
        controller.keepLedgers(dashboardIDs: ["a"])
        XCTAssertNotNil(controller.ledger(for: "a|default"))
        XCTAssertNil(controller.ledger(for: "gone|default"))
        XCTAssertTrue(controller.begin())
        XCTAssertFalse(controller.begin(.useDevice))
        XCTAssertFalse(controller.begin())
        // A copy asked for meanwhile isn't lost to a later ordinary sync.
        XCTAssertEqual(controller.end(), .useDevice)
        XCTAssertTrue(controller.begin())
        XCTAssertNil(controller.end())
    }

    @MainActor
    func testSyncedHeldValueSyncsOnceTheCallEnds() async {
        let controller = SyncedPreferencesController(defaults: syncedDefaults())
        controller.setEnabled(true)
        var held = true
        let synced = expectation(description: "synced after release")
        controller.syncWhenReleased(interval: .milliseconds(10), isHeld: { held }) { synced.fulfill() }
        try? await Task.sleep(for: .milliseconds(50))
        held = false
        await fulfillment(of: [synced], timeout: 5)
    }

    /// A UserDefaults write off the main thread must not wait for main:
    /// with the observer on `queue: .main`, a main thread waiting on that
    /// writer (SessionPresentationCache.waitForPendingWrites) hung until
    /// the test allowance (Nightly 2026-10-22).
    @MainActor
    func testSyncedBackgroundWriteNeverWaitsForTheMainThread() async {
        let defaults = syncedDefaults()
        let controller = SyncedPreferencesController(defaults: defaults)
        controller.setEnabled(true)
        controller.debounce = .milliseconds(10)
        let uploaded = expectation(description: "the write still uploads")
        uploaded.assertForOverFulfill = false
        controller.observeLocalChanges { uploaded.fulfill() }

        let written = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defaults.set("x", forKey: "SyncedPreferencesTests.background")
            written.signal()
        }
        XCTAssertEqual(written.wait(timeout: .now() + 5), .success,
                       "the background write blocked on the main thread")
        await fulfillment(of: [uploaded], timeout: 10)
    }

    /// Issue 4370: a first sync with the host keeps this device's order and
    /// appends names only the host's copy has, without duplicates.
    func testSyncedFirstSyncAppendsHostOnlyOrderNamesAndKeepsLocalOrder() {
        let box = SyncedBox()
        box.values["bots.order"] = ["b", "a"]
        let slot = box.slot("bots.order", merge: .appendHostNames)
        let host: [String: Any] = ["bots.order": ["c", "a", "c", "d"]]

        let entry = SyncedPreferencesEngine.apply(host: host, slots: [slot], uploaded: [], ledger: nil)

        XCTAssertEqual(box.values["bots.order"] as? [String], ["b", "a", "c", "d"])
        // The host's PUT answer didn't carry the merge, so the key stays owed:
        // the next sync uploads it rather than treating it as clean.
        XCTAssertNil(entry.lastLocal["bots.order"])

        // After the first sync the host's value wins when this device hasn't
        // changed its copy: a later reorder, sort change or removed name lands.
        let before = SyncedPreferencesEngine.snapshot([slot])
        let again = SyncedPreferencesEngine.apply(
            host: ["bots.order": ["a", "b"]], slots: [slot], uploaded: [], ledger: entry, before: before
        )
        XCTAssertEqual(box.values["bots.order"] as? [String], ["a", "b"])
        XCTAssertEqual(again.lastLocal["bots.order"], "[\"a\",\"b\"]")
    }

    /// The merged order from a first sync's upload is kept on this device too.
    func testSyncedFirstSyncUploadAppliesMergedOrderLocally() {
        let box = SyncedBox()
        box.values["bots.order"] = ["b", "a"]
        let slot = box.slot("bots.order", merge: .appendHostNames)
        let before = SyncedPreferencesEngine.snapshot([slot])
        let changes = SyncedPreferencesEngine.changes(
            slots: [slot], ledger: nil, host: ["bots.order": ["c", "a"]], start: .useHost
        )
        XCTAssertEqual(changes["bots.order"] as? [String], ["b", "a", "c"])

        let entry = SyncedPreferencesEngine.apply(
            host: ["bots.order": ["b", "a", "c"]], slots: [slot], uploaded: Set(changes.keys),
            ledger: nil, before: before
        )
        XCTAssertEqual(box.values["bots.order"] as? [String], ["b", "a", "c"])
        XCTAssertEqual(entry.lastLocal["bots.order"], "[\"b\",\"a\",\"c\"]")
    }

    /// A later sync takes the host's project sort and removed category names.
    func testSyncedLaterSyncTakesHostProjectSortAndRemovedNames() {
        let box = SyncedBox()
        box.values["projects.order"] = ["sort": "custom", "order": ["p1", "p2"]]
        let slot = box.slot("projects.order", merge: .appendHostNames)
        let first = SyncedPreferencesEngine.apply(
            host: ["projects.order": ["sort": "custom", "order": ["p1", "p2"]]],
            slots: [slot], uploaded: [], ledger: nil
        )
        let before = SyncedPreferencesEngine.snapshot([slot])
        SyncedPreferencesEngine.apply(
            host: ["projects.order": ["sort": "name", "order": ["p2"]]],
            slots: [slot], uploaded: [], ledger: first, before: before
        )
        let value = box.values["projects.order"] as? [String: Any]
        XCTAssertEqual(value?["sort"] as? String, "name")
        XCTAssertEqual(value?["order"] as? [String], ["p2"])
    }

    /// The first sync uploads the merged order so the host's copy settles
    /// on this device's names plus the host's extra ones (issue 4370).
    func testSyncedFirstSyncUploadsMergedOrder() {
        let box = SyncedBox()
        box.values["bots.order"] = ["b", "a"]
        let slot = box.slot("bots.order", merge: .appendHostNames)
        let host: [String: Any] = ["bots.order": ["c", "a"]]

        let changes = SyncedPreferencesEngine.changes(slots: [slot], ledger: nil, host: host, start: .useHost)
        XCTAssertEqual(changes["bots.order"] as? [String], ["b", "a", "c"])

        // The phone's order still goes over when the host names the same
        // bots in another order; the host copy settles on the merge.
        box.values["bots.order"] = ["c", "b", "a"]
        let settled = SyncedPreferencesEngine.changes(slots: [slot], ledger: nil, host: ["bots.order": ["a", "b"]], start: .useHost)
        XCTAssertEqual(settled["bots.order"] as? [String], ["c", "b", "a"])
    }

    /// No local order (or an empty one) applies the host's value as before.
    func testSyncedAppendHostNamesUsesHostWhenLocalIsAbsent() {
        let absent = SyncedBox()
        let absentSlot = absent.slot("groups.order", merge: .appendHostNames)
        SyncedPreferencesEngine.apply(host: ["groups.order": ["room-2", "room-1"]],
                                      slots: [absentSlot], uploaded: [], ledger: nil)
        XCTAssertEqual(absent.values["groups.order"] as? [String], ["room-2", "room-1"])

        let empty = SyncedBox()
        empty.values["groups.order"] = [String]()
        let emptySlot = empty.slot("groups.order", merge: .appendHostNames)
        SyncedPreferencesEngine.apply(host: ["groups.order": ["room-1"]],
                                      slots: [emptySlot], uploaded: [], ledger: nil)
        XCTAssertEqual(empty.values["groups.order"] as? [String], ["room-1"])

        let localOnly = SyncedBox()
        localOnly.values["bots.order"] = ["b", "a"]
        let localOnlySlot = localOnly.slot("bots.order", merge: .appendHostNames)
        SyncedPreferencesEngine.apply(host: [:], slots: [localOnlySlot], uploaded: [], ledger: nil)
        XCTAssertEqual(localOnly.values["bots.order"] as? [String], ["b", "a"])
    }

    /// `projects.order` is a `{sort, order}` object: the device's sort and
    /// names stay, and only host names not listed here follow them.
    func testSyncedProjectOrderMergeKeepsLocalSortAndOrder() {
        let box = SyncedBox()
        box.values["projects.order"] = ["sort": "custom", "order": ["/srv/app", "/srv/work"]]
        let slot = box.slot("projects.order", merge: .appendHostNames)
        let host: [String: Any] = [
            "projects.order": [
                "sort": "name",
                "order": ["/srv/other", "/srv/work", "/srv/other", "/srv/new"],
            ],
        ]

        SyncedPreferencesEngine.apply(host: host, slots: [slot], uploaded: [], ledger: nil)

        let value = box.values["projects.order"] as? [String: Any]
        XCTAssertEqual(value?["sort"] as? String, "custom")
        XCTAssertEqual(value?["order"] as? [String], ["/srv/app", "/srv/work", "/srv/other", "/srv/new"])

        let absent = SyncedBox()
        let absentSlot = absent.slot("projects.order", merge: .appendHostNames)
        SyncedPreferencesEngine.apply(host: host, slots: [absentSlot], uploaded: [], ledger: nil)
        let applied = absent.values["projects.order"] as? [String: Any]
        XCTAssertEqual(applied?["sort"] as? String, "name")
        XCTAssertEqual(applied?["order"] as? [String], ["/srv/other", "/srv/work", "/srv/other", "/srv/new"])
    }

    /// The order slots that share #4370's first-sync bug opt into the merge;
    /// the room-category map stays .replace.
    @MainActor
    func testSyncedOrderSlotsOptIntoAppendHostNamesMerge() {
        let defaults = syncedDefaults()
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertEqual(appState.botOrderSlot.merge, .appendHostNames)
        XCTAssertEqual(appState.groupRoomOrderSlot.merge, .appendHostNames)
        XCTAssertEqual(appState.pinnedChatOrderSlot.merge, .appendHostNames)
        XCTAssertEqual(appState.botCategoryOrderSlot.merge, .appendHostNames)
        XCTAssertEqual(appState.projectOrderSlot.merge, .appendHostNames)
        XCTAssertEqual(appState.groupRoomCategoriesSlot.merge, .replace)
    }

    func testSyncedFirstSyncLocalEditDuringPutKeepsHostNamesAndOrder() {
        let box = SyncedBox()
        box.values["projects.order"] = ["sort": "name", "order": ["p1", "p2"]]
        let slot = box.slot("projects.order", merge: .appendHostNames)
        let before = SyncedPreferencesEngine.snapshot([slot])
        // The user switches to Custom and reorders while the first PUT is out.
        box.values["projects.order"] = ["sort": "custom", "order": ["p2", "p1"]]
        let entry = SyncedPreferencesEngine.apply(
            host: ["projects.order": ["sort": "name", "order": ["p3", "p1"]]],
            slots: [slot], uploaded: [], ledger: nil, before: before
        )
        let value = box.values["projects.order"] as? [String: Any]
        XCTAssertEqual(value?["sort"] as? String, "custom")
        XCTAssertEqual(value?["order"] as? [String], ["p2", "p1", "p3"])
        // Still owed: the next sync uploads the newer local sort/order + host name.
        let next = SyncedPreferencesEngine.changes(slots: [slot], ledger: entry, host: nil, start: .useHost)
        let nextValue = next["projects.order"] as? [String: Any]
        XCTAssertEqual(nextValue?["sort"] as? String, "custom")
        XCTAssertEqual(nextValue?["order"] as? [String], ["p2", "p1", "p3"])
    }

    func testSyncedFirstSyncResetToDefaultDuringPutStaysOwed() {
        let box = SyncedBox()
        box.values["projects.order"] = ["sort": "name", "order": ["p1"]]
        let slot = box.slot("projects.order", merge: .appendHostNames)
        let before = SyncedPreferencesEngine.snapshot([slot])
        // The user selects Recent (nil) while the first PUT is out.
        box.values["projects.order"] = nil
        let entry = SyncedPreferencesEngine.apply(
            host: ["projects.order": ["sort": "name", "order": ["p2"]]],
            slots: [slot], uploaded: [], ledger: nil, before: before
        )
        XCTAssertNil(box.values["projects.order"])
        XCTAssertTrue(SyncedPreferencesEngine.changes(slots: [slot], ledger: entry, host: nil, start: .useHost)["projects.order"] is NSNull)
    }

    func testSyncedFirstSyncNonUploadedMergeOwedWhenHostAnswerDiffers() {
        let box = SyncedBox()
        box.values["bots.order"] = ["b", "a"]
        let slot = box.slot("bots.order", merge: .appendHostNames)
        let entry = SyncedPreferencesEngine.apply(
            host: ["bots.order": ["a", "b", "c"]],
            slots: [slot], uploaded: [], ledger: nil
        )
        XCTAssertEqual(box.values["bots.order"] as? [String], ["b", "a", "c"])
        XCTAssertNil(entry.lastLocal["bots.order"])
        XCTAssertEqual(
            SyncedPreferencesEngine.changes(slots: [slot], ledger: entry, host: nil, start: .useHost)["bots.order"] as? [String],
            ["b", "a", "c"]
        )
    }
}
