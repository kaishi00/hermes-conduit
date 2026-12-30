//
//  HealthSyncTests.swift
//  ConduitTests
//
//  Health sharing: the sealing matches the
//  notifier's vector, nights are summarized by the fixed rule, batches keep
//  windows whole, and a pass sets up a key, sends sealed batches and moves
//  its cursors only after the host has taken them. Written as an extension
//  of an existing suite: the CI test planner is at capacity for new
//  XCTestCase classes.
//

import CryptoKit
import HealthKit
import XCTest
@testable import Conduit

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    // The notifier's tests/health_vector.json: both sides must agree.
    private static let vectorHostPublic = "j0DFrbaPJWJK5bIU6nZ6bslNgp09e14a0bpvPiE4KF8"
    private static let vectorDevicePrivate = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
    private static let vectorKid = "568703226d4ca837141b5eebba642b64"

    func testSealingMatchesTheNotifierVector() throws {
        let raw = try XCTUnwrap(NotificationE2E.base64URLDecoded(Self.vectorDevicePrivate))
        let device = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        XCTAssertEqual(NotificationE2E.base64URL(device.publicKey.rawRepresentation), "NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ")
        let hostPublic = try XCTUnwrap(NotificationE2E.base64URLDecoded(Self.vectorHostPublic))
        XCTAssertEqual(HealthSyncCrypto.keyID(devicePublic: device.publicKey.rawRepresentation, hostPublic: hostPublic), Self.vectorKid)

        let key = try HealthSyncCrypto.agree(devicePrivate: device, deviceID: "device-vector-1",
                                             hostPublicKey: Self.vectorHostPublic, kid: Self.vectorKid)
        XCTAssertEqual(key.key.map { String(format: "%02x", $0) }.joined(),
                       "b5b0006ac3d4b1ff1c5bc4d29245fbe723ea03ffdd9ee3a38b8458bef47c2332")

        let envelope = try HealthSyncCrypto.envelope(
            plaintext: Data(#"{"batch_id":"batch-vector-1"}"#.utf8), key: key,
            deviceID: "device-vector-1", batchID: "batch-vector-1",
            nonce: try ChaChaPoly.Nonce(data: Data(count: 12)))
        XCTAssertEqual(envelope["nonce"] as? String, "AAAAAAAAAAAAAAAA")
        XCTAssertEqual(envelope["ct"] as? String, "TcrUbI4YW2m833vWYhvn-tbMWAmZ4-XCdXzRzWT4wxEnlx8N7Z45UyvsHAt6")
        XCTAssertEqual(envelope["kid"] as? String, Self.vectorKid)

        XCTAssertThrowsError(try HealthSyncCrypto.agree(devicePrivate: device, deviceID: "device-vector-1",
                                                        hostPublicKey: Self.vectorHostPublic, kid: "0000"),
                             "An answer for another key is refused")
    }

    func testNightPicksTheWatchAndNamesTheMorning() throws {
        let calendar = Self.healthCalendar
        let watch = [
            sleepSegment("w1", .core, "2026-10-12T23:00:00Z", "2026-10-13T02:00:00Z", "Apple Watch", watch: true),
            sleepSegment("w2", .awake, "2026-10-13T02:00:00Z", "2026-10-13T02:10:00Z", "Apple Watch", watch: true),
            sleepSegment("w3", .deep, "2026-10-13T02:10:00Z", "2026-10-13T03:10:00Z", "Apple Watch", watch: true),
            sleepSegment("w4", .rem, "2026-10-13T03:10:00Z", "2026-10-13T06:10:00Z", "Apple Watch", watch: true),
        ]
        // More time asleep, but the Watch wins.
        let other = [sleepSegment("o1", .asleep, "2026-10-12T22:00:00Z", "2026-10-13T08:00:00Z", "Sleep App", watch: false)]
        let nights = HealthSleepNights.summaries(other + watch, calendar: calendar)
        let night = try XCTUnwrap(nights.first)
        XCTAssertEqual(nights.count, 1)
        XCTAssertEqual(night.date, "2026-10-13")
        XCTAssertEqual(night.source, "Apple Watch")
        XCTAssertEqual(night.data["asleep"], .number(420))
        XCTAssertEqual(night.data["deep"], .number(60))
        XCTAssertEqual(night.data["rem"], .number(180))
        XCTAssertEqual(night.data["core"], .number(180))
        XCTAssertEqual(night.data["awake"], .number(10))
        XCTAssertEqual(night.data["wake_count"], .number(1))
        XCTAssertEqual(night.data["in_bed"], .number(430), "No in-bed samples: first to last")
        XCTAssertEqual(night.data["bedtime"], .text("2026-10-12T23:00:00Z"))
        XCTAssertNil(night.data["unspecified"])

        // Without a Watch, the source with the most sleep.
        let phoneOnly = HealthSleepNights.summaries(
            other + [sleepSegment("p1", .asleep, "2026-10-13T00:00:00Z", "2026-10-13T05:00:00Z", "iPhone", watch: false)],
            calendar: calendar)
        XCTAssertEqual(phoneOnly.first?.source, "Sleep App")
        XCTAssertEqual(phoneOnly.first?.data["unspecified"], .number(600))

        // A nap after noon belongs to the next morning's night.
        XCTAssertEqual(HealthSleepNights.nightEnding(date("2026-10-13T13:00:00Z"), calendar: calendar), date("2026-10-14T00:00:00Z"))
        let window = HealthSleepNights.window(mornings: date("2026-10-10T00:00:00Z"), until: date("2026-10-13T00:00:00Z"), calendar: calendar)
        XCTAssertEqual(window.from, date("2026-10-09T12:00:00Z"))
        XCTAssertEqual(window.to, date("2026-10-12T12:00:00Z"))
    }

    func testBatchSplitKeepsWindowsWhole() {
        var batch = HealthBatch(computedAt: date("2026-10-13T12:00:00Z"), deviceName: "iPhone", timeZone: Self.healthCalendar.timeZone,
                                categories: [.activity], detailed: [])
        let bucket = HealthBucket(start: date("2026-10-13T00:00:00Z"), end: date("2026-10-13T01:00:00Z"), sum: 12)
        batch.windows = (0..<3).map { index in
            HealthWindow(metric: "steps", grain: .hour, unit: "count", from: date("2026-10-13T00:00:00Z"),
                         to: date("2026-10-14T00:00:00Z"), buckets: Array(repeating: bucket, count: 4 + index))
        }
        batch.deleted = ["a", "b"]
        let parts = batch.split(limit: 8)
        XCTAssertEqual(parts.map { $0.windows.map(\.buckets.count) }, [[4], [5], [6]], "Each window whole")
        XCTAssertEqual(parts.flatMap(\.deleted), ["a", "b"])
        XCTAssertTrue(parts.allSatisfy { $0.itemCount <= 8 })
        // Every part says which voice modes may read health, an empty list included.
        XCTAssertTrue(parts.allSatisfy { ($0.json()["voice_readers"] as? [String]) == [] })
        batch.voiceReaders = ["gpt-live"]
        XCTAssertTrue(batch.split(limit: 8).allSatisfy { ($0.json()["voice_readers"] as? [String]) == ["gpt-live"] })

        let json = parts[0].json()
        XCTAssertEqual(json["categories"] as? [String], ["activity"])
        let window = (json["windows"] as? [[String: Any]])?.first
        XCTAssertEqual(window?["from"] as? String, "2026-10-13T00:00:00Z")
        XCTAssertEqual((window?["buckets"] as? [[String: Any]])?.first?["sum"] as? Double, 12)
    }

    func testPassSetsUpAKeySendsSealedBatchesAndMovesItsCursors() async throws {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: source)
        let preferences = healthPreferences(history: .days30)

        let outcome = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertEqual(host.keyRequests, 1)
        XCTAssertFalse(host.batches.isEmpty)
        // Every batch opens with the agreed key, so only the host reads it.
        XCTAssertTrue(host.batches.allSatisfy { ($0["windows"] as? [[String: Any]]) != nil })
        let metrics = Set(host.batches.flatMap { ($0["windows"] as? [[String: Any]] ?? []).compactMap { $0["metric"] as? String } })
        XCTAssertTrue(metrics.contains("steps"))
        XCTAssertTrue(metrics.contains("sleep"))
        XCTAssertFalse(metrics.contains("heart_rate"), "Only the categories turned on")
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All 30 days are in")
        XCTAssertEqual(engine.state.anchors["workouts"], Data("w-anchor".utf8))
        XCTAssertNil(engine.state.anchors["samples.steps"], "No raw readings without detailed readings")
        XCTAssertNotNil(engine.state.lastSync)
        // A page fills a batch, so a long history takes as few uploads as it can (notifier issue 975).
        XCTAssertEqual(Set(source.limits), [HealthSyncLimits.maxItemsPerBatch])

        // The next pass reuses the key.
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.keyRequests, 1)

        // A host that lost the key asks for a new one next time.
        host.forgetKey()
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.keyRequests, 2)
    }

    func testAWorkoutTheHostCantKeepStaysOffTheBatch() async throws {
        // Issue 555: one that ends before it starts, or runs past a week,
        // made an older plugin refuse the whole batch and pause sync.
        let source = FakeHealthSource()
        source.withUnusableWorkouts = true
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: source)

        let outcome = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture,
                                        request: host.handle)
        XCTAssertEqual(outcome, .synced)
        let sent = host.batches.flatMap { ($0["events"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        XCTAssertEqual(sent, ["W1"])
        XCTAssertEqual(engine.state.anchors["workouts"], Data("w-anchor".utf8), "Moves past them all the same")
    }

    func testOtherProfilesGoesWithEveryUploadAndAChangeReachesTheHostAlone() async throws {
        let host = FakeHealthHost()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("health-sync-\(UUID().uuidString)", isDirectory: true)
        let engine = makeHealthEngine(source: FakeHealthSource(), folder: folder)
        let stateFile = HealthSyncStateStore(url: folder.appendingPathComponent("state.json"))
        var preferences = healthPreferences(history: .days30)
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(host.batches.allSatisfy { $0["other_profiles"] as? Bool == false })
        var before = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        let quiet = host.batches.count - before

        preferences.otherProfiles = true
        before = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertGreaterThan(host.batches.count - before, quiet, "Turning it on reaches the host with nothing new")
        XCTAssertEqual(host.batches.last?["other_profiles"] as? Bool, true)
        XCTAssertEqual(engine.state.sentOtherProfiles, true)
        before = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count - before, quiet, "Once the host has it, nothing more goes for it")

        // Turned off, but the host's answer is lost: whether it took it is
        // unknown, so the next pass sends it again with nothing new.
        preferences.otherProfiles = false
        host.loseAnswers = true
        // Unknown on disk before the upload goes, so an app closed while it
        // waits relaunches knowing it too.
        var choiceOnDiskWhileSending: [Bool?] = []
        host.onIngest = { choiceOnDiskWhileSending.append(stateFile.loadIfReadable()?.sentOtherProfiles) }
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        host.onIngest = nil
        XCTAssertEqual(host.batches.last?["other_profiles"] as? Bool, false)
        XCTAssertNil(engine.state.sentOtherProfiles)
        XCTAssertFalse(choiceOnDiskWhileSending.isEmpty)
        XCTAssertTrue(choiceOnDiskWhileSending.allSatisfy { $0 == nil }, "Cleared and written before the upload went")
        XCTAssertNotNil(stateFile.loadIfReadable())
        XCTAssertNil(stateFile.loadIfReadable()?.sentOtherProfiles, "A relaunch reads it as unknown")
        host.loseAnswers = false
        before = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertGreaterThan(host.batches.count - before, quiet, "An unknown choice goes again")
        XCTAssertEqual(engine.state.sentOtherProfiles, false)

        // The windows the host holds don't change with it, so none goes again.
        var batch = HealthBatch(computedAt: Date(timeIntervalSince1970: 1_760_000_000), deviceName: "iPhone",
                                timeZone: TimeZone(identifier: "UTC")!, categories: [.activity], detailed: [])
        batch.windows = [HealthWindow(metric: "steps", grain: .day, unit: "count",
                                      from: Date(timeIntervalSince1970: 1_760_000_000),
                                      to: Date(timeIntervalSince1970: 1_760_086_400), buckets: [])]
        let prints = batch.windowPrints().map(\.hash)
        batch.otherProfiles = true
        XCTAssertEqual(batch.windowPrints().map(\.hash), prints)

        // The voice modes that may read health: a change goes before any
        // health read, so a locked phone still takes a revoked mode back.
        let source = FakeHealthSource()
        let readers = makeHealthEngine(source: source)
        var voice = healthPreferences(history: .days30)
        voice.voiceReaders = ["gpt-live"]
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(readers.state.sentVoiceReaders, ["gpt-live"])
        voice.voiceReaders = nil
        source.locked = true
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.last?["voice_readers"] as? [String], [])
        XCTAssertEqual(readers.state.sentVoiceReaders, [])
        // A change whose answer is lost is unknown, and goes again.
        source.locked = false
        voice.voiceReaders = ["grok-live"]
        host.loseAnswers = true
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertNil(readers.state.sentVoiceReaders)
        XCTAssertEqual(readers.state.voiceReadersInDoubt, true)
        // Even on a locked phone, before any health read.
        host.loseAnswers = false
        source.locked = true
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.last?["voice_readers"] as? [String], ["grok-live"])
        XCTAssertEqual(readers.state.sentVoiceReaders, ["grok-live"])
        XCTAssertNil(readers.state.voiceReadersInDoubt)

        // A new store on the host, or a new key, starts its copy over: what
        // it was sent is forgotten, and the next upload's lost answer leaves
        // the list in doubt.
        source.locked = false
        host.generation = "g2"
        host.loseAnswers = true
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertNil(readers.state.sentVoiceReaders, "A new store forgets what the old one had")
        XCTAssertEqual(readers.state.voiceReadersInDoubt, true)
        host.loseAnswers = false
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(readers.state.sentVoiceReaders, ["grok-live"])
        host.forgetKey()
        host.loseAnswers = true
        _ = await readers.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertNil(readers.state.sentVoiceReaders, "A new key forgets it too")
        XCTAssertEqual(readers.state.voiceReadersInDoubt, true)
        host.loseAnswers = false

        // The very first upload carrying the list, its answer lost: in doubt
        // as well, so the next pass sends it first, even on a locked phone.
        let firstSource = FakeHealthSource()
        let first = makeHealthEngine(source: firstSource)
        voice.voiceReaders = ["gpt-live"]
        host.loseAnswers = true
        _ = await first.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertNil(first.state.sentVoiceReaders)
        XCTAssertEqual(first.state.voiceReadersInDoubt, true, "A first send whose answer was lost is unknown")
        host.loseAnswers = false
        firstSource.locked = true
        _ = await first.sync(preferences: voice, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.last?["voice_readers"] as? [String], ["gpt-live"])
        XCTAssertEqual(first.state.sentVoiceReaders, ["gpt-live"])
        XCTAssertNil(first.state.voiceReadersInDoubt)
    }

    func testRecentDaysSendOnlyTheWindowsThatChanged() async throws {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        var now = Self.healthDate("2026-10-13T12:00:00Z")
        let engine = makeHealthEngine(source: source, now: { now })
        let preferences = healthPreferences(history: .days30)
        func windows(since count: Int) -> [String] {
            host.batches.dropFirst(count).flatMap { ($0["windows"] as? [[String: Any]] ?? []).map {
                "\($0["metric"] as? String ?? "")/\($0["grain"] as? String ?? "")"
            } }
        }

        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.recentWholeAt, now)
        XCTAssertFalse(engine.state.recentWindows?.isEmpty ?? true)

        // Nothing changed in Apple Health: nothing goes.
        var sent = host.batches.count
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent)

        // New steps: only the steps windows go again.
        source.sums[.steps] = 250
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(windows(since: sent), ["steps/day", "steps/hour"])

        // The host kept a newer computation of some window: those go again.
        source.sums[.steps] = 300
        host.staleWindows = 1
        sent = host.batches.count
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(windows(since: sent), ["steps/day", "steps/hour"])
        host.staleWindows = 0
        sent = host.batches.count
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(windows(since: sent), ["steps/day", "steps/hour"], "Not taken, so sent again")
        sent = host.batches.count
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent)

        // Nothing new for a quarter hour: an empty upload, so the host
        // knows this phone still shares.
        now += ContextUploadPolicy.healthKeepalive
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(host.batches.count, sent + 1)
        XCTAssertEqual((host.batches.last?["windows"] as? [Any])?.count, 0)
        XCTAssertEqual(host.batches.last?["categories"] as? [String], ["activity", "sleep", "workouts"])
        sent = host.batches.count

        // Low Data Mode: still only what changed, even past six hours (and
        // the empty upload that says so).
        now += ContextUploadPolicy.healthWholeResend
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture,
                              options: HealthPassOptions(lowData: true), request: host.handle)
        XCTAssertEqual(host.batches.count, sent + 1)
        XCTAssertTrue(windows(since: sent).isEmpty)
        sent = host.batches.count

        // Otherwise every six hours, and on Sync now, everything goes again.
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        let whole = windows(since: sent)
        XCTAssertTrue(whole.contains("steps/day") && whole.contains("sleep/night") && whole.count > 2, "\(whole)")
        sent = host.batches.count
        now += 60
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture,
                              options: HealthPassOptions(resendRecent: true), request: host.handle)
        XCTAssertEqual(windows(since: sent).count, whole.count)

        // Another choice of what's shared: every window again.
        sent = host.batches.count
        var fewer = preferences
        fewer.categories = [.activity, .workouts]
        now += 60
        _ = await engine.sync(preferences: fewer, deadline: .distantFuture, request: host.handle)
        XCTAssertFalse(windows(since: sent).isEmpty)
        XCTAssertFalse(windows(since: sent).contains("sleep/night"))

        // A host that lost the key starts over: everything goes.
        sent = host.batches.count
        host.forgetKey()
        now += 60
        _ = await engine.sync(preferences: fewer, deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(windows(since: sent).contains("steps/hour"))
    }

    func testACategoryTurnedOnLaterGetsItsHistory() async throws {
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        func windows(since count: Int, _ kind: String) -> Int {
            host.batches.dropFirst(count).flatMap { $0["windows"] as? [[String: Any]] ?? [] }
                .filter { "\($0["metric"] as? String ?? "")/\($0["grain"] as? String ?? "")" == kind }.count
        }
        var preferences = healthPreferences(history: .days30)
        preferences.categories = [.activity, .workouts]
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)
        XCTAssertEqual(windows(since: 0, "sleep/night"), 0)

        // Sleep on: its older nights go too, not just the recent days.
        var sent = host.batches.count
        preferences.categories = [.activity, .sleep, .workouts]
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertGreaterThan(windows(since: sent, "sleep/night"), 1, "The recent days and the history walked again")
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All 30 days are in again")

        // Sleep off: what stays on already has its history.
        sent = host.batches.count
        preferences.categories = [.activity, .workouts]
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(windows(since: sent, "steps/day"), 1, "Only the recent days go again")
        XCTAssertEqual(windows(since: sent, "sleep/night"), 0)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)
    }

    func testOnlyWhatTheHostKeepsGoesAndAPluginUpdateBringsTheRest() async throws {
        // An older plugin lists no metrics and refuses a whole batch over a
        // window of one it doesn't know (issue 3459).
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        func windows(since count: Int) -> [String] {
            host.batches.dropFirst(count).flatMap { $0["windows"] as? [[String: Any]] ?? [] }
                .map { "\($0["metric"] as? String ?? "")/\($0["grain"] as? String ?? "")" }
        }
        func events(since count: Int) -> [[String: Any]] {
            host.batches.dropFirst(count).flatMap { $0["events"] as? [[String: Any]] ?? [] }
        }
        var preferences = healthPreferences(history: .days30)
        preferences.categories = [.activity, .mobility, .cycle]
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(windows(since: 0).contains("steps/day"))
        XCTAssertFalse(windows(since: 0).contains { $0.hasPrefix("basal_energy/") || $0.hasPrefix("walking_steadiness/") })
        XCTAssertTrue(events(since: 0).isEmpty, "No period days to a host that doesn't keep them")
        XCTAssertNil(engine.state.anchors["cycle"])
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)

        // The plugin updated: the new metrics go, their history with them,
        // and the logged days of a period.
        host.metrics = HealthMetric.allCases.map(\.rawValue) + ["sleep", "workout", "menstrual_flow"]
        let sent = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertGreaterThan(windows(since: sent).filter { $0 == "basal_energy/day" }.count, 1,
                             "The recent days and the history walked again")
        XCTAssertTrue(windows(since: sent).contains("walking_steadiness/day"))
        let cycle = events(since: sent).filter { $0["kind"] as? String == "cycle" }
        XCTAssertEqual(cycle.first?["metric"] as? String, "menstrual_flow")
        XCTAssertEqual((cycle.first?["data"] as? [String: Any])?["flow"] as? String, "light")
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)
    }

    func testHistoryGoesAgainOnceHealthIsAskedForNewTypes() async throws {
        // A background pass read types Health hadn't been asked about yet as
        // empty; once asked on screen, their history is walked again, the
        // new types' event streams from the start too.
        let host = FakeHealthHost()
        host.metrics = HealthMetric.allCases.map(\.rawValue) + ["sleep", "workout", "menstrual_flow"]
        let engine = makeHealthEngine(source: FakeHealthSource())
        var preferences = healthPreferences(history: .days30)
        preferences.categories.insert(.cycle)
        preferences.detailed = [.activity]
        func events(since count: Int, _ kind: String) -> Int {
            host.batches.dropFirst(count).flatMap { $0["events"] as? [[String: Any]] ?? [] }
                .filter { $0["kind"] as? String == kind }.count
        }
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)
        XCTAssertEqual(events(since: 0, "cycle"), 1)
        XCTAssertNotNil(engine.state.anchors["cycle"])
        engine.walkHistoryAgain()
        XCTAssertNil(engine.state.anchors["cycle"], "A new type's stream reads from the start again")
        XCTAssertNil(engine.state.anchors["samples.basal_energy"])
        XCTAssertNotNil(engine.state.anchors["samples.steps"], "A kept metric's readings keep their place")
        XCTAssertNotNil(engine.state.anchors["workouts"], "Streams Health was asked for before keep their place")
        func stepDays(since count: Int) -> Int {
            host.batches.dropFirst(count).flatMap { $0["windows"] as? [[String: Any]] ?? [] }
                .filter { $0["metric"] as? String == "steps" && $0["grain"] as? String == "day" }.count
        }
        let sent = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        // The recent days went already and are unchanged; the fake answers
        // one bucket per range, so the history walked again is one window.
        XCTAssertEqual(stepDays(since: sent), 1, "The history walked again")
        XCTAssertEqual(events(since: sent, "cycle"), 1, "The period days read again")
        XCTAssertEqual(events(since: sent, "sample"), 1, "The new metric's readings read again")
        XCTAssertEqual(events(since: sent, "workout"), 0)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart)
        let again = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(stepDays(since: again), 0, "Without an ask, nothing walks again")
    }

    func testAnOlderPluginsHistoryStaysPutWhenHealthIsAsked() async throws {
        // An older plugin takes none of the new types: asking Health for them
        // doesn't send its whole history again.
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        let preferences = healthPreferences(history: .days30)
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        let walked = engine.state.backfilledMetrics
        XCTAssertNotNil(walked)
        engine.walkHistoryAgain()
        XCTAssertEqual(engine.state.backfilledMetrics, walked)
    }

    func testEveryMetricAndRecordIsAHealthKitTypeInItsUnit() {
        // Issue 3577: the types are built from their identifiers' raw values,
        // so a misspelt one would read nothing without a word. The simulator
        // runs the newest iOS, which has them all.
        for metric in HealthMetric.allCases {
            guard let type = HealthKitDataSource.quantityType(metric) else {
                XCTFail("\(metric.rawValue) is no HealthKit type")
                continue
            }
            XCTAssertTrue(type.is(compatibleWith: HealthKitDataSource.unit(metric).0),
                          "\(metric.rawValue) can't be read in \(metric.unit)")
            let cumulative = type.aggregationStyle == .cumulative
            XCTAssertEqual(metric.aggregation == .sum, cumulative, "\(metric.rawValue) is summed only if Health sums it")
        }
        for record in HealthRecord.allCases {
            XCTAssertNotNil(HealthKitDataSource.categoryType(record), "\(record.rawValue) is no HealthKit type")
        }
        XCTAssertEqual(Set(HealthMetric.allCases.map(\.rawValue)).intersection(HealthRecord.allCases.map(\.rawValue)), [])
    }

    func testWorkoutActivityNamesNameTheSportsTheSwitchMissed() {
        // A badminton workout went to Hermes as "other_4": the switch named only
        // some activity types, and every other one fell through to
        // other_<rawValue>. Each case below is named now; unknown ones still fall back.
        let expected: [HKWorkoutActivityType: String] = [
            .badminton: "badminton",
            .tableTennis: "table_tennis",
            .pickleball: "pickleball",
            .squash: "squash",
            .racquetball: "racquetball",
            .volleyball: "volleyball",
            .baseball: "baseball",
            .softball: "softball",
            .hockey: "hockey",
            .lacrosse: "lacrosse",
            .rugby: "rugby",
            .handball: "handball",
            .cricket: "cricket",
            .americanFootball: "american_football",
            .australianFootball: "australian_football",
            .archery: "archery",
            .bowling: "bowling",
            .curling: "curling",
            .fencing: "fencing",
            .wrestling: "wrestling",
            .gymnastics: "gymnastics",
            .trackAndField: "track_and_field",
            .jumpRope: "jump_rope",
            .stepTraining: "step_training",
            .taiChi: "tai_chi",
            .barre: "barre",
            .discSports: "disc_sports",
            .fitnessGaming: "fitness_gaming",
            .play: "play",
            .preparationAndRecovery: "preparation_and_recovery",
            .handCycling: "hand_cycling",
            .sailing: "sailing",
            .skatingSports: "skating",
            .snowSports: "snow_sports",
            .equestrianSports: "equestrian_sports",
            .fishing: "fishing",
            .hunting: "hunting",
            .waterFitness: "water_fitness",
            .waterPolo: "water_polo",
            .waterSports: "water_sports",
            .underwaterDiving: "underwater_diving",
            .stairs: "stairs",
            .swimBikeRun: "swim_bike_run",
            .transition: "transition",
            .dance: "dance",
            .danceInspiredTraining: "dance",
            .mixedMetabolicCardioTraining: "mixed_cardio",
            .other: "other",
        ]
        for (type, name) in expected {
            XCTAssertEqual(HealthKitDataSource.activityName(type), name, "\(type) should be \(name)")
        }
    }

    func testLoggedEntriesGoToAHostThatKeepsThem() async throws {
        // Symptoms and other logged entries go as records, one stream per
        // category, only to a plugin that lists them (0.213.0+).
        let host = FakeHealthHost()
        host.metrics = HealthMetric.allCases.map(\.rawValue) + ["sleep", "workout", "menstrual_flow"]
        let engine = makeHealthEngine(source: FakeHealthSource())
        var preferences = healthPreferences(history: .days30)
        preferences.categories = [.activity, .symptoms]
        func records(since count: Int) -> [[String: Any]] {
            host.batches.dropFirst(count).flatMap { $0["events"] as? [[String: Any]] ?? [] }
                .filter { $0["kind"] as? String == "record" }
        }
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertTrue(records(since: 0).isEmpty, "No records to a host that doesn't list them")
        XCTAssertFalse(engine.state.hostKeepsAll(of: .symptoms))
        XCTAssertFalse(engine.state.anchors.keys.contains { $0.hasPrefix(HealthEventStream.recordsPrefix) })

        host.metrics = HealthMetric.allCases.map(\.rawValue) + HealthRecord.allCases.map(\.rawValue)
            + ["sleep", "workout", "menstrual_flow"]
        let sent = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        let headache = records(since: sent).first { $0["metric"] as? String == "headache" }
        XCTAssertEqual((headache?["data"] as? [String: Any])?["value"] as? String, "moderate")
        XCTAssertNotNil(records(since: sent).first { $0["metric"] as? String == "stand_hour" })
        XCTAssertTrue(engine.state.hostKeepsAll(of: .symptoms))
        XCTAssertEqual(engine.state.anchors.keys.filter { $0.hasPrefix(HealthEventStream.recordsPrefix) }.count, 2)

        // Health asked for new types: the records streams read from the start.
        engine.walkHistoryAgain()
        XCTAssertFalse(engine.state.anchors.keys.contains { $0.hasPrefix(HealthEventStream.recordsPrefix) })
        let again = host.batches.count
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(records(since: again).count, 2, "The logged entries read again")
    }

    func testARecordStreamsKeyFollowsTheTypesTheHostKeeps() {
        let some = HealthEventStream.records(.symptoms, [.headache, .fatigue]).key
        XCTAssertEqual(some, HealthEventStream.records(.symptoms, [.fatigue, .headache]).key, "Order doesn't matter")
        XCTAssertNotEqual(some, HealthEventStream.records(.symptoms, [.headache, .fatigue, .nausea]).key)
        XCTAssertTrue(some.hasPrefix("records.symptoms."))
    }

    func testAFoodsSamplesCarryItsNameAndEntry() {
        // Issue 5197: what Intake writes on each nutrient of one food.
        let data = HealthKitDataSource.sampleData
        let food: [String: Any] = [HKMetadataKeyFoodType: "Apple", HKMetadataKeySyncIdentifier: "intake2.app.food.42",
                                   HKMetadataKeySyncVersion: 3, "IntakeMeal": "breakfast"]
        XCTAssertEqual(data(food, .dietaryFiber), ["food": .text("Apple"), "sync_id": .text("intake2.app.food.42")])
        XCTAssertEqual(data([HKMetadataKeyExternalUUID: " E1 ", HKMetadataKeyFoodType: "  "], .dietaryEnergy),
                       ["external_id": .text("E1")])
        XCTAssertEqual(data(food, .heartRate), [:], "Only nutrition says what was eaten")
        XCTAssertEqual(data(nil, .dietaryFiber), [:])
        // The host refuses text past 120 code points: this emoji is three.
        let long = String(repeating: "👩‍🍳", count: 60)
        guard case .text(let cut)? = data([HKMetadataKeyFoodType: long], .dietaryProtein)["food"] else {
            return XCTFail("A long name is cut, not dropped")
        }
        XCTAssertEqual(cut.unicodeScalars.count, HealthKitDataSource.longestDataText)
        XCTAssertTrue(long.hasPrefix(cut))
        // A cut id could match another entry's, so one too long is left out.
        let longID = String(repeating: "a", count: HealthKitDataSource.longestDataText + 1)
        XCTAssertEqual(data([HKMetadataKeySyncIdentifier: longID, HKMetadataKeyExternalUUID: longID,
                             HKMetadataKeyFoodType: "Apple"], .dietaryProtein), ["food": .text("Apple")])
        let fits = String(longID.dropLast())
        XCTAssertEqual(data([HKMetadataKeySyncIdentifier: fits], .dietaryProtein), ["sync_id": .text(fits)])
        // Ids are measured in code points, like Python: 41 cooks are 123
        // scalars but 41 Characters, and 100 pans are 100 scalars but 200
        // UTF-16 units.
        let cooks = String(repeating: "👩‍🍳", count: 41)
        XCTAssertEqual(data([HKMetadataKeySyncIdentifier: cooks], .dietaryProtein), [:])
        let pans = String(repeating: "🍳", count: 100)
        XCTAssertEqual(data([HKMetadataKeySyncIdentifier: pans], .dietaryProtein), ["sync_id": .text(pans)])
    }

    func testALoggedEntrysValueGoesInTheHostsWords() throws {
        // Each type's numbers are HealthKit's own: vaginal bleeding doesn't
        // number its values as a period's flow does.
        let words = HealthKitDataSource.recordValue
        XCTAssertEqual(words(HKCategoryValueSeverity.severe.rawValue, .severity), "severe")
        XCTAssertEqual(words(HKCategoryValueSeverity.notPresent.rawValue, .severity), "not_present")
        XCTAssertEqual(words(HKCategoryValueAppetiteChanges.decreased.rawValue, .appetite), "decreased")
        XCTAssertEqual(words(HKCategoryValuePresence.notPresent.rawValue, .presence), "not_present")
        XCTAssertEqual(words(HKCategoryValueCervicalMucusQuality.eggWhite.rawValue, .cervicalMucus), "egg_white")
        XCTAssertEqual(words(HKCategoryValueContraceptive.intrauterineDevice.rawValue, .contraceptive),
                       "intrauterine_device")
        XCTAssertEqual(words(HKCategoryValueOvulationTestResult.luteinizingHormoneSurge.rawValue, .ovulation),
                       "lh_surge")
        XCTAssertEqual(words(HKCategoryValuePregnancyTestResult.positive.rawValue, .pregnancyTest), "positive")
        XCTAssertEqual(words(HKCategoryValueProgesteroneTestResult.negative.rawValue, .progesteroneTest), "negative")
        XCTAssertEqual(words(HKCategoryValueAppleStandHour.idle.rawValue, .standHour), "idle")
        XCTAssertEqual(words(HKCategoryValueAppleWalkingSteadinessEvent.repeatVeryLow.rawValue, .walkingSteadiness),
                       "repeat_very_low")
        XCTAssertEqual(words(HKCategoryValueHeadphoneAudioExposureEvent.sevenDayLimit.rawValue, .headphoneAudio),
                       "seven_day_limit")
        XCTAssertEqual(words(HKCategoryValueEnvironmentalAudioExposureEvent.momentaryLimit.rawValue,
                             .environmentalAudio), "momentary_limit")
        XCTAssertNil(words(1, .entryOnly))
        XCTAssertNil(words(99, .severity))
        XCTAssertEqual(words(HKCategoryValueVaginalBleeding.heavy.rawValue, .bleeding), "heavy")
        XCTAssertEqual(words(HKCategoryValueVaginalBleeding.none.rawValue, .bleeding), "none")
        XCTAssertEqual(words(HKCategoryValueVaginalBleeding.light.rawValue, .bleeding), "light")
    }

    func testAPregnancyFitsTheHostButALongWorkoutDoesNot() {
        let start = date("2026-06-01T00:00:00Z")
        let months = start.addingTimeInterval(260 * 86_400)
        XCTAssertTrue(HealthEvent(id: "P", kind: .record, metric: "pregnancy", start: start, end: months).fitsHost)
        XCTAssertFalse(HealthEvent(id: "W", kind: .workout, metric: "workout", start: start, end: months).fitsHost)
    }

    func testLowDataModeLeavesOlderHistoryForLater() async throws {
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        let preferences = healthPreferences(history: .days30)
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture,
                              options: HealthPassOptions(lowData: true), request: host.handle)
        let cursor = try XCTUnwrap(engine.state.backfillCursor)
        XCTAssertGreaterThan(cursor, try XCTUnwrap(engine.state.historyStart), "Recent days only")
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "The rest once off Low Data")
    }

    func testAllHistoryStartsAfterTheHostsFirstDay() async throws {
        // Issue 1537: UTC+8, and Health keeping dates from before 2000.
        var calendar = Self.healthCalendar
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let source = FakeHealthSource()
        source.earliest = date("1999-06-01T00:00:00Z")
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: source, calendar: calendar, now: { Self.healthDate("2000-03-01T12:00:00Z") })
        let outcome = await engine.sync(preferences: healthPreferences(history: .all), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertEqual(engine.state.historyStart, date("2000-01-01T16:00:00Z"), "Its first night's window opens after 2000")
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All of it is in")
        let windows = host.batches.flatMap { $0["windows"] as? [[String: Any]] ?? [] }
        XCTAssertFalse(windows.isEmpty)
        // Each from carries the local offset, so compare instants.
        let froms = windows.compactMap { ($0["from"] as? String).flatMap(ISO8601DateFormatter().date(from:)) }
        XCTAssertEqual(froms.count, windows.count)
        XCTAssertTrue(froms.allSatisfy { $0 >= HealthSyncLimits.hostEarliest })
    }

    func testASavedStartBeforeTheHostsFirstDayMovesUp() async throws {
        let source = FakeHealthSource()
        source.earliest = date("2010-01-01T00:00:00Z")
        source.oldest = nil
        let host = FakeHealthHost()
        let keys = HealthKeyBox()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("health-sync-\(UUID().uuidString)", isDirectory: true)
        let preferences = healthPreferences(history: .all)
        let first = makeHealthEngine(source: source, keys: keys, folder: folder)
        _ = await first.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        // As a build from before the host's limit saved it (issue 1537).
        var saved = first.state
        XCTAssertFalse(saved.anchors.isEmpty)
        saved.historyStart = date("1999-12-31T16:00:00Z")
        XCTAssertTrue(HealthSyncStateStore(url: folder.appendingPathComponent("state.json")).save(saved))

        let sent = host.batches.count
        let second = makeHealthEngine(source: source, keys: keys, folder: folder)
        _ = await second.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(second.state.historyStart, date("2000-01-02T00:00:00Z"))
        XCTAssertEqual(second.state.anchors, saved.anchors)
        let events = host.batches.dropFirst(sent).flatMap { $0["events"] as? [[String: Any]] ?? [] }
        XCTAssertTrue(events.isEmpty, "Anchors kept: the workout isn't sent again")
        XCTAssertEqual(host.keyRequests, 1)
    }

    func testHistoryStopsAtTheOldestReading() async throws {
        let source = FakeHealthSource()
        source.earliest = date("2010-01-01T00:00:00Z")
        source.oldest = date("2026-08-20T09:30:00Z")
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: source)
        let preferences = healthPreferences(history: .all)
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.backfillCursor, date("2026-08-20T00:00:00Z"), "No empty years walked")
        XCTAssertEqual(engine.state.backfillFloor, engine.state.backfillCursor, "Settings shows the walk as done")
        let froms = host.batches.flatMap { $0["windows"] as? [[String: Any]] ?? [] }
            .filter { $0["metric"] as? String == "steps" && $0["grain"] as? String == "day" }
            .compactMap { $0["from"] as? String }
        XCTAssertEqual(froms.min(), "2026-08-20T00:00:00Z")

        // An import with older readings: the walk goes on from there.
        source.oldest = date("2026-06-01T08:00:00Z")
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(engine.state.backfillCursor, date("2026-06-01T00:00:00Z"))
        XCTAssertEqual(engine.state.backfillFloor, engine.state.backfillCursor)
        XCTAssertEqual(engine.state.historyStart, date("2010-01-01T00:00:00Z"), "Events still reach back as far as Health")
    }

    /// Each answered page and window used to rewrite the state file: up to
    /// 1.3 GB of writes on one iPhone (App Store Connect, build 308).
    func testALongPassWritesItsProgressNowAndThenAndAllOfItAtTheEnd() async throws {
        for (step, writesOnTheWay) in [(TimeInterval(0), false), (HealthSyncLimits.progressWriteInterval + 1, true)] {
            var clock = date("2026-10-13T12:00:00Z")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("health-sync-\(UUID().uuidString)", isDirectory: true)
            let stateFile = HealthSyncStateStore(url: folder.appendingPathComponent("state.json"))
            let host = FakeHealthHost()
            let engine = makeHealthEngine(source: FakeHealthSource(), folder: folder, now: { clock })
            // A write replaces the file, so each one is another file number.
            var files: Set<Int> = []
            host.onIngest = {
                let attributes = try? FileManager.default.attributesOfItem(atPath: stateFile.url.path)
                if let file = attributes?[.systemFileNumber] as? Int { files.insert(file) }
                clock += step
            }
            let outcome = await engine.sync(preferences: healthPreferences(history: .all), deadline: .distantFuture, request: host.handle)
            XCTAssertEqual(outcome, .synced)
            XCTAssertGreaterThan(host.batches.count, 5)
            if writesOnTheWay {
                XCTAssertGreaterThan(files.count, 1, "A long pass keeps some of its progress as it goes")
            } else {
                XCTAssertEqual(files.count, 1, "Only what must be on disk before the first upload")
            }
            XCTAssertEqual(stateFile.loadIfReadable(), engine.state, "The end of the pass writes all of it")
        }
    }

    /// The first upload's device ID has to reach the disk, or a relaunch
    /// couldn't delete what the host has: a write that failed doesn't wait
    /// out the time between two.
    func testAFailedStateWriteIsTriedAgainAtOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("health-sync-\(UUID().uuidString)", isDirectory: true)
        let stateFile = HealthSyncStateStore(url: folder.appendingPathComponent("state.json"))
        let host = FakeHealthHost()
        // The clock stands still, so no write is due by time.
        let engine = makeHealthEngine(source: FakeHealthSource(), folder: folder)
        // A pass whose writes land, so the last one is recent.
        var preferences = healthPreferences(history: .days30)
        _ = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(stateFile.loadIfReadable(), engine.state)
        // Then a folder in the file's place, with something in it: none does.
        try FileManager.default.removeItem(at: stateFile.url)
        try FileManager.default.createDirectory(at: stateFile.url.appendingPathComponent("full", isDirectory: true), withIntermediateDirectories: true)
        var onDisk: [String?] = []
        host.onIngest = {
            onDisk.append(stateFile.loadIfReadable()?.deviceID)
            if onDisk.count == 1 { try? FileManager.default.removeItem(at: stateFile.url) }
        }
        // A changed choice is written before its upload, and 60 more days
        // take more than one.
        preferences.otherProfiles = true
        preferences.history = .days90
        let outcome = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertGreaterThan(onDisk.count, 1)
        XCTAssertNil(onDisk.first ?? nil, "The write before the first upload failed")
        XCTAssertEqual(onDisk.dropFirst().first ?? nil, engine.state.deviceID, "Written by the next change")
        XCTAssertEqual(stateFile.loadIfReadable(), engine.state)
    }

    func testUnreadableHealthStateKeepsTheDeviceID() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("health-state-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("state.json")
        try Data(#"{"deviceID":"phone1","anchors":"not a map"}"#.utf8).write(to: url)
        let state = HealthSyncStateStore(url: url).load()
        XCTAssertEqual(state.deviceID, "phone1")
        XCTAssertTrue(state.anchors.isEmpty)
    }

    /// A part the host refuses as too large (413) is halved and sent again,
    /// so a long catch-up carries on instead of pausing (notifier issue 1250).
    func testATooLargeUploadIsHalvedAndSharingCarriesOn() async {
        let full = FakeHealthHost()
        _ = await makeHealthEngine(source: FakeHealthSource()).sync(preferences: healthPreferences(history: .days30),
                                                                    deadline: .distantFuture, request: full.handle)
        let host = FakeHealthHost()
        host.maxSealedChars = full.longestSealedChars - 1
        let engine = makeHealthEngine(source: FakeHealthSource())
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertNil(engine.state.pause)
        XCTAssertGreaterThan(host.tooLargeRefusals, 0)
        XCTAssertGreaterThan(host.batches.count, full.batches.count, "The refused part went again in halves")
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All 30 days are in")
        let ids = { (batches: [[String: Any]]) in
            batches.flatMap { ($0["events"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }.sorted()
        }
        XCTAssertEqual(ids(host.batches), ids(full.batches), "Nothing lost or sent twice")
    }

    /// A part whose JSON is over the cap is halved before it goes, down to
    /// parts under it, and the host never refuses one (notifier issue 1250).
    func testAPartOverTheByteCapIsHalvedBeforeItGoes() async {
        let full = FakeHealthHost()
        _ = await makeHealthEngine(source: FakeHealthSource()).sync(preferences: healthPreferences(history: .days30),
                                                                    deadline: .distantFuture, request: full.handle)
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        engine.maxBatchBytes = 1_500
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertNil(engine.state.pause)
        XCTAssertGreaterThan(host.batches.count, full.batches.count, "Halved before posting")
        let sizes = host.batches.map { (try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]).count) ?? 0 }
        for (batch, size) in zip(host.batches, sizes) where size > 1_500 {
            // Only a part that can't be halved goes over the cap.
            XCTAssertEqual(((batch["windows"] as? [Any])?.count ?? 0) + ((batch["events"] as? [Any])?.count ?? 0)
                           + ((batch["deleted"] as? [Any])?.count ?? 0), 1)
        }
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All 30 days are in")
    }

    /// Windows with no buckets still split, so a 413 on a part of them halves it.
    func testEmptyWindowsCanBeHalved() {
        var batch = HealthBatch(computedAt: date("2026-10-13T12:00:00Z"), deviceName: "iPhone", timeZone: Self.healthCalendar.timeZone,
                                categories: [.activity], detailed: [])
        batch.windows = (0..<4).map { _ in
            HealthWindow(metric: "steps", grain: .hour, unit: "count", from: date("2026-10-13T00:00:00Z"),
                         to: date("2026-10-14T00:00:00Z"), buckets: [])
        }
        XCTAssertEqual(batch.halves().map(\.windows.count), [2, 2])
    }

    func testBatchHalvesKeepWindowsWholeAndStopAtOne() {
        var batch = HealthBatch(computedAt: date("2026-10-13T12:00:00Z"), deviceName: "iPhone", timeZone: Self.healthCalendar.timeZone,
                                categories: [.activity], detailed: [])
        let bucket = HealthBucket(start: date("2026-10-13T00:00:00Z"), end: date("2026-10-13T01:00:00Z"), sum: 12)
        batch.windows = [HealthWindow(metric: "steps", grain: .hour, unit: "count", from: date("2026-10-13T00:00:00Z"),
                                      to: date("2026-10-14T00:00:00Z"), buckets: Array(repeating: bucket, count: 24))]
        XCTAssertEqual(batch.halves().count, 1, "One window can't be split")
        batch.deleted = (0..<24).map { "d\($0)" }
        let halves = batch.halves()
        XCTAssertEqual(halves.count, 2)
        XCTAssertEqual(halves.map(\.itemCount), [24, 24])
        XCTAssertEqual(halves.flatMap(\.deleted), batch.deleted)
        XCTAssertEqual(Set(halves.map(\.batchID)).count, 2, "Each half is its own batch")
    }

    func testRefusedIngestKeepsTheCursorAndPauses() async {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        host.ingestError = DashboardTicketBridgeError.http(status: 413, detail: "too_big")
        let engine = makeHealthEngine(source: source)
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .paused(.refused("too_big")))
        XCTAssertNil(engine.state.backfillCursor, "Nothing acknowledged, nothing moves")
        XCTAssertTrue(engine.state.anchors.isEmpty)

        host.ingestError = DashboardTicketBridgeError.http(status: 404, detail: "")
        let missing = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(missing, .paused(.pluginMissing))

        // A plain failure replaces an old pause, so its error shows.
        host.ingestError = URLError(.timedOut)
        let failed = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertNil(engine.state.pause)
        if case .failed = failed {} else { XCTFail("Expected a failure, got \(failed)") }
        XCTAssertNotNil(engine.lastError)
    }

    /// A host that has taken its uploads for the minute (429) is waited out,
    /// longer each time, and the same part goes again: a long history sync
    /// carries on with no error (notifier issue 975).
    func testABusyHostIsWaitedOutWithoutAnError() async {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        host.busyIngests = 3
        var waits: [TimeInterval] = []
        let engine = makeHealthEngine(source: source, wait: { waits.append($0) })
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(outcome, .synced)
        XCTAssertNil(engine.lastError)
        XCTAssertNil(engine.state.pause)
        XCTAssertEqual(waits.count, 3)
        XCTAssertEqual(host.busyIngests, 0)
        XCTAssertEqual(engine.state.backfillCursor, engine.state.historyStart, "All 30 days are in")
        for (wait, base) in zip(waits, [2.0, 4.0, 8.0]) {
            XCTAssertEqual(wait, base, accuracy: base * 0.25 + 0.001)
        }
    }

    /// A host still busy when the pass's time runs out leaves the pass
    /// unfinished for the next one, never failed, and acknowledges nothing.
    func testABusyHostPastTheDeadlineLeavesThePassUnfinished() async {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        host.busyIngests = .max
        let start = date("2026-10-13T12:00:00Z")
        // The clock moves by each wait, so the waits add up against the deadline.
        var clock = start
        var waits = 0
        let engine = makeHealthEngine(source: source, now: { clock }, wait: { clock += $0; waits += 1 })
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30),
                                        deadline: start.addingTimeInterval(20), request: host.handle)
        XCTAssertEqual(outcome, .unfinished)
        XCTAssertNil(engine.lastError)
        XCTAssertNil(engine.state.pause)
        XCTAssertNil(engine.state.backfillCursor, "Nothing taken, nothing moves")
        // About 2, 4 and 8 seconds fit in 20; the next would run past it.
        XCTAssertTrue((2...4).contains(waits), "waits: \(waits)")
        XCTAssertLessThan(clock, start.addingTimeInterval(20), "No wait starts that would end past the deadline")
        XCTAssertEqual(host.busyRefusals, waits + 1, "One upload after each wait")
    }

    /// A wait that ends past the deadline (the phone slept through it) sends
    /// nothing more: the pass ends unfinished at once.
    func testAWaitThatEndsPastTheDeadlineSendsNothingMore() async {
        let source = FakeHealthSource()
        let host = FakeHealthHost()
        host.busyIngests = .max
        let start = date("2026-10-13T12:00:00Z")
        var clock = start
        var waits = 0
        let engine = makeHealthEngine(source: source, now: { clock }, wait: { clock += $0 + 60; waits += 1 })
        let outcome = await engine.sync(preferences: healthPreferences(history: .days30),
                                        deadline: start.addingTimeInterval(20), request: host.handle)
        XCTAssertEqual(outcome, .unfinished)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(waits, 1)
        XCTAssertEqual(host.busyRefusals, 1, "No upload after the deadline")
    }

    /// Only a 409 that says the host lost the key clears it. The notifier's
    /// other 409s (too many devices, a store from a newer plugin) can't be
    /// fixed by a new key: they keep it. A newer plugin's store asks for a
    /// plugin update; the others pause with the host's reason.
    func testOnlyAKeyLoss409ForgetsTheKey() async {
        let host = FakeHealthHost()
        let keys = HealthKeyBox()
        let engine = makeHealthEngine(source: FakeHealthSource(), keys: keys)
        let preferences = healthPreferences(history: .days30)
        // The key is agreed, then the first batch is refused.
        host.ingestError = DashboardTicketBridgeError.http(
            status: 409, detail: "This health store was written by a newer plugin; update the plugin"
        )
        let newer = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(newer, .paused(.pluginMissing))
        XCTAssertNotNil(keys.key, "A newer store is no reason to give up the key")
        XCTAssertEqual(host.keyRequests, 1)

        // The bare code, should a host send it.
        host.ingestError = DashboardTicketBridgeError.http(status: 409, detail: "schema")
        let code = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(code, .paused(.pluginMissing))
        XCTAssertNotNil(keys.key)
        XCTAssertEqual(host.keyRequests, 1)

        let full = "This profile already keeps health data from 4 devices; delete one from Conduit first"
        host.ingestError = DashboardTicketBridgeError.http(status: 409, detail: full)
        let refused = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(refused, .paused(.refused(full)))
        XCTAssertNotNil(keys.key)
        XCTAssertEqual(host.keyRequests, 1)

        host.ingestError = DashboardTicketBridgeError.http(
            status: 409, detail: "This device's health key isn't on this profile; set it up again"
        )
        let lost = await engine.sync(preferences: preferences, deadline: .distantFuture, request: host.handle)
        XCTAssertEqual(lost, .unfinished)
        XCTAssertNil(keys.key, "The host lost the key: the next pass agrees a new one")
    }

    func testTurningOffDeletesFromTheHostAndForgetsTheKey() async {
        let host = FakeHealthHost()
        let keys = HealthKeyBox()
        let engine = makeHealthEngine(source: FakeHealthSource(), keys: keys)
        _ = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        let deviceID = engine.state.deviceID
        let deleted = await engine.turnOff(deleteFromHost: host.handle)
        XCTAssertTrue(deleted)
        XCTAssertEqual(host.wiped, [deviceID])
        XCTAssertNil(engine.state.historyStart)
        XCTAssertTrue(engine.state.anchors.isEmpty)
        XCTAssertNil(keys.key)

        // Deletion asked for but no way to reach the host is not a deletion.
        let offline = makeHealthEngine(source: FakeHealthSource())
        let offlineDeleted = await offline.turnOff(deleteFromHost: nil)
        XCTAssertFalse(offlineDeleted)
    }

    /// A profile that turned the plugin off answers the delete with a 404,
    /// but nothing was deleted: it isn't counted as done, and says how to
    /// turn the plugin on (issue 1671). A route the host lacks still is.
    func testTurningOffOnAProfileWithThePluginOffDeletesNothing() async {
        let host = FakeHealthHost()
        let engine = makeHealthEngine(source: FakeHealthSource())
        _ = await engine.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        let deleted = await engine.turnOff(deleteFromHost: { path, _, _ in
            try await DashboardTicketBridgeError.explainingPluginRefusal(path: path) { () async throws -> [String: Any] in
                throw DashboardTicketBridgeError.http(status: 404, detail: DashboardTicketBridgeError.pluginRefusedDetail)
            }
        })
        XCTAssertFalse(deleted)
        XCTAssertNotNil(engine.deleteRefusedPluginOff)
        XCTAssertEqual(engine.deleteRefusedPluginOff, DashboardTicketBridgeError.pluginOffDetail(path: "\(HealthSyncEngine.base)/wipe"))

        let gone = makeHealthEngine(source: FakeHealthSource())
        _ = await gone.sync(preferences: healthPreferences(history: .days30), deadline: .distantFuture, request: host.handle)
        let goneDeleted = await gone.turnOff(deleteFromHost: { _, _, _ in
            throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found")
        })
        XCTAssertTrue(goneDeleted)
        XCTAssertNil(gone.deleteRefusedPluginOff)
    }

    func testHealthSettingsLinkOpensOnlyInsideTheApp() throws {
        let url = try XCTUnwrap(URL(string: "conduit://settings/health"))
        XCTAssertEqual(ConduitAppLink(url: url), .settings(.health))
        XCTAssertNil(ConduitAppLink(externalURL: url))
    }

    // MARK: Helpers

    private static var healthCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func makeHealthEngine(source: FakeHealthSource, keys box: HealthKeyBox = HealthKeyBox(),
                                  calendar: Calendar? = nil, folder: URL? = nil,
                                  now: @escaping () -> Date = { HermesVoiceGatewayTimeoutTests.healthDate("2026-10-13T12:00:00Z") },
                                  wait: @escaping (TimeInterval) async throws -> Void = { _ in })
        -> HealthSyncEngine {
        let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("health-sync-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let keys = HealthSyncKeyStore(load: { box.key }, save: { box.key = $0 }, clear: { box.key = nil })
        return HealthSyncEngine(source: source, store: HealthSyncStateStore(url: folder.appendingPathComponent("state.json")),
                                keys: keys, calendar: calendar ?? Self.healthCalendar, now: now, wait: wait)
    }

    private func healthPreferences(history: HealthHistoryDepth) -> HealthSyncPreferences {
        HealthSyncPreferences(
            destination: HealthSyncDestination(dashboardID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                                               profile: "default", host: "hermes.local"),
            categories: [.activity, .sleep, .workouts], detailed: [], history: history)
    }

    private func date(_ text: String) -> Date { Self.healthDate(text) }

    nonisolated fileprivate static func healthDate(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func sleepSegment(_ id: String, _ stage: HealthSleepStage, _ start: String, _ end: String,
                         _ source: String, watch: Bool) -> HealthSleepSegment {
        HealthSleepSegment(id: id, stage: stage, start: date(start), end: date(end), source: source, fromWatch: watch)
    }
}

/// The Keychain's place in tests.
private final class HealthKeyBox {
    var key: HealthSyncCrypto.SessionKey?
}

/// Apple Health stand-in: one bucket per range, one workout, no sleep.
private final class FakeHealthSource: HealthDataSource {
    var isAvailable: Bool { true }
    /// A metric's sum other than 100, as when a reading arrives.
    var sums: [HealthMetric: Double] = [:]
    func requestAuthorization(for categories: Set<HealthCategory>, detailed: Set<HealthCategory>) async throws {}
    func requestAuthorizationIfNeeded(for categories: Set<HealthCategory>) async -> Bool { false }

    /// A locked phone: HealthKit refuses every read.
    var locked = false

    func buckets(_ metric: HealthMetric, grain: HealthGrain, from: Date, to: Date, calendar: Calendar) async throws -> [HealthBucket] {
        if locked { throw HealthDataSourceError.locked }
        return [HealthBucket(start: from, end: calendar.date(byAdding: grain == .hour ? .hour : .day, value: 1, to: from) ?? to,
                      sum: metric.aggregation == .sum ? (sums[metric] ?? 100) : nil)]
    }

    func sleepSegments(from: Date, to: Date) async throws -> [HealthSleepSegment] { [] }

    /// Each changes query's page size.
    private(set) var limits: [Int] = []

    func changes(_ stream: HealthEventStream, since: Date, anchor: Data?, limit: Int) async throws -> HealthEventChanges {
        limits.append(limit)
        if stream == .samples(.basalEnergy), anchor == nil {
            let reading = HealthEvent(id: "B1", kind: .sample, metric: "basal_energy", start: since,
                                      end: since.addingTimeInterval(60), value: 1.2, unit: "kcal")
            return HealthEventChanges(added: [reading], deleted: [], anchor: Data("b-anchor".utf8), more: false)
        }
        if case .records(let category, let records) = stream, anchor == nil {
            let added: [HealthEvent] = records.compactMap { record in
                switch record {
                case .headache:
                    return HealthEvent(id: "R-headache", kind: .record, metric: record.rawValue, start: since,
                                       end: since.addingTimeInterval(3600), data: ["value": .text("moderate")])
                case .standHour:
                    return HealthEvent(id: "R-stand", kind: .record, metric: record.rawValue, start: since,
                                       end: since.addingTimeInterval(3600), data: ["value": .text("stood")])
                default:
                    return nil
                }
            }
            return HealthEventChanges(added: added, deleted: [], anchor: Data("r-\(category.rawValue)".utf8), more: false)
        }
        if stream == .cycle, anchor == nil {
            let day = HealthEvent(id: "C1", kind: .cycle, metric: "menstrual_flow", start: since,
                                  end: since.addingTimeInterval(86_399),
                                  data: ["flow": .text("light"), "cycle_start": .number(1)])
            return HealthEventChanges(added: [day], deleted: [], anchor: Data("c-anchor".utf8), more: false)
        }
        guard stream == .workouts, anchor == nil else { return HealthEventChanges(added: [], deleted: [], anchor: anchor ?? Data("\(stream.key)".utf8), more: false) }
        let workout = HealthEvent(id: "W1", kind: .workout, metric: "workout", start: since, end: since.addingTimeInterval(1800),
                                  data: ["activity": .text("running")])
        return HealthEventChanges(added: [workout] + unusable(since), deleted: [], anchor: Data("w-anchor".utf8), more: false)
    }

    /// Workouts the host can't keep, as years of Apple Health hold a few of.
    var withUnusableWorkouts = false
    private func unusable(_ since: Date) -> [HealthEvent] {
        guard withUnusableWorkouts else { return [] }
        return [HealthEvent(id: "W2", kind: .workout, metric: "workout", start: since, end: since.addingTimeInterval(-60),
                            data: ["activity": .text("running")]),
                HealthEvent(id: "W3", kind: .workout, metric: "workout", start: since,
                            end: since.addingTimeInterval(HealthSyncLimits.longestEvent + 1), data: ["activity": .text("walking")])]
    }

    var earliest = Date(timeIntervalSince1970: 1_600_000_000)
    func earliestDate() -> Date { earliest }
    /// Readings back to the start of time unless a test says otherwise.
    var oldest: Date? = .distantPast
    func oldestReading(in categories: Set<HealthCategory>) async throws -> Date? { oldest }
    func observe(_ categories: Set<HealthCategory>, onChange: @escaping (_ done: @escaping () -> Void) -> Void) async {}
    func stopObserving() async {}
}

/// The notifier's health routes, enough to agree a key and open batches.
@MainActor
private final class FakeHealthHost {
    private let hostKey = Curve25519.KeyAgreement.PrivateKey()
    private var session: SymmetricKey?
    private var kid: String?
    private(set) var keyRequests = 0
    private(set) var batches: [[String: Any]] = []
    private(set) var wiped: [String] = []
    var ingestError: Error?
    /// Uploads refused as over the host's per-minute limit before one is taken.
    var busyIngests = 0
    private(set) var busyRefusals = 0
    /// health_store's count of windows it kept a newer computation of.
    var staleWindows = 0
    /// The longest sealed text (`ct`) it takes; a longer one is refused as
    /// too large (413), as the dashboard's body limit or a proxy's does.
    var maxSealedChars: Int?
    private(set) var tooLargeRefusals = 0
    private(set) var longestSealedChars = 0
    /// Uploads kept, but their answer never reaches the phone.
    var loseAnswers = false
    /// Runs as each upload arrives, before it's taken.
    var onIngest: (() -> Void)?
    /// The host's store: a new one starts the phone's copy over.
    var generation = "g1"
    /// The metrics its status lists (plugin 0.208.0+); nil as an older plugin.
    var metrics: [String]?

    func forgetKey() {
        session = nil
        kid = nil
    }

    func handle(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        let base = HealthSyncEngine.base
        if path.hasPrefix("\(base)/status") {
            var answer: [String: Any] = ["generation": generation]
            if let kid { answer["device"] = ["kid": kid] }
            if let metrics { answer["metrics"] = metrics }
            return answer
        }
        if path == "\(base)/key" {
            keyRequests += 1
            let deviceID = try XCTUnwrap(body?["device_id"] as? String)
            let devicePublic = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body?["public_key"] as? String)))
            let hostPublic = hostKey.publicKey.rawRepresentation
            let kid = HealthSyncCrypto.keyID(devicePublic: devicePublic, hostPublic: hostPublic)
            let shared = try hostKey.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePublic))
            let info = HealthSyncCrypto.ingestInfo + Data("\n\(deviceID)\n".utf8) + devicePublic + hostPublic
            session = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: HealthSyncCrypto.salt, sharedInfo: info, outputByteCount: 32)
            self.kid = kid
            return ["host_public_key": NotificationE2E.base64URL(hostPublic), "kid": kid, "generation": generation]
        }
        if path == "\(base)/ingest" {
            if let ingestError { throw ingestError }
            if busyIngests > 0 {
                busyIngests -= 1
                busyRefusals += 1
                throw DashboardTicketBridgeError.http(status: 429, detail: "Too many health uploads; try again shortly")
            }
            let body = try XCTUnwrap(body)
            let sealedChars = (body["ct"] as? String)?.count ?? 0
            if let maxSealedChars, sealedChars > maxSealedChars {
                tooLargeRefusals += 1
                throw DashboardTicketBridgeError.http(status: 413, detail: "Request body is too large")
            }
            longestSealedChars = max(longestSealedChars, sealedChars)
            guard let session, let kid, body["kid"] as? String == kid else {
                throw DashboardTicketBridgeError.http(status: 409, detail: "unknown_key")
            }
            let nonce = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body["nonce"] as? String)))
            let sealed = try XCTUnwrap(NotificationE2E.base64URLDecoded(try XCTUnwrap(body["ct"] as? String)))
            let box = try ChaChaPoly.SealedBox(combined: nonce + sealed)
            let aad = HealthSyncCrypto.aad(kid: kid, deviceID: try XCTUnwrap(body["device_id"] as? String),
                                           batchID: try XCTUnwrap(body["batch_id"] as? String))
            let plaintext = try ChaChaPoly.open(box, using: session, authenticating: aad)
            onIngest?()
            batches.append(try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any]))
            if loseAnswers { throw URLError(.networkConnectionLost) }
            return ["ok": true, "stale_windows": staleWindows]
        }
        if path == "\(base)/wipe" {
            wiped.append(try XCTUnwrap(body?["device_id"] as? String))
            return ["ok": true]
        }
        throw DashboardTicketBridgeError.http(status: 404, detail: path)
    }
}
