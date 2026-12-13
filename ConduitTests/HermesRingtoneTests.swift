//
//  HermesRingtoneTests.swift
//  ConduitTests
//
//  The ringtone a call from Hermes rings with (issue 2445). In
//  VoiceConversationControllerTests, like HermesCallsTests.swift, as the
//  unit suite is at its class cap.
//

import AVFoundation
import XCTest
import UserNotifications
@testable import Conduit

extension VoiceConversationControllerTests {
    private func ringtoneDefaults(_ name: String = #function) -> UserDefaults {
        let suite = "HermesRingtoneTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testCallsRingWithIOSDefaultUntilATonesPicked() {
        let store = HermesRingtoneStore(defaults: ringtoneDefaults())
        XCTAssertEqual(store.forAll, .system)
        XCTAssertEqual(store.ringtone(profile: "furina"), .system)
        XCTAssertNil(HermesRingtone.system.ringtoneSound, "iOS's own: CallKit is given no sound")
        // A value a later build wrote and this one doesn't know.
        store.defaults.set("gong", forKey: HermesRingtoneStore.allKey)
        XCTAssertEqual(store.forAll, .system)
    }

    func testABotsOwnRingtoneWinsOverEveryBots() {
        let store = HermesRingtoneStore(defaults: ringtoneDefaults())
        store.forAll = .chime
        XCTAssertEqual(store.ringtone(profile: "furina"), .chime)
        store.setOwn(.orbit, profile: "Furina")
        XCTAssertEqual(store.own(profile: "furina"), .orbit, "A bot is its profile, as for its contact's address")
        XCTAssertEqual(store.ringtone(profile: "furina"), .orbit)
        XCTAssertEqual(store.ringtone(profile: "nova"), .chime, "Other bots keep every bot's")
        XCTAssertEqual(store.ringtone(profile: "default"), .chime)
        // iOS's own can be one bot's too, while the others ring with a tone.
        store.setOwn(.system, profile: "default")
        XCTAssertEqual(store.ringtone(profile: "default"), .system)
        store.setOwn(nil, profile: "furina")
        XCTAssertNil(store.own(profile: "furina"))
        XCTAssertEqual(store.ringtone(profile: "furina"), .chime)
        store.setOwn(nil, profile: "default")
        XCTAssertNil(store.defaults.object(forKey: HermesRingtoneStore.botsKey), "Nothing kept once no bot has its own")
        store.forAll = .system
        XCTAssertNil(store.defaults.object(forKey: HermesRingtoneStore.allKey))
    }

    func testACallNamingNoProfileRingsWithEveryBots() {
        let store = HermesRingtoneStore(defaults: ringtoneDefaults())
        store.forAll = .signal
        store.setOwn(.beacon, profile: nil)
        store.setOwn(.beacon, profile: "  ")
        XCTAssertNil(store.defaults.object(forKey: HermesRingtoneStore.botsKey))
        XCTAssertEqual(store.ringtone(profile: nil), .signal)
        XCTAssertNil(HermesRingtoneStore.bot(nil))
        XCTAssertNotNil(HermesRingtoneStore.bot("default"))
    }

    func testTheWatchKeepsTheRingtonesTheIPhoneShares() throws {
        let phone = HermesRingtoneStore(defaults: ringtoneDefaults("phone"))
        phone.forAll = .lantern
        phone.setOwn(.signal, profile: "furina")
        let context = WatchPhoneContext(callsRing: true, ringtone: phone.forAll.rawValue, botRingtones: phone.bots)
        let decoded = try JSONDecoder().decode(WatchPhoneContext.self, from: JSONEncoder().encode(context))
        let watch = HermesRingtoneStore(defaults: ringtoneDefaults("watch"))
        watch.keep(decoded)
        XCTAssertEqual(watch.ringtone(profile: "Furina"), .signal)
        XCTAssertEqual(watch.ringtone(profile: "nova"), .lantern)
        XCTAssertEqual(watch.ringtone(profile: nil), .lantern, "A sealed push names no profile: every bot's")
        // An older iPhone app's context names no ringtone: the last stands.
        let older = try JSONDecoder().decode(WatchPhoneContext.self, from: JSONEncoder().encode(WatchPhoneContext(voices: [:], callsRing: true)))
        XCTAssertNil(older.ringtone)
        watch.keep(older)
        watch.keep(nil)
        XCTAssertEqual(watch.ringtone(profile: "furina"), .signal)
        // Back to iOS's own, with no bot keeping its own.
        watch.keep(WatchPhoneContext(ringtone: HermesRingtone.system.rawValue, botRingtones: [:]))
        XCTAssertEqual(watch.ringtone(profile: "furina"), .system)
        XCTAssertNil(watch.defaults.object(forKey: HermesRingtoneStore.botsKey))
        // A tone a newer iPhone app has and this Watch app doesn't.
        watch.keep(WatchPhoneContext(ringtone: "gong", botRingtones: [try XCTUnwrap(HermesRingtoneStore.bot("furina")): "gong"]))
        XCTAssertEqual(watch.ringtone(profile: "furina"), .system)
    }

    func testEveryToneIsInTheBundleAsCallKitTakesIt() throws {
        // CallKit rings with a file from the app bundle by its name, and
        // takes linear PCM in a WAV no longer than 30 seconds.
        for ringtone in HermesRingtone.allCases where ringtone != .system {
            let url = try XCTUnwrap(ringtone.bundledURL, "\(ringtone.rawValue) isn't in the app bundle")
            XCTAssertEqual(ringtone.ringtoneSound, url.lastPathComponent)
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatLinearPCM)
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            XCTAssertGreaterThan(seconds, 2)
            XCTAssertLessThan(seconds, 30)
            XCTAssertFalse(ringtone.title.isEmpty)
        }
        XCTAssertEqual(Set(HermesRingtone.allCases.map(\.title)).count, HermesRingtone.allCases.count)
    }

    // MARK: Notification sounds: the same tones, played once (NotificationSound)

    func testEveryNotificationSoundIsInTheBundleAsANotificationTakesIt() throws {
        // A notification plays linear PCM in a WAV from the app bundle,
        // shorter than 30 seconds; each is the ringtone's phrase once.
        for sound in NotificationSound.allCases where sound != .system {
            let url = try XCTUnwrap(sound.bundledURL, "\(sound.rawValue) isn't in the app bundle")
            XCTAssertEqual(sound.fileName, url.lastPathComponent)
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatLinearPCM)
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            XCTAssertGreaterThan(seconds, 0.5)
            XCTAssertLessThan(seconds, 3)
            XCTAssertEqual(sound.title, HermesRingtone(rawValue: sound.rawValue)?.title, "named as the ringtone it shortens")
        }
        XCTAssertNil(NotificationSound.system.fileName)
        XCTAssertEqual(Set(NotificationSound.allCases.map(\.rawValue)), Set(HermesRingtone.allCases.map(\.rawValue)))
    }

    func testTheNotificationSoundReachesTheRelayAndTheExtension() throws {
        var preferences = ConduitNotificationPreferences()
        XCTAssertEqual(preferences.sound, .system, "iOS's own until one is picked")
        preferences.sound = .lantern
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any]
        XCTAssertEqual(object?["notification_sound"] as? String, "lantern", "the relay names notification-lantern.wav")
        let system = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())) as? [String: Any]
        XCTAssertEqual(system?["notification_sound"] as? String, "default")

        // A stored registration from before it, and a sound a later build wrote.
        let before = try JSONDecoder().decode(ConduitNotificationPreferences.self, from: Data(#"{"show_previews": false}"#.utf8))
        XCTAssertEqual(before.sound, .system)
        let later = try JSONDecoder().decode(ConduitNotificationPreferences.self, from: Data(#"{"notification_sound": "gong"}"#.utf8))
        XCTAssertEqual(later.sound, .system)

        let kept = NotificationSharedSettings.notificationSoundName
        defer { NotificationSharedSettings.notificationSoundName = kept }
        NotificationSharedSettings.mirror(preferences)
        XCTAssertEqual(NotificationSound.picked, .lantern, "the extension reads the pick")
    }

    /// A relay before 0.32 drops the pick from its answer: the pick stays
    /// this iPhone's and goes again once the relay says it keeps sounds.
    func testTheNotificationSoundGoesAgainUntilTheRelayKeepsIt() {
        let older = Data(#"{"installation": {"preferences": {"feed_report": true}}}"#.utf8)
        let newer = Data(#"{"installation": {"preferences": {"notification_sound": "lantern"}}}"#.utf8)
        XCTAssertFalse(PushNotificationService.relayKeepsSound(older))
        XCTAssertTrue(PushNotificationService.relayKeepsSound(newer))
        XCTAssertTrue(PushNotificationService.resendsSound(relayCapabilities: ["notification-sounds"], relayKeepsSound: false))
        XCTAssertTrue(PushNotificationService.resendsSound(relayCapabilities: ["notification-sounds"], relayKeepsSound: nil))
        XCTAssertFalse(PushNotificationService.resendsSound(relayCapabilities: ["notification-sounds"], relayKeepsSound: true))
        XCTAssertFalse(PushNotificationService.resendsSound(relayCapabilities: ["feed-reports"], relayKeepsSound: false))
    }

    /// The pick changes which sound a push plays, never whether: the
    /// extension leaves a soundless push soundless.
    func testThePickedSoundGoesOnlyOnAPushThatMakesOne() throws {
        let silent = UNMutableNotificationContent()
        XCTAssertNil(NotificationSound.lantern.applied(to: silent).sound)

        let named = UNNotificationSound(named: UNNotificationSoundName("notification-chime.wav"))
        let sounded = UNMutableNotificationContent()
        sounded.sound = named
        let picked = try XCTUnwrap(NotificationSound.system.applied(to: sounded).sound)
        XCTAssertFalse(picked === named, "the relay's sound gives way to the pick")
    }
}
