//
//  NotificationDashboardOwnershipTests+DeviceToken.swift
//  Conduit
//
//  Conduit asks for its push token at every launch, and only a token the
//  relay doesn't have yet goes to it (notifier #119). An extension of the
//  ownership tests, which already swap in an in-memory Keychain: the test
//  planner needs no new entry.
//

import XCTest
@testable import Conduit

extension NotificationDashboardOwnershipTests {
    /// Issue 3592: a stored Generic stays Generic at launch, for the app and
    /// for the extension that reads the mirrored level.
    func testAStoredGenericStaysGenericAtLaunch() throws {
        var generic = ConduitNotificationPreferences()
        generic.detail = .generic
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(generic)),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        UserDefaults.standard.set(false, forKey: "conduit.notifications.detailChosen")
        let service = PushNotificationService(retryDelay: .zero)
        XCTAssertEqual(service.preferences.detail, .generic)
        XCTAssertFalse(NotificationSharedSettings.showChatNames)
        XCTAssertFalse(NotificationSharedSettings.showPreviews)
        XCTAssertNil(UserDefaults.standard.object(forKey: "conduit.notifications.detailChosen"), "#3558's marker goes")
    }

    func testOnlyAPushTokenTheRelayDoesNotHaveGoesToIt() async throws {
        // Saved before the relay's token was recorded.
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)

        var sent: [String?] = []
        service.sendRegistrationUpdate = { request in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            sent.append(body["device_token"] as? String)
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{}}"#.utf8), response)
        }
        defer { service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) } }

        // The first launch after updating sends the token once.
        service.didReceiveDeviceToken(Data([0xab, 0xcd]))
        try await waitUntil { self.savedDeviceToken() == "abcd" }
        XCTAssertEqual(sent, ["abcd"])

        // The same token at the next launch sends nothing; a new one does.
        service.didReceiveDeviceToken(Data([0xab, 0xcd]))
        service.didReceiveDeviceToken(Data([0x12, 0x34]))
        // What the relay accepted is kept for the next launch.
        try await waitUntil { self.savedDeviceToken() == "1234" }
        XCTAssertEqual(sent, ["abcd", "1234"])
    }

    func testAPushTokenTheRelayRefusesShowsInSettingsUntilItGoes() async throws {
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)

        var status = 503
        var attempts = 0
        service.sendRegistrationUpdate = { request in
            attempts += 1
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{}}"#.utf8), response)
        }
        defer { service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) } }

        service.didReceiveDeviceToken(Data([0xab, 0xcd]))
        try await waitUntil { service.lastError != nil }
        XCTAssertNil(savedDeviceToken(), "a refused token isn't recorded as accepted")

        // Coming back to the front delivers the same token again, and it goes.
        status = 200
        service.didReceiveDeviceToken(Data([0xab, 0xcd]))
        try await waitUntil { self.savedDeviceToken() == "abcd" && service.lastError == nil }
        XCTAssertEqual(attempts, 2)
    }

    func testAnyUpdateThatDeliversTheCurrentTokenClearsItsError() async throws {
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)

        var status = 503
        service.sendRegistrationUpdate = { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{}}"#.utf8), response)
        }
        defer { service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) } }

        service.didReceiveDeviceToken(Data([0xab, 0xcd]))
        try await waitUntil { service.lastError != nil }

        // A call token change carries the current push token too.
        status = 200
        service.updateVoIPToken("voip-1")
        try await waitUntil { self.savedDeviceToken() == "abcd" && service.lastError == nil }
    }

    func testALaunchThatHasntHeardFromTheRelayKeepsItsLocationToken() async throws {
        // The relay holds the location push token from the last launch.
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "locationToken": "10ca",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)

        var bodies: [[String: Any]] = []
        service.sendRegistrationUpdate = { request in
            bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{}}"#.utf8), response)
        }
        defer { service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) } }

        // Before the relay's metadata arrives, background sharing hands over
        // the token and a new push token goes: the location token is left
        // out (kept), never cleared (notifier #287).
        service.updateLocationToken("10ca")
        service.didReceiveDeviceToken(Data([0x12, 0x34]))
        try await waitUntil { self.savedDeviceToken() == "1234" }
        XCTAssertEqual(bodies.count, 1)
        XCTAssertFalse(bodies[0].keys.contains("location_token"))
    }

    func testTheLocationTokenChangesOnlyOnceTheRelayIsKnown() {
        func change(_ registered: String?, _ current: String?, reported: Bool = true, relay: Bool?) -> VoIPTokenChange {
            PushNotificationService.locationTokenChange(registered: registered, current: current, reported: reported,
                                                        relaySendsLocates: relay)
        }
        // The relay not heard from yet.
        XCTAssertEqual(change("a", nil, relay: nil), .keep)
        XCTAssertEqual(change(nil, "a", relay: nil), .keep)
        // The location monitor not heard from yet: its nil isn't "none".
        XCTAssertEqual(change("a", nil, reported: false, relay: true), .keep)
        XCTAssertEqual(change(nil, "a", relay: true), .set("a"))
        XCTAssertEqual(change("a", "a", relay: true), .keep)
        XCTAssertEqual(change("a", "b", relay: true), .set("b"))
        XCTAssertEqual(change("a", nil, relay: true), .clear)
        // A relay that doesn't send locates loses the token either way.
        XCTAssertEqual(change("a", "a", relay: false), .clear)
        XCTAssertEqual(change("a", nil, reported: false, relay: false), .clear)
        XCTAssertEqual(change(nil, "a", relay: false), .keep)
    }

    func testAWatchTokenAnotherIPhoneHoldsSaysSoUntilThePairingMovesIt() async throws {
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)

        // The Watch moved here from an iPhone whose registration still holds
        // its token (relay 0.23).
        var elsewhere = true
        var bodies: [[String: Any]] = []
        service.sendRegistrationUpdate = { request in
            bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            let json = elsewhere
                ? #"{"installation":{"voip":true,"watch_voip":false,"watch_voip_elsewhere":true}}"#
                : #"{"installation":{"voip":true,"watch_voip":true}}"#
            return (Data(json.utf8), response)
        }
        defer {
            service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) }
            service.updateWatchVoIPToken(nil, engine: nil)
        }

        service.updateVoIPToken("0123")
        service.updateWatchVoIPToken("4567", engine: nil)
        try await waitUntil { service.watchRingsForAnotherIPhone }

        // A pairing moved here took it: the next update sends it again, and
        // the notice goes.
        elsewhere = false
        service.updateWatchVoIPToken("4567", engine: nil)
        try await waitUntil { !service.watchRingsForAnotherIPhone }
        XCTAssertEqual(bodies.last?["watch_voip_token"] as? String, "4567")
    }

    func testAWatchTokenTheRelayLetGoGoesWithTheNextChange() async throws {
        // The relay held this Watch's token for this iPhone, then let it go
        // when the pairing moved to another iPhone.
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "voipToken": "0123",
            "watchVoipToken": "4567",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        // The Watch reported it at an earlier launch.
        UserDefaults.standard.set("4567", forKey: PushNotificationService.watchVoIPTokenKey)
        let service = PushNotificationService(retryDelay: .zero)
        var bodies: [[String: Any]] = []
        service.sendRegistrationUpdate = { request in
            bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{"voip":true,"watch_voip":false}}"#.utf8), response)
        }
        defer {
            service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) }
            service.updateWatchVoIPToken(nil, engine: nil)
        }

        service.updateVoIPToken("0123")
        // A new push token: the Watch's is left out as held, and the answer
        // says the relay doesn't have it, so it isn't recorded as held.
        service.didReceiveDeviceToken(Data([0x12, 0x34]))
        try await waitUntil { self.savedDeviceToken() == "1234" }
        XCTAssertFalse(try XCTUnwrap(bodies.first).keys.contains("watch_voip_token"))
        XCTAssertNil(savedWatchToken())

        // The next update sends it again.
        service.updateLocationToken(nil)
        try await waitUntil { bodies.last?["watch_voip_token"] as? String == "4567" }
    }

    func testAWatchBackWithThisIPhoneSendsItsTokenThoughTheRegistrationHoldsIt() async throws {
        // This registration last held the Watch's token; the relay moved it
        // to another iPhone since, with no update here to hear of it.
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "voipToken": "0123",
            "watchVoipToken": "4567",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        UserDefaults.standard.set("4567", forKey: PushNotificationService.watchVoIPTokenKey)
        let service = PushNotificationService(retryDelay: .zero)
        var bodies: [[String: Any]] = []
        service.sendRegistrationUpdate = { request in
            bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"installation":{"voip":true,"watch_voip":false,"watch_voip_elsewhere":true}}"#.utf8), response)
        }
        defer {
            service.sendRegistrationUpdate = { _ in throw URLError(.cancelled) }
            service.updateWatchVoIPToken(nil, engine: nil)
        }

        service.updateVoIPToken("0123")
        // The Watch reports the same token at its launch: it goes anyway,
        // and the answer says another iPhone holds it.
        service.updateWatchVoIPToken("4567", engine: nil)
        try await waitUntil { service.watchRingsForAnotherIPhone }
        XCTAssertEqual(bodies.first?["watch_voip_token"] as? String, "4567")
        XCTAssertNil(savedWatchToken())

        // Watch calls turned off there: it rings nowhere, so the notice goes.
        service.updateWatchVoIPToken(nil, engine: nil)
        XCTAssertFalse(service.watchRingsForAnotherIPhone)
    }

    /// Issue 3502: the relay forgot this iPhone. It registers again once a
    /// launch, and a failure keeps the old registration for the next one.
    func testRegisteringAgainAfterTheRelayForgotHappensOnceAndAFailureKeepsTheOld() async throws {
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)
        service.didReceiveDeviceToken(Data([0xab, 0xcd]))

        var creates = 0
        service.sendRegistrationCreate = { request in
            creates += 1
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/installations")
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 500, httpVersion: nil, headerFields: nil))
            return (Data(#"{"error":"down"}"#.utf8), response)
        }
        defer { service.sendRegistrationCreate = { _ in throw URLError(.cancelled) } }

        await service.registerAgainAfterRelayForgot()
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(service.installationID, "installation-1", "a failure keeps the old registration")
        XCTAssertNil(service.forgottenInstallationID)
        XCTAssertNotNil(service.lastError)

        // Once a launch: the next try waits for the next launch.
        await service.registerAgainAfterRelayForgot()
        XCTAssertEqual(creates, 1)
    }

    func testRegisteringAgainAfterTheRelayForgotTakesTheNewInstallation() async throws {
        let stored: [String: Any] = [
            "credential": "credential-1",
            "installationID": "installation-1",
            "relayURL": "https://relay.example.com",
            "deviceToken": "abcd",
            "preferences": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ConduitNotificationPreferences())),
        ]
        KeychainHelper.savePushRegistration(try JSONSerialization.data(withJSONObject: stored))
        let service = PushNotificationService(retryDelay: .zero)
        service.didReceiveDeviceToken(Data([0xab, 0xcd]))

        var creates = 0
        service.sendRegistrationCreate = { request in
            creates += 1
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"credential":"credential-2","installation":{"id":"installation-2"}}"#.utf8), response)
        }
        // The metadata read after it: no live request.
        service.sendMetaRequest = { _ in throw URLError(.notConnectedToInternet) }
        defer {
            service.sendRegistrationCreate = { _ in throw URLError(.cancelled) }
            service.sendMetaRequest = { _ in throw URLError(.cancelled) }
        }

        await service.registerAgainAfterRelayForgot()
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(service.installationID, "installation-2")
        XCTAssertEqual(service.forgottenInstallationID, "installation-1", "the old one's pairings go next")
        XCTAssertFalse(service.relayForgotRegistration)
        await service.registerAgainAfterRelayForgot()
        XCTAssertEqual(creates, 1, "once a launch")
    }

    /// Issue 3502: removing the forgotten installation's pairing. A 404 or
    /// 409 means nothing of it is left; any other failure is tried again.
    func testTheForgottenPairingsRemovalCountsARefusalAsGone() async {
        func removal(_ answer: Result<[String: Any], Error>) async -> (Bool, String?, String?) {
            var path: String?
            var sentID: String?
            let removed = await AppState.removeForgottenPairing("installation-1", profile: "work") { requestPath, body in
                path = requestPath
                sentID = body["installation_id"] as? String
                return try answer.get()
            }
            return (removed, path, sentID)
        }
        let done = await removal(.success(["ok": true, "devices": [[String: Any]]()]))
        XCTAssertTrue(done.0)
        XCTAssertEqual(done.2, "installation-1")
        XCTAssertTrue(done.1?.contains("work") == true, done.1 ?? "")
        let notPaired = await removal(.failure(DashboardTicketBridgeError.http(status: 404, detail: "")))
        XCTAssertTrue(notPaired.0, "404: not paired with that device")
        let profileUnpaired = await removal(.failure(DashboardTicketBridgeError.http(status: 409, detail: "")))
        XCTAssertTrue(profileUnpaired.0, "409: the profile isn't paired")
        let down = await removal(.failure(DashboardTicketBridgeError.http(status: 500, detail: "")))
        XCTAssertFalse(down.0, "tried again on a later refresh")
        let unconfirmed = await removal(.success(["ok": false]))
        XCTAssertFalse(unconfirmed.0)
    }

    private func savedWatchToken() -> String? {
        guard let saved = KeychainHelper.loadPushRegistration(),
              let json = try? JSONSerialization.jsonObject(with: saved) as? [String: Any] else { return nil }
        return json["watchVoipToken"] as? String
    }

    private func savedDeviceToken() -> String? {
        guard let saved = KeychainHelper.loadPushRegistration(),
              let json = try? JSONSerialization.jsonObject(with: saved) as? [String: Any] else { return nil }
        return json["deviceToken"] as? String
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("condition not met in time")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
