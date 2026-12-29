//
//  ConduitExternalLinkTests.swift
//  ConduitTests
//
//  `conduit://session/<id>` opened by another app (a notification, a
//  Shortcut): only plain chat links are accepted from outside; bot and
//  Settings links open only from inside the app. Written as
//  an extension of the existing link suite: the CI test planner was
//  at capacity for new XCTestCase classes when this file landed.
//

import XCTest
@testable import Conduit

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    func testExternalSessionLinkOpensThatChat() throws {
        let url = try XCTUnwrap(URL(string: "conduit://session/20261009_160855_d213a4"))
        XCTAssertEqual(ConduitAppLink(externalURL: url), .session(id: "20261009_160855_d213a4"))
    }

    func testExternalLinkSchemeAndHostAreCaseInsensitive() throws {
        let url = try XCTUnwrap(URL(string: "CONDUIT://Session/20261009_160855_d213a4"))
        XCTAssertEqual(ConduitAppLink(externalURL: url), .session(id: "20261009_160855_d213a4"))
    }

    func testExternalBotLinksStayInsideTheApp() throws {
        let url = try XCTUnwrap(URL(string: "conduit://bot/researcher"))
        XCTAssertNotNil(ConduitAppLink(url: url))
        XCTAssertNil(ConduitAppLink(externalURL: url))
    }

    func testExternalMalformedOrForeignLinksAreIgnored() throws {
        for raw in [
            "conduit://session/",
            "conduit://session/a/b",
            "conduit://other/abc",
            "https://session/abc",
            "conduit://session/abc%20def",
            "conduit://session/abc%0Adef",
            "conduit://session/" + String(repeating: "a", count: 129)
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(ConduitAppLink(externalURL: url), raw)
        }
    }

    /// `conduit://new` (issue 3389): every part optional, read from
    /// outside as from inside, and written back the same way.
    func testNewChatLinkReadsItsParts() throws {
        let url = try XCTUnwrap(URL(string: "conduit://new?text=Plan%20the%20trip%0Afor%20May&profile=work&title=%20Trip%20&send=1"))
        let expected = ConduitAppLink.newChat(NewChatLink(text: "Plan the trip\nfor May", profile: "work", title: "Trip", sends: true))
        XCTAssertEqual(ConduitAppLink(url: url), expected)
        XCTAssertEqual(ConduitAppLink(externalURL: url), expected)
        XCTAssertEqual(ConduitAppLink(url: expected.url), expected)

        let bare = try XCTUnwrap(URL(string: "conduit://new"))
        guard case .newChat(let plain)? = ConduitAppLink(externalURL: bare) else { return XCTFail("conduit://new opens a new chat") }
        XCTAssertTrue(plain.isPlainNewChat)
        XCTAssertFalse(plain.sends)
        XCTAssertEqual(ConduitAppLink.newChat(plain).url.absoluteString, "conduit://new")

        let quiet = try XCTUnwrap(URL(string: "conduit://new?text=hi&send=0"))
        guard case .newChat(let unsent)? = ConduitAppLink(externalURL: quiet) else { return XCTFail() }
        XCTAssertFalse(unsent.sends, "send=0 is the default")
        let spelled = try XCTUnwrap(URL(string: "conduit://new?text=hi&send=true"))
        guard case .newChat(let notOne)? = ConduitAppLink(externalURL: spelled) else { return XCTFail() }
        XCTAssertFalse(notOne.sends, "only send=1 sends, as the docs say")
        let blank = try XCTUnwrap(URL(string: "conduit://new?text=%20%20&title=&profile="))
        guard case .newChat(let empty)? = ConduitAppLink(externalURL: blank) else { return XCTFail() }
        XCTAssertEqual(empty, NewChatLink(), "blank parts are left out")
    }

    func testNewChatLinkRefusesAnOddProfileOrPath() throws {
        for raw in ["conduit://new?profile=a%20b&text=hi", "conduit://new/extra?text=hi"] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(ConduitAppLink(externalURL: url), raw)
        }
        let long = String(repeating: "t", count: 200)
        let titled = try XCTUnwrap(URL(string: "conduit://new?title=" + long))
        guard case .newChat(let request)? = ConduitAppLink(url: titled) else { return XCTFail() }
        XCTAssertEqual(request.title?.count, NewChatLink.maximumTitleCharacters)
    }

    func testExternalLinkLongestAcceptedIDStillOpens() throws {
        let id = String(repeating: "a", count: 128)
        let url = try XCTUnwrap(URL(string: "conduit://session/" + id))
        XCTAssertEqual(ConduitAppLink(externalURL: url), .session(id: id))
    }

    func testSessionLinkCarriesItsProfile() throws {
        let link = ConduitAppLink.session(id: "20261009_160855_d213a4", profile: "work")
        XCTAssertEqual(link.url.absoluteString, "conduit://session/20261009_160855_d213a4?profile=work")
        XCTAssertEqual(ConduitAppLink(url: link.url), link)
        XCTAssertEqual(ConduitAppLink(externalURL: link.url), link)
        let blank = try XCTUnwrap(URL(string: "conduit://session/abc?profile="))
        XCTAssertEqual(ConduitAppLink(externalURL: blank), .session(id: "abc"), "a blank profile is the profile in use")
    }

    func testSessionLinkCarriesItsDashboard() throws {
        let dashboard = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
        let link = ConduitAppLink.session(id: "abc", profile: "work", dashboard: dashboard)
        XCTAssertEqual(link.url.absoluteString, "conduit://session/abc?profile=work&dashboard=\(dashboard)")
        XCTAssertEqual(ConduitAppLink(url: link.url), link)
        XCTAssertEqual(ConduitAppLink(externalURL: link.url), link)
        let odd = try XCTUnwrap(URL(string: "conduit://session/abc?dashboard=a%20b"))
        XCTAssertNil(ConduitAppLink(externalURL: odd))
    }

    /// A Live Activity's link outlives a dashboard switch: it opens on the
    /// dashboard it names, the way that dashboard's notification would.
    func testLinkToAChatOnAnotherDashboardOpensLikeItsNotification() throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        let other = UUID()
        appState.openAppLink(.session(id: "work-chat", profile: "work", dashboard: other.uuidString))
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(
            PushNotificationService.shared.pendingTarget,
            ConduitNotificationTarget(
                profile: "work", sessionId: "work-chat", dashboardID: other, type: nil, isChatLink: true
            )
        )
    }

    func testLinkToAnotherDashboardNeverEndsACall() throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        appState.isNativeHermesCallActive = true
        let routedBefore = PushNotificationService.shared.pendingTarget
        let dashboardBefore = appState.activeDashboardID
        appState.openAppLink(.session(id: "work-chat", dashboard: UUID().uuidString))
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("End the call to open a chat in another workspace."))
        XCTAssertEqual(PushNotificationService.shared.pendingTarget, routedBefore, "nothing is routed")
        XCTAssertEqual(appState.activeDashboardID, dashboardBefore)
    }

    /// A chat link routed before a call started can be opened after it
    /// did: the dashboard switch it needs would end the call, so it stops.
    func testRoutedLinkToAnotherDashboardNeverEndsACallThatStartedSince() async throws {
        let defaults = makeScratchDefaults("ConduitExternalLink")
        let current = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://links.example")
        let other = SavedDashboard(id: UUID(), label: "Studio", normalizedURL: "https://studio.example")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current, other])
        )
        appState.isNativeHermesCallActive = true
        let opened = await appState.openNotificationTarget(ConduitNotificationTarget(
            profile: nil, sessionId: "work-chat", dashboardID: other.id, type: nil, isChatLink: true
        ))
        XCTAssertFalse(opened)
        XCTAssertEqual(appState.activeDashboardID, current.id)
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("End the call to open a chat in another workspace."))
    }

    func testLinkNamingTheDashboardInUseStaysOnIt() throws {
        let defaults = makeScratchDefaults("ConduitExternalLink")
        let current = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://links.example")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current])
        )
        defer { clearRoutedLink() }
        let routedBefore = PushNotificationService.shared.pendingTarget
        appState.openAppLink(.session(id: "work-chat", profile: "default", dashboard: current.id.uuidString))
        XCTAssertNil(appState.errorMessage, "the dashboard it names is the one in use")
        XCTAssertEqual(PushNotificationService.shared.pendingTarget, routedBefore, "it opens here, not through a notification")
        XCTAssertEqual(appState.activeDashboardID, current.id)
    }

    func testExternalLinkWithAnOddProfileIsIgnored() throws {
        for raw in [
            "conduit://session/abc?profile=a%20b",
            "conduit://session/abc?profile=a%2Fb",
            "conduit://session/abc?profile=" + String(repeating: "a", count: 129)
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(ConduitAppLink(externalURL: url), raw)
        }
    }

    func testLinkToAChatOnAnotherProfileOpensLikeItsNotification() async throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        await appState.routeLinkedSession("work-chat", toProfile: "Work")
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(
            PushNotificationService.shared.pendingTarget,
            ConduitNotificationTarget(
                profile: "work", sessionId: "work-chat", dashboardID: appState.activeDashboardID, type: nil, isChatLink: true
            )
        )
    }

    /// A tap on another profile's chat in All carries the row it tapped
    /// and its stored id, so the open takes the row once the switch is
    /// done instead of reading that profile's list first.
    func testATapInAllCarriesItsRowToTheRoute() async throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        let row = SessionSummary(
            id: "work-runtime",
            storedSessionId: "work-chat",
            alternateIds: [],
            title: "Work chat",
            model: "Hermes",
            updatedLabel: "now",
            profile: "work",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        await appState.routeLinkedSession(row.id, toProfile: "work", listedRow: row)
        let routed = try XCTUnwrap(PushNotificationService.shared.pendingTarget)
        XCTAssertEqual(routed.sessionId, "work-runtime")
        XCTAssertEqual(routed.durableSessionID, "work-chat")
        XCTAssertEqual(routed.listedRow, row)
        XCTAssertTrue(routed.isChatLink)
    }

    func testLinkToAnotherProfileNeverEndsACall() async throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        appState.isNativeHermesCallActive = true
        await appState.routeLinkedSession("work-chat", toProfile: "work")
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("End the call to open a chat in another profile."))
        XCTAssertNotEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
        XCTAssertEqual(appState.activeProfile, "default")
    }

    func testLinkToABotsChatOpensItThroughItsBotWithoutASwitch() async throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        appState.noteBotChatSessionForTesting("work-chat", profile: "atlas")
        appState.isNativeHermesCallActive = true
        await appState.routeLinkedSession("work-chat", toProfile: "work")
        XCTAssertNotEqual(appState.pinSyncNotice?.message, AppLocalization.string("End the call to open a chat in another profile."))
        XCTAssertNotEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
        XCTAssertEqual(appState.activeProfile, "default")
    }

    func testLinkToAProfileTheDashboardDoesNotListOpensNothing() async throws {
        let appState = try makeLinkAppState(listedOnHost: ["default", "work"])
        defer { clearRoutedLink() }
        await appState.routeLinkedSession("work-chat", toProfile: "ghost")
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("That chat is no longer available."))
        XCTAssertNotEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
    }

    func testLinkToAProfileNewerThanTheSavedListOpensOnceTheListIsRead() async throws {
        let appState = try makeLinkAppState(listedOnHost: ["default", "work", "Research"])
        defer { clearRoutedLink() }
        await appState.routeLinkedSession("work-chat", toProfile: "research")
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(PushNotificationService.shared.pendingTarget?.profile, "Research")
        XCTAssertEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
    }

    func testLinkToAnUnlistedProfileWhileOfflineSaysSo() async throws {
        for appState in [try makeLinkAppState(), try makeLinkAppState(hostListFails: true)] {
            defer { clearRoutedLink() }
            await appState.routeLinkedSession("work-chat", toProfile: "research")
            XCTAssertEqual(
                appState.errorMessage,
                AppLocalization.string("Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment.")
            )
            XCTAssertNotEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
        }
    }

    func testAvatarShapeTipLinkOpensAppearanceOnlyInsideTheApp() throws {
        let url = try XCTUnwrap(URL(string: "conduit://settings/appearance"))
        XCTAssertEqual(ConduitAppLink(url: url), .settings(.appearance))
        XCTAssertEqual(ConduitAppLink.settings(.appearance).url, url)
        XCTAssertNil(ConduitAppLink(externalURL: url), "Another app can't open Settings")

        let appState = try makeLinkAppState()
        appState.openAppLink(.settings(.appearance))
        XCTAssertEqual(appState.settingsLinkRequest, .appearance, "MainView opens Settings at Appearance")
    }

    func testSettingsLinkOpensCallsFromHermesOnlyInsideTheApp() throws {
        let url = try XCTUnwrap(URL(string: "conduit://settings/calls"))
        XCTAssertEqual(ConduitAppLink(url: url), .settings(.calls))
        XCTAssertEqual(ConduitAppLink.settings(.calls).url, url)
        XCTAssertEqual(ConduitAppLink(url: try XCTUnwrap(URL(string: "conduit://Settings/Calls"))), .settings(.calls))
        XCTAssertNil(ConduitAppLink(url: try XCTUnwrap(URL(string: "conduit://settings/gateway"))), "Only pages Hermes links to")
        XCTAssertNil(ConduitAppLink(externalURL: url), "Another app can't open Settings")
        XCTAssertEqual(ConduitAppLink.removingLinks(from: "Turn them on under [Calls from Hermes](conduit://settings/calls)."), "Turn them on under.")

        let appState = try makeLinkAppState()
        appState.openAppLink(.settings(.calls))
        XCTAssertEqual(appState.settingsLinkRequest, .calls, "MainView opens Settings at the page")
        XCTAssertEqual(appState.activeProfile, "default")
    }

    func testLinkNamingTheProfileInUseStaysOnIt() throws {
        let appState = try makeLinkAppState()
        defer { clearRoutedLink() }
        appState.openAppLink(.session(id: "work-chat", profile: "default"))
        XCTAssertNotEqual(PushNotificationService.shared.pendingTarget?.sessionId, "work-chat")
        XCTAssertEqual(appState.activeProfile, "default")
    }

    /// Conduit on the default profile of a dashboard that also lists "work".
    /// With `listedOnHost` it is connected, and reading the host's profile
    /// list returns those names; with `hostListFails` it is connected and
    /// the read fails.
    private func makeLinkAppState(listedOnHost: [String]? = nil, hostListFails: Bool = false) throws -> AppState {
        let defaults = makeScratchDefaults("ConduitExternalLink")
        var loader: (@MainActor () async throws -> [String: Any])?
        if hostListFails {
            loader = { throw URLError(.timedOut) }
        } else if let listedOnHost {
            loader = { ["profiles": listedOnHost] }
        }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, profileDiscoveryLoader: loader)
        appState.profiles = ["default", "work"]
        if loader != nil {
            appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(
                baseURL: "https://links.example",
                pendingRequests: DashboardTicketBridgePendingRequests(),
                readinessPollAttempts: 0,
                readinessPollInterval: .milliseconds(1)
            ))
            appState.isConnected = true
        }
        return appState
    }

    /// Clears a link these tests routed, so it can't reach another test.
    private func clearRoutedLink() {
        if let target = PushNotificationService.shared.pendingTarget, target.isChatLink {
            PushNotificationService.shared.clearPendingTarget(target)
        }
    }

    func testExternalLinkSchemeIsRegistered() throws {
        let types = try XCTUnwrap(Bundle(for: AppState.self).object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertTrue(schemes.contains(ConduitAppLink.scheme))
    }

    func testGmailQuerySchemeIsRegistered() throws {
        let schemes = try XCTUnwrap(Bundle(for: AppState.self).object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String])
        XCTAssertTrue(schemes.contains(GmailAppLink.scheme))
    }

    func testGmailHexThreadLinksRewriteToGmailAppScheme() throws {
        let cases: [(String, String)] = [
            (
                "https://mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/0/?authuser=alice@example.com#inbox/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/alice@example.com/#sent/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/0/?authuser=alice@example.com#label/Receipts/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/0/?authuser=alice@example.com#label/Work/Sub/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/0/?authuser=alice@example.com#search/return+policy/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://mail.google.com/mail/u/0/?authuser=alice@example.com#category/updates/1a2191415ee8986c",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            ),
            (
                "https://MAIL.GOOGLE.COM/mail/ca/u/0/?authuser=alice@example.com#all/1A2191415EE8986C",
                "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
            )
        ]
        for (raw, expected) in cases {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertEqual(GmailAppLink.appURL(for: url)?.absoluteString, expected, raw)
        }
    }

    func testGmailOpaqueAliasesAndNonThreadLinksStayHTTPS() throws {
        for raw in [
            "https://mail.google.com/mail/u/0/?authuser=alice@example.com#inbox/FMfcgzQXKabc123def456",
            "https://mail.google.com/mail/u/0/#inbox/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=0#inbox/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=notanemail#inbox/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=alice@example.com#inbox",
            "https://mail.google.com/mail/?authuser=alice@example.com#label/Work",
            "https://mail.google.com/mail/?authuser=alice@example.com#settings/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=alice@example.com&view=pt#all/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=alice@example.com#inbox/1a2191415ee8986c?compose=new",
            "https://mail.google.com/mail/?authuser=alice@example.com#all/deadbeef",
            "https://mail.google.com/mail/?authuser=alice@example.com#all/0000000000000000",
            "https://mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c0",
            "https://mail.google.com/chat/?authuser=alice@example.com#all/1a2191415ee8986c",
            "https://mail.google.com.example.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c",
            "https://calendar.google.com/calendar/event?eid=abc",
            "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com"
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(GmailAppLink.appURL(for: url), raw)
        }
    }

    func testGmailAppLinkSkipsMacAndDevicesWithoutGmail() throws {
        let url = try XCTUnwrap(URL(string: "https://mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c"))
        XCTAssertNotNil(GmailAppLink.resolvedAppURL(for: url, enabled: true, onMac: false) { _ in true })
        XCTAssertNil(GmailAppLink.resolvedAppURL(for: url, enabled: true, onMac: true) { _ in true })
        XCTAssertNil(GmailAppLink.resolvedAppURL(for: url, enabled: true, onMac: false) { _ in false })
        XCTAssertTrue(GmailAppLink.isAvailable(onMac: false))
        XCTAssertFalse(GmailAppLink.isAvailable(onMac: true))
    }

    /// Off until chosen, a new choice taken at the next tap, and nothing
    /// asked of the system while it's off.
    func testGmailAppLinkIsOffUntilTurnedOn() throws {
        let suite = "GmailAppLinkTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "https://mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c"))
        var asked: [URL] = []
        var opened: [String] = []
        func tap() -> Bool {
            GmailAppLink.openIfApplicable(
                url, enabled: GmailAppLink.isEnabled(in: defaults), onMac: false,
                canOpen: { asked.append($0); return true },
                open: { url, done in opened.append(url.scheme ?? ""); done(true) }
            )
        }
        XCTAssertFalse(tap(), "the caller opens the web address, as before")
        XCTAssertTrue(asked.isEmpty)
        defaults.set(true, forKey: GmailAppLink.preferenceKey)
        XCTAssertTrue(tap())
        XCTAssertEqual(opened, ["googlegmail"])
        defaults.set(false, forKey: GmailAppLink.preferenceKey)
        XCTAssertFalse(tap())
        XCTAssertEqual(opened, ["googlegmail"])
        XCTAssertEqual(asked.count, 1)
    }

    /// A refused hand-off opens the link as written, once; every other link
    /// is left to the caller.
    func testGmailAppLinkFallsBackToTheLinkAsWritten() throws {
        let raw = "https://mail.google.com/mail/u/0/?authuser=alice@example.com#label/Work%2FSub/1a2191415ee8986c"
        let url = try XCTUnwrap(URL(string: raw))
        var opened: [String] = []
        func tap(_ url: URL, onMac: Bool = false, takes: Bool) -> Bool {
            GmailAppLink.openIfApplicable(
                url, enabled: true, onMac: onMac, canOpen: { _ in true },
                open: { url, done in opened.append(url.absoluteString); done(takes) }
            )
        }
        XCTAssertTrue(tap(url, takes: false))
        XCTAssertEqual(opened, ["googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account=alice@example.com", raw])
        opened = []
        XCTAssertTrue(tap(url, takes: true))
        XCTAssertEqual(opened.count, 1)
        opened = []
        XCTAssertFalse(tap(url, onMac: true, takes: true))
        for other in ["https://example.com/", "todoist://task?id=1", "mailto:alice@example.com", "conduit://session/abc", "https://mail.google.com/"] {
            XCTAssertFalse(tap(try XCTUnwrap(URL(string: other)), takes: true), other)
        }
        XCTAssertTrue(opened.isEmpty)
    }

    /// Links that name no single account stay on the web rather than open
    /// under a guess.
    func testGmailLinksWithAnUnsureAccountStayHTTPS() throws {
        for raw in [
            "https://mail.google.com/mail/u/bob@example.com/?authuser=alice@example.com#all/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=alice@example.com&authuser=bob@example.com#all/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=1&authuser=alice@example.com#all/1a2191415ee8986c",
            "https://mail.google.com/mail/u/alice@example.com/?authuser=1#all/1a2191415ee8986c",
            "https://mail.google.com/mail/?authuser=alice@example.com%26x=y#all/1a2191415ee8986c",
            "https://alice@mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c",
            "https://mail.google.com:8443/mail/?authuser=alice@example.com#all/1a2191415ee8986c",
            "http://mail.google.com/mail/?authuser=alice@example.com#all/1a2191415ee8986c",
            // A nested label's own list, not a conversation in it.
            "https://mail.google.com/mail/?authuser=alice@example.com#label/Work%2F1a2191415ee8986c"
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(GmailAppLink.appURL(for: url), raw)
        }
    }

    func testGmailLinksKeepPlusAddressesAndEncodedLabels() throws {
        let thread = "googlegmail://conversation/?conversationID=thread-f:1882945829168781420&account="
        for (raw, account) in [
            ("https://mail.google.com/mail/?authuser=alice+work@example.com#all/1a2191415ee8986c", "alice%2Bwork@example.com"),
            ("https://mail.google.com/mail/?authuser=alice%2Bwork%40example.com#all/1a2191415ee8986c", "alice%2Bwork@example.com"),
            ("https://mail.google.com/mail/u/alice%40example.com/#all/1a2191415ee8986c", "alice@example.com"),
            ("https://mail.google.com/mail/u/Alice@example.com/?authuser=alice@example.com#all/1a2191415ee8986c", "alice@example.com"),
            ("https://mail.google.com/mail/u/?authuser=alice@example.com#all/1a2191415ee8986c", "alice@example.com"),
            ("https://mail.google.com/mail/?authuser=alice@example.com#label/Work%3F/1a2191415ee8986c", "alice@example.com")
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertEqual(GmailAppLink.appURL(for: url)?.absoluteString, thread + account, raw)
        }
    }
}
