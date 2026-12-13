import XCTest
@testable import Conduit

final class WidgetSnapshotTests: XCTestCase {
    func testSnapshotRoundTripKeepsDashboardAndBotIdentity() throws {
        let first = WidgetWorkspaceID(dashboardID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, profile: "家庭")
        let second = WidgetWorkspaceID(dashboardID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, profile: "家庭")
        let dashboard = WidgetConversationReference(kind: .dashboard, scopeProfile: "家庭", botName: nil, botLabel: nil, sessionID: "same-id", isUnverified: false)
        let bot = WidgetConversationReference(kind: .bot, scopeProfile: "家庭", botName: "家庭", botLabel: "研究者", sessionID: "same-id", isUnverified: false)
        let one = WidgetWorkspaceSnapshot(id: first, dashboardLabel: "One", profileLabel: "家庭", lastConversation: dashboard, choices: [], recency: 2)
        let two = WidgetWorkspaceSnapshot(id: second, dashboardLabel: "Two", profileLabel: "家庭", lastConversation: bot, choices: [], recency: 1)
        let original = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: first, workspaces: [one, two])
        let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    func testSnapshotBoundsPrioritizeLastPinnedRecent() {
        let workspaces = (0..<105).map { index in
            let ref = WidgetConversationReference(kind: .dashboard, scopeProfile: "p", botName: nil, botLabel: nil, sessionID: "s\(index)", isUnverified: false)
            let choices = (0..<25).map { n in
                WidgetConversationChoice(reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "p", botName: nil, botLabel: nil, sessionID: "c\(n)", isUnverified: false), title: "c\(n)", isPinned: n == 23, recency: Double(n))
            }
            let last = WidgetConversationChoice(reference: ref, title: "last", isPinned: false, recency: 0)
            return WidgetWorkspaceSnapshot(id: WidgetWorkspaceID(dashboardID: UUID(), profile: "p\(index)"), dashboardLabel: "D", profileLabel: "P", lastConversation: ref, choices: choices + [last], recency: Double(index))
        }
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: workspaces)
        XCTAssertEqual(snapshot.workspaces.count, 100)
        XCTAssertEqual(snapshot.workspaces[0].choices.count, 20)
        XCTAssertTrue(snapshot.workspaces[0].choices.contains { $0.title == "last" })
        XCTAssertTrue(snapshot.workspaces[0].choices.contains { $0.isPinned })
    }

    func testAtomicStoreRetainsValidSnapshotWhenWriteFails() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        let previous = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: [])
        XCTAssertTrue(try store.write(previous))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try store.write(WidgetSnapshot(appLanguage: "fr", currentWorkspaceID: nil, workspaces: [])))
        XCTAssertEqual(store.read(), previous)
    }

    func testMalformedOrUnknownSchemaProducesSetup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("launcher-v1.json")
        let store = WidgetSnapshotStore(directory: directory)
        try Data(#"{"schemaVersion":1,"appLanguage":"en","currentWorkspaceID":null,"workspaces":[]}"#.utf8).write(to: url)
        XCTAssertNotNil(store.read())
        try Data("{ truncated".utf8).write(to: url)
        XCTAssertNil(store.read())
        try Data(#"{"schemaVersion":999}"#.utf8).write(to: url)
        XCTAssertNil(store.read())
    }

    func testSelectionCapturesDisplayedWorkspaceAndDoesNotReplaceEvictedTarget() {
        let displayed = WidgetWorkspaceID(dashboardID: UUID(), profile: "p")
        let target = WidgetConversationReference(kind: .bot, scopeProfile: "bot", botName: "bot", botLabel: "B", sessionID: "gone", isUnverified: false)
        let workspace = WidgetWorkspaceSnapshot(id: displayed, dashboardLabel: "Dash", profileLabel: "Profile", lastConversation: target, choices: [], recency: 1)
        let entry = WidgetSelection.resolve(snapshot: WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: [workspace]), workspace: displayed, conversation: target)
        XCTAssertEqual(entry.resumeLink.workspace, displayed)
        XCTAssertEqual(entry.resumeLink.reference, target)
        let missing = WidgetSelection.resolve(snapshot: WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: []), workspace: displayed, conversation: target)
        XCTAssertEqual(missing.title, "Open Conduit to refresh")
        XCTAssertEqual(missing.resumeLink.workspace, displayed)
        XCTAssertEqual(missing.resumeLink.reference, target)
    }

    func testLabeledBotChoiceMatchesLabelFreeConfiguredIdentityAndDeduplicates() {
        let workspaceID = WidgetWorkspaceID(dashboardID: UUID(), profile: "dash")
        let labeled = WidgetConversationReference(kind: .bot, scopeProfile: "bot", botName: "bot", botLabel: "Researcher", sessionID: "same", isUnverified: false)
        let labelFree = WidgetConversationReference(kind: .bot, scopeProfile: "bot", botName: "bot", botLabel: nil, sessionID: "same", isUnverified: false)
        let choices = [
            WidgetConversationChoice(reference: labeled, title: "Research", isPinned: false, recency: 1),
            WidgetConversationChoice(reference: labelFree, title: "Duplicate", isPinned: false, recency: 2)
        ]
        let workspace = WidgetWorkspaceSnapshot(id: workspaceID, dashboardLabel: "Dash", profileLabel: "Profile", lastConversation: nil, choices: choices, recency: 1)
        XCTAssertEqual(workspace.choices.count, 1)
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: workspaceID, workspaces: [workspace])
        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: workspaceID, conversation: labelFree)
        XCTAssertEqual(entry.title, "Duplicate")
        XCTAssertEqual(entry.resumeLink.reference?.botName, "bot")
        XCTAssertNil(entry.resumeLink.reference?.botLabel)
    }

    func testMissingCurrentWorkspaceKeepsKnownIdentityInSafeRecoveryLinks() {
        let workspace = WidgetWorkspaceID(dashboardID: UUID(), profile: "current")
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: workspace, workspaces: [])
        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil)
        XCTAssertEqual(entry.title, "Open Conduit to refresh")
        XCTAssertEqual(entry.newChatLink?.workspace, workspace)
        XCTAssertEqual(entry.talkLink?.workspace, workspace)
        XCTAssertEqual(entry.resumeLink.action, .open)
        XCTAssertEqual(entry.resumeLink.workspace, workspace)
    }

    func testInvalidWorkspaceIdentityShowsGenericRecoveryWithoutCachedActions() {
        for profile in ["", String(repeating: "p", count: 513)] {
            let invalidID = WidgetWorkspaceID(dashboardID: UUID(), profile: profile)
            let reference = WidgetConversationReference(kind: .dashboard, scopeProfile: profile, botName: nil, botLabel: nil, sessionID: "private-session", isUnverified: false)
            let choice = WidgetConversationChoice(reference: reference, title: "Cached private title", isPinned: true, recency: 1)
            let workspace = WidgetWorkspaceSnapshot(id: invalidID, dashboardLabel: "Private dashboard", profileLabel: "Private profile", lastConversation: reference, choices: [choice], recency: 1)
            let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: invalidID, workspaces: [workspace])
            let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil)
            XCTAssertEqual(entry.title, "Open Conduit to refresh")
            XCTAssertEqual(entry.dashboardLabel, "")
            XCTAssertEqual(entry.profileLabel, "")
            XCTAssertEqual(entry.resumeLink.action, .open)
            XCTAssertNil(entry.resumeLink.workspace)
            XCTAssertNil(entry.newChatLink)
            XCTAssertNil(entry.talkLink)
        }
    }

    func testNoWorkspaceOffersOnlyUnscopedOpenRecovery() {
        let entry = WidgetSelection.resolve(snapshot: nil, workspace: nil, conversation: nil)
        XCTAssertEqual(entry.title, "Open Conduit")
        XCTAssertNil(entry.newChatLink)
        XCTAssertNil(entry.talkLink)
        XCTAssertEqual(entry.resumeLink, WidgetLaunchLink(url: URL(string: "conduit://widget/v1/open")!))
    }

    func testLongRTLTitleRoundTripsAndHiddenTitleRedactsDisplay() throws {
        let workspaceID = WidgetWorkspaceID(dashboardID: UUID(), profile: "عربي/家庭")
        let reference = WidgetConversationReference(kind: .dashboard, scopeProfile: workspaceID.profile, botName: nil, botLabel: nil, sessionID: "s", isUnverified: false)
        let title = String(repeating: "مرحبا 世界 ", count: 80)
        let choice = WidgetConversationChoice(reference: reference, title: title, isPinned: true, recency: 10)
        XCTAssertEqual(try JSONDecoder().decode(WidgetConversationChoice.self, from: JSONEncoder().encode(choice)).title, title)
        let workspace = WidgetWorkspaceSnapshot(id: workspaceID, dashboardLabel: "Dashboard", profileLabel: "Profile", lastConversation: reference, choices: [choice], recency: 1)
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: workspaceID, workspaces: [workspace])
        let visible = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil)
        let hidden = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil, hideTitle: true)
        XCTAssertEqual(hidden.title, "Resume chat")
        XCTAssertFalse([hidden.title, hidden.dashboardLabel, hidden.profileLabel].contains { $0.contains(title) })
        XCTAssertEqual(hidden.resumeLink, visible.resumeLink)
    }

    func testFixedWorkspaceConfigurationDoesNotFollowCurrent() {
        let current = workspace("current")
        let fixed = workspace("fixed")
        let fixedReference = reference(profile: fixed.profile, session: "fixed-chat")
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: current, workspaces: [
            workspaceSnapshot(current, last: reference(profile: current.profile, session: "current-chat")),
            workspaceSnapshot(fixed, last: fixedReference)
        ])

        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: fixed, conversation: nil)

        XCTAssertEqual(entry.resumeLink.action, .resume)
        XCTAssertEqual(entry.resumeLink.workspace, fixed)
        XCTAssertEqual(entry.resumeLink.reference, fixedReference)
        XCTAssertEqual(entry.newChatLink?.workspace, fixed)
        XCTAssertEqual(entry.talkLink?.workspace, fixed)
    }

    func testUnknownConfiguredEntityShowsRefresh() {
        let configured = workspace("evicted")
        let current = workspace("current")
        let configuredReference = reference(profile: configured.profile, session: "configured")
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: current, workspaces: [
            workspaceSnapshot(current, last: reference(profile: current.profile, session: "other"))
        ])

        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: configured, conversation: configuredReference)

        XCTAssertEqual(entry.title, "Open Conduit to refresh")
        XCTAssertEqual(entry.resumeLink.action, .resume)
        XCTAssertEqual(entry.resumeLink.workspace, configured)
        XCTAssertEqual(entry.resumeLink.reference, configuredReference)
        XCTAssertEqual(entry.newChatLink?.workspace, configured)
        XCTAssertEqual(entry.talkLink?.workspace, configured)
    }

    func testConfiguredConversationBelongsToSelectedWorkspace() throws {
        let first = workspace("same-profile")
        let second = WidgetWorkspaceID(dashboardID: UUID(), profile: first.profile)
        let firstReference = WidgetConversationReference(kind: .bot, scopeProfile: "helper", botName: "helper", botLabel: nil, sessionID: "same-session", isUnverified: false)
        let secondReference = WidgetConversationReference(kind: .bot, scopeProfile: "helper", botName: "helper", botLabel: nil, sessionID: "same-session", isUnverified: false)

        let encoded = WidgetEntityIdentifier.conversation(workspace: first, reference: firstReference)
        let decoded = try XCTUnwrap(WidgetEntityIdentifier.decodeConversation(encoded))

        XCTAssertEqual(decoded.workspace, first)
        XCTAssertNotEqual(decoded.workspace, second)
        XCTAssertEqual(decoded.reference, firstReference)
        XCTAssertNotEqual(WidgetEntityIdentifier.conversation(workspace: first, reference: firstReference), WidgetEntityIdentifier.conversation(workspace: second, reference: secondReference))

        let selectedSnapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: second, workspaces: [
            workspaceSnapshot(second, last: secondReference)
        ])
        let mismatched = WidgetSelection.resolve(snapshot: selectedSnapshot, workspace: second, conversation: decoded.reference, conversationWorkspace: decoded.workspace)
        XCTAssertEqual(mismatched.title, "Open Conduit to refresh")
        XCTAssertEqual(mismatched.resumeLink.action, .open)
        XCTAssertEqual(mismatched.resumeLink.workspace, second)
        XCTAssertNil(mismatched.resumeLink.reference)
    }

    func testConfiguredDashboardConversationFromOtherProfileKeepsWorkspaceActions() {
        let work = workspace("work")
        let personal = WidgetWorkspaceID(dashboardID: work.dashboardID, profile: "personal")
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: personal, workspaces: [
            workspaceSnapshot(personal, last: nil)
        ])

        let entry = WidgetSelection.resolve(
            snapshot: snapshot,
            workspace: nil,
            conversation: reference(profile: "work", session: "work-session"),
            conversationWorkspace: work
        )

        XCTAssertEqual(entry.title, "Open Conduit to refresh")
        XCTAssertEqual(entry.dashboardLabel, "personal")
        XCTAssertEqual(entry.profileLabel, "personal")
        XCTAssertEqual(entry.resumeLink.action, .open)
        XCTAssertEqual(entry.resumeLink.workspace, personal)
        XCTAssertEqual(entry.newChatLink?.action, .newChat)
        XCTAssertEqual(entry.newChatLink?.workspace, personal)
        XCTAssertEqual(entry.talkLink?.action, .talk)
        XCTAssertEqual(entry.talkLink?.workspace, personal)
    }

    func testNoWorkspaceShowsSetup() {
        let entry = WidgetSelection.resolve(snapshot: nil, workspace: nil, conversation: nil)

        XCTAssertEqual(entry.title, "Open Conduit")
        XCTAssertEqual(entry.resumeLink.action, .open)
        XCTAssertNil(entry.resumeLink.workspace)
        XCTAssertNil(entry.newChatLink)
        XCTAssertNil(entry.talkLink)
    }

    func testKnownWorkspaceWithoutChatKeepsNewChatAndTalk() {
        let selected = workspace("ready")
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: selected, workspaces: [
            workspaceSnapshot(selected, last: nil)
        ])

        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: selected, conversation: nil)

        XCTAssertEqual(entry.title, "Open Conduit")
        XCTAssertEqual(entry.resumeLink.action, .open)
        XCTAssertEqual(entry.resumeLink.workspace, selected)
        XCTAssertEqual(entry.newChatLink?.action, .newChat)
        XCTAssertEqual(entry.newChatLink?.workspace, selected)
        XCTAssertEqual(entry.talkLink?.action, .talk)
        XCTAssertEqual(entry.talkLink?.workspace, selected)
    }

    func testHideTitleKeepsGenericExactTargetLink() {
        let selected = workspace("private")
        let target = reference(profile: selected.profile, session: "target")
        let cached = WidgetConversationChoice(reference: target, title: "Resume chat", isPinned: false, recency: 1)
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: selected, workspaces: [
            WidgetWorkspaceSnapshot(id: selected, dashboardLabel: "Dashboard", profileLabel: "Profile", lastConversation: target, choices: [cached], recency: 1)
        ])

        let visible = WidgetSelection.resolve(snapshot: snapshot, workspace: selected, conversation: target)
        let hidden = WidgetSelection.resolve(snapshot: snapshot, workspace: selected, conversation: target, hideTitle: true)

        XCTAssertEqual(hidden.title, "Resume chat")
        XCTAssertEqual(hidden.resumeLink.action, .resume)
        XCTAssertEqual(hidden.resumeLink.workspace, selected)
        XCTAssertEqual(hidden.resumeLink.reference, target)
        XCTAssertEqual(hidden.resumeLink, visible.resumeLink)
    }

    private func workspace(_ profile: String) -> WidgetWorkspaceID {
        WidgetWorkspaceID(dashboardID: UUID(), profile: profile)
    }

    private func reference(profile: String, session: String) -> WidgetConversationReference {
        WidgetConversationReference(kind: .dashboard, scopeProfile: profile, botName: nil, botLabel: nil, sessionID: session, isUnverified: false)
    }

    private func workspaceSnapshot(_ id: WidgetWorkspaceID, last: WidgetConversationReference?) -> WidgetWorkspaceSnapshot {
        let choices = last.map { [WidgetConversationChoice(reference: $0, title: "Cached title", isPinned: false, recency: 1)] } ?? []
        return WidgetWorkspaceSnapshot(id: id, dashboardLabel: id.profile, profileLabel: id.profile, lastConversation: last, choices: choices, recency: 1)
    }

    // MARK: The Pulse widget (issue 2190)

    func testPulseWidgetLinkRoundTripsAndRefusesAnythingElse() throws {
        let dashboard = UUID()
        for link in [PulseWidgetLink(dashboardID: dashboard, card: 42), PulseWidgetLink(dashboardID: dashboard, card: nil)] {
            XCTAssertEqual(PulseWidgetLink(url: link.url), link)
        }
        let id = dashboard.uuidString
        for text in [
            "conduit://widget/pulse", "conduit://widget/pulse?card=3",
            "conduit://widget/pulse?dashboard=\(id)&card=0", "conduit://widget/pulse?dashboard=\(id)&card=x",
            "conduit://widget/pulse?dashboard=\(id)&dashboard=\(id)", "conduit://widget/pulse?dashboard=\(id)&extra=1",
            "conduit://widget/pulse/more?dashboard=\(id)", "conduit://session/pulse?dashboard=\(id)",
            "https://widget/pulse?dashboard=\(id)",
        ] {
            XCTAssertNil(PulseWidgetLink(url: try XCTUnwrap(URL(string: text))), text)
        }
        // Not a launcher link either: the widget route takes it first.
        XCTAssertNil(WidgetLaunchLink(url: PulseWidgetLink(dashboardID: dashboard, card: 1).url))
    }

    func testPulseWidgetReadKeepsSentRowsAndRecentNotes() throws {
        let dashboard = UUID()
        let now = Date()
        func row(_ id: Int, sentAt: Date? = nil) -> PulseWidgetCard {
            PulseWidgetCard(id: id, heading: "Promise", headline: "Card \(id)", sentence: "", offersDone: true,
                            offersDoIt: true, offersLater: true, sentAt: sentAt)
        }
        let previous = PulseWidgetSnapshot(
            dashboardID: dashboard, appLanguage: "en",
            cards: [row(1, sentAt: now.addingTimeInterval(-60)), row(2, sentAt: now.addingTimeInterval(-90_000)), row(3)],
            openCount: 3, nextLookAt: nil, quietUntil: nil, note: "Couldn't reach Hermes", noteAt: now.addingTimeInterval(-60))
        let fresh = PulseWidgetSnapshot(dashboardID: dashboard, appLanguage: "en", cards: [row(1), row(2), row(4)],
                                        openCount: 3, nextLookAt: nil, quietUntil: nil)
        let merged = fresh.merging(previous, now: now)
        // Sent in the last day and still open stays sent; older, it's offered again.
        XCTAssertNotNil(merged.cards[0].sentAt)
        XCTAssertNil(merged.cards[1].sentAt)
        XCTAssertNil(merged.cards[2].sentAt)
        XCTAssertEqual(merged.note, "Couldn't reach Hermes")
        // A read that reached the host answers the widget's own couldn't-reach note, not Do it's.
        let unreached = previous.with(note: .some("Couldn't reach Hermes"), noteAt: now.addingTimeInterval(-60),
                                      answeredByRead: true)
        XCTAssertNil(fresh.merging(unreached, now: now).note)
        XCTAssertTrue(try JSONDecoder().decode(PulseWidgetSnapshot.self, from: JSONEncoder().encode(unreached))
            .noteAnsweredByRead)
        // A later edit that keeps the note keeps what kind it is.
        XCTAssertTrue(unreached.with(cards: [row(1)]).noteAnsweredByRead)
        // A quarter of an hour on, the note is gone.
        XCTAssertNil(fresh.merging(previous, now: now.addingTimeInterval(16 * 60)).note)
        // Another dashboard's read keeps nothing.
        let other = PulseWidgetSnapshot(dashboardID: UUID(), appLanguage: "en", cards: [row(1)], openCount: 1,
                                        nextLookAt: nil, quietUntil: nil)
        XCTAssertNil(other.merging(previous, now: now).cards[0].sentAt)
        // A row taken off counts one fewer open card.
        XCTAssertEqual(previous.with(cards: [row(3)]).openCount, 1)
        let decoded = try JSONDecoder().decode(PulseWidgetSnapshot.self, from: JSONEncoder().encode(merged))
        XCTAssertEqual(decoded, merged)
    }

    func testPulseWidgetButtonWithoutAccessAsksToOpenConduit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PulseWidgetStore(directory: directory)
        let dashboard = UUID()
        let card = PulseWidgetCard(id: 7, heading: "Deadline", headline: "Insurance due", sentence: "",
                                   offersDone: true, offersDoIt: false, offersLater: true)
        try store.write(PulseWidgetSnapshot(dashboardID: dashboard, appLanguage: "en", cards: [card], openCount: 1,
                                            nextLookAt: nil, quietUntil: nil))
        await PulseWidgetHostActions.run(.done, card: 7, dashboard: dashboard.uuidString, access: nil, store: store)
        let kept = try XCTUnwrap(store.read())
        XCTAssertEqual(kept.cards.map(\.id), [7])
        XCTAssertEqual(kept.note, "Open Conduit to refresh")
        XCTAssertTrue(kept.noteAnsweredByRead, "a read that reaches the host answers the widget's own note")
        // A failed Do it's note is written without the flag, so a read leaves it for its quarter hour.
        XCTAssertFalse(kept.with(note: "Do it couldn't start").noteAnsweredByRead)
        XCTAssertTrue(store.remove())
        XCTAssertNil(store.read())
    }

    /// Issue 2213: a widget read that started before a Do it marked its row
    /// merges with what's saved when it writes, so the mark stays and the
    /// card can't be sent twice.
    func testPulseWidgetStoreUpdateKeepsAMarkWrittenAfterAnEarlierRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PulseWidgetStore(directory: directory)
        let dashboard = UUID()
        func card(_ sentAt: Date?) -> PulseWidgetCard {
            var card = PulseWidgetCard(id: 1, heading: "Reply", headline: "Mara asked about lunch", sentence: "",
                                       offersDone: true, offersDoIt: true, offersLater: true)
            card.sentAt = sentAt
            return card
        }
        func snapshot(_ sentAt: Date?) -> PulseWidgetSnapshot {
            PulseWidgetSnapshot(dashboardID: dashboard, appLanguage: "en", cards: [card(sentAt)], openCount: 1,
                                nextLookAt: nil, quietUntil: nil)
        }
        try store.write(snapshot(nil))
        let earlier = store.read()   // the widget's read starts here
        let sent = Date()
        XCTAssertTrue(store.update { $0?.with(cards: [card(sent)]) })   // the app's Do it marks the row
        let fromHost = snapshot(nil)
        // The old way loses the mark: it merges with the earlier read.
        XCTAssertNil(fromHost.merging(earlier).cards[0].sentAt)
        // Merging inside the update sees the mark.
        store.update { fromHost.merging($0) }
        XCTAssertEqual(try XCTUnwrap(store.read()).cards[0].sentAt?.timeIntervalSince1970 ?? 0,
                       sent.timeIntervalSince1970, accuracy: 0.001)
        // Nil leaves the file as it is, and an unchanged snapshot isn't written again.
        XCTAssertFalse(store.update { _ in nil })
        XCTAssertFalse(store.update { $0 })
    }

    // MARK: Small and large sizes (issue 1532)

    private func launcherSnapshot(chats count: Int, pinned: Set<Int> = []) -> (WidgetSnapshot, WidgetWorkspaceID, [WidgetConversationReference]) {
        let workspaceID = WidgetWorkspaceID(dashboardID: UUID(), profile: "p")
        let references = (0..<count).map {
            WidgetConversationReference(kind: .dashboard, scopeProfile: "p", botName: nil, botLabel: nil, sessionID: "s\($0)", isUnverified: false)
        }
        let choices = references.enumerated().map { index, reference in
            WidgetConversationChoice(reference: reference, title: "Chat \(index)", isPinned: pinned.contains(index), recency: Double(100 - index))
        }
        let workspace = WidgetWorkspaceSnapshot(id: workspaceID, dashboardLabel: "D", profileLabel: "P", lastConversation: references.first, choices: choices, recency: 1)
        return (WidgetSnapshot(appLanguage: "en", currentWorkspaceID: workspaceID, workspaces: [workspace]), workspaceID, references)
    }

    func testLargeSizeListsOtherSavedChatsPinnedFirstWithoutTheShownOne() throws {
        let (snapshot, workspaceID, references) = launcherSnapshot(chats: 8, pinned: [6])
        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil)
        XCTAssertEqual(entry.title, "Chat 0")
        XCTAssertEqual(entry.moreChats.map(\.title), ["Chat 6", "Chat 1", "Chat 2", "Chat 3"])
        XCTAssertEqual(entry.moreChats.count, WidgetSelection.moreChatsLimit)
        XCTAssertTrue(entry.moreChats[0].isPinned)
        let expected = try XCTUnwrap(WidgetLaunchLink(action: .resume, workspace: workspaceID, reference: references[6]))
        XCTAssertEqual(entry.moreChats[0].link, expected)

        let configured = WidgetSelection.resolve(snapshot: snapshot, workspace: workspaceID, conversation: references[1], conversationWorkspace: workspaceID)
        XCTAssertEqual(configured.title, "Chat 1")
        XCTAssertEqual(configured.moreChats.map(\.title), ["Chat 0", "Chat 6", "Chat 2", "Chat 3"])
    }

    func testLargeSizeListsNoChatsWhileTitlesAreHiddenOrStale() {
        let (snapshot, workspaceID, _) = launcherSnapshot(chats: 3)
        XCTAssertTrue(WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil, hideTitle: true).moreChats.isEmpty)
        let missing = WidgetConversationReference(kind: .dashboard, scopeProfile: "p", botName: nil, botLabel: nil, sessionID: "gone", isUnverified: false)
        let stale = WidgetSelection.resolve(snapshot: snapshot, workspace: workspaceID, conversation: missing, conversationWorkspace: workspaceID)
        XCTAssertEqual(stale.title, "Open Conduit to refresh")
        XCTAssertTrue(stale.moreChats.isEmpty)
        XCTAssertTrue(WidgetSelection.resolve(snapshot: nil, workspace: nil, conversation: nil).moreChats.isEmpty)
    }

    func testSmallSizeOpensItsPickedActionOrFallsBackToTheConversation() {
        let (snapshot, _, _) = launcherSnapshot(chats: 1)
        let entry = WidgetSelection.resolve(snapshot: snapshot, workspace: nil, conversation: nil)
        XCTAssertEqual(entry.smallLink(.conversation), entry.resumeLink)
        XCTAssertEqual(entry.smallLink(.newChat), entry.newChatLink)
        XCTAssertEqual(entry.smallLink(.talk), entry.talkLink)
        XCTAssertEqual(entry.smallAction(.talk), .talk)

        let unconfigured = WidgetSelection.resolve(snapshot: nil, workspace: nil, conversation: nil)
        XCTAssertEqual(unconfigured.smallAction(.newChat), .conversation)
        XCTAssertEqual(unconfigured.smallLink(.newChat), unconfigured.resumeLink)
        XCTAssertEqual(unconfigured.smallLink(.talk), unconfigured.resumeLink)
        XCTAssertEqual(LauncherWidgetConfigurationIntent().smallTapAction, .conversation)
    }

    // MARK: Plan limits widget (issue 2796)

    /// The widget's rows come from the same `model.options` rows as
    /// Settings > Usage: a provider's own windows, a pool's usable account
    /// with the most left, an account-wide limit, and nothing for a
    /// provider that reports none.
    func testPlanLimitsWidgetRowsReadTheSameQuotaAsSettingsUsage() throws {
        let reset = "2026-11-20T08:00:00+00:00"
        let options: [String: Any] = ["providers": [
            ["slug": "openai-codex", "name": "ChatGPT", "usage": ["windows": [
                ["label": "5 hours", "used_percent": 42.4, "resets_at": reset, "scope": "account"] as [String: Any],
                ["label": "Weekly", "used_percent": 81, "resets_at": "2026-11-24T00:00:00+00:00", "scope": "account"] as [String: Any],
            ] as [[String: Any]]] as [String: Any]] as [String: Any],
            ["slug": "anthropic", "name": "Anthropic", "usage": ["accounts": [
                ["id": "a", "label": "Work", "state": "limited", "windows": [["label": "Session", "used_percent": 100] as [String: Any]]] as [String: Any],
                ["id": "b", "label": "Home", "state": "ready", "windows": [["label": "Session", "used_percent": 70] as [String: Any]]] as [String: Any],
                ["id": "c", "label": "", "state": "ready", "windows": [["label": "Session", "used_percent": 30] as [String: Any]]] as [String: Any],
            ] as [[String: Any]]] as [String: Any]] as [String: Any],
            ["slug": "nous", "name": "Nous", "limit": ["scope": "account", "resets_at": reset] as [String: Any]] as [String: Any],
            ["slug": "zai", "name": "Z.ai", "models": ["glm-5"]] as [String: Any],
        ] as [[String: Any]]]

        // The fixture's resets are in November 2026. Read them as of then, so a
        // later run doesn't treat the window as already rolled over.
        let beforeReset = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-20T07:00:00Z"))
        let rows = UsageWidgetFeed.providers(from: ProviderQuota.list(from: options), now: beforeReset)

        XCTAssertEqual(rows.map(\.slug), ["openai-codex", "anthropic", "nous"])
        let codex = rows[0]
        XCTAssertEqual(codex.title, "ChatGPT")
        XCTAssertNil(codex.account)
        XCTAssertEqual(codex.windows.map(\.label), ["5 hours", "Weekly"])
        XCTAssertEqual(codex.windows[0].usedPercent, 42.4, accuracy: 0.0001)
        XCTAssertEqual(codex.windows[0].resetsAt, ISO8601DateFormatter().date(from: "2026-11-20T08:00:00Z"))
        XCTAssertFalse(codex.isLimited)
        // The pool's usable account with the most left; it has no name.
        XCTAssertEqual(rows[1].windows.map(\.usedPercent), [30])
        XCTAssertNil(rows[1].account)
        XCTAssertFalse(rows[1].isLimited)
        XCTAssertTrue(rows[2].isLimited)
        XCTAssertEqual(rows[2].limitedUntil, ISO8601DateFormatter().date(from: "2026-11-20T08:00:00Z"))
        XCTAssertTrue(rows[2].windows.isEmpty)

        // Every signed-in account limited: the pool is, until the first frees.
        let spent = UsageWidgetFeed.providers(from: [try XCTUnwrap(ProviderQuota(row: ["slug": "openai-codex", "usage": ["accounts": [
            ["id": "a", "label": "Work", "state": "limited", "resets_at": "2026-11-21T00:00:00+00:00",
             "windows": [["label": "Weekly", "used_percent": 100] as [String: Any]]] as [String: Any],
            ["id": "b", "state": "limited", "resets_at": reset] as [String: Any],
        ] as [[String: Any]]] as [String: Any]]))], now: beforeReset)
        XCTAssertEqual(spent.first?.isLimited, true)
        XCTAssertEqual(spent.first?.limitedUntil, ISO8601DateFormatter().date(from: "2026-11-20T08:00:00Z"))
        XCTAssertEqual(spent.first?.account, "Work")
    }

    func testTheLimitedLineNamesTheDayOfAResetThatIsNotToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        // Monday 2027-01-04 09:00 UTC.
        let now = Date(timeIntervalSince1970: 1_799_053_200)
        let laterToday = now.addingTimeInterval(5 * 3600)
        let thursday = now.addingTimeInterval(3 * 24 * 3600 + 5 * 3600)

        let today = UsageWidgetProvider.limitedResetText(laterToday, at: now, locale: locale, calendar: calendar)
        let later = UsageWidgetProvider.limitedResetText(thursday, at: now, locale: locale, calendar: calendar)
        XCTAssertFalse(today.contains("Mon"), today)
        XCTAssertTrue(today.contains("2:00"), today)
        XCTAssertTrue(later.contains("Thu"), later)
        XCTAssertTrue(later.contains("2:00"), later)
        XCTAssertNotEqual(today, later)

        // At midnight the line drops the weekday, so the timeline has an entry there.
        let lateEvening = now.addingTimeInterval(14 * 3600 + 50 * 60)  // 23:50
        let tomorrow = lateEvening.addingTimeInterval(14 * 3600 + 10 * 60)  // 14:00 the next day
        let midnight = lateEvening.addingTimeInterval(10 * 60)
        let limited = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "ChatGPT", account: nil, windows: [],
                isLimited: true, limitedUntil: tomorrow
            )],
            readAt: lateEvening
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: lateEvening, snapshot: limited, refresh: 30 * 60, calendar: calendar).dates,
            [lateEvening, midnight]
        )
        // A kept pool read whose saved reset passed earlier today: the line
        // shows the pool's next reset, tomorrow, so midnight still redraws it.
        let earlierToday = lateEvening.addingTimeInterval(-3 * 3600)
        let keptPool = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "Codex", account: nil, windows: [],
                isLimited: true, limitedUntil: earlierToday, poolResets: [earlierToday, tomorrow]
            )],
            readAt: earlierToday.addingTimeInterval(-3600)
        )
        XCTAssertEqual(keptPool.providers[0].current(at: lateEvening)?.limitedUntil, tomorrow)
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: lateEvening, snapshot: keptPool, refresh: 30 * 60, calendar: calendar).dates,
            [lateEvening, midnight]
        )
        // A pool whose first reset passes just before midnight shows the
        // next one, tomorrow, from that entry on: midnight still redraws it.
        let justBefore = lateEvening.addingTimeInterval(9 * 60 + 40)  // 23:59:40
        let poolTurning = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "Codex", account: nil, windows: [],
                isLimited: true, limitedUntil: justBefore, poolResets: [justBefore, tomorrow]
            )],
            readAt: lateEvening
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: lateEvening, snapshot: poolTurning, refresh: 30 * 60, calendar: calendar).dates,
            [lateEvening, justBefore, midnight]
        )
        // A reset later the same day needs no midnight entry.
        let sameDay = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "ChatGPT", account: nil, windows: [],
                isLimited: true, limitedUntil: lateEvening.addingTimeInterval(5 * 60)
            )],
            readAt: lateEvening
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: lateEvening, snapshot: sameDay, refresh: 30 * 60, calendar: calendar).dates,
            [lateEvening, lateEvening.addingTimeInterval(5 * 60)]
        )
    }

    /// The midnight entry is the next day's real start. In Santiago,
    /// Saturday 2027-04-03 has 25 hours (clocks go back an hour at
    /// midnight), so the start of the day plus 24 hours lands an hour
    /// before midnight, already past at 23:30 the second time round. The
    /// refresh is an hour so midnight falls before the next read, as the
    /// timeline needs (at the widget's 30 minutes, the 00:00 read redraws).
    func testTheMidnightEntryFollowsADayThatIsNot24HoursLong() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Santiago")!
        // 2027-04-04 03:30 UTC: Saturday 23:30 in Santiago, after the clocks went back.
        let lateEvening = Date(timeIntervalSince1970: 1_806_809_400)
        let midnight = lateEvening.addingTimeInterval(30 * 60)  // Sunday 00:00, 04:00 UTC
        let tomorrow = lateEvening.addingTimeInterval(14 * 3600 + 30 * 60)  // Sunday 14:00
        XCTAssertLessThan(calendar.startOfDay(for: lateEvening).addingTimeInterval(24 * 3600), lateEvening)
        let limited = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "ChatGPT", account: nil, windows: [],
                isLimited: true, limitedUntil: tomorrow
            )],
            readAt: lateEvening
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: lateEvening, snapshot: limited, refresh: 60 * 60, calendar: calendar).dates,
            [lateEvening, midnight]
        )
        // Saturday 2026-09-05 skips midnight (clocks go forward to 01:00): the
        // entry is Sunday's first instant, 01:00, half an hour after a 23:30 read.
        let beforeSpring = Date(timeIntervalSince1970: 1_788_665_400)
        let springLimited = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "ChatGPT", account: nil, windows: [],
                isLimited: true, limitedUntil: beforeSpring.addingTimeInterval(14 * 3600)
            )],
            readAt: beforeSpring
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: beforeSpring, snapshot: springLimited, refresh: 60 * 60, calendar: calendar).dates,
            [beforeSpring, beforeSpring.addingTimeInterval(30 * 60)]
        )
    }

    func testTheWidgetFormatsInTheLanguageItsWordsAreIn() {
        func parts(_ locale: Locale) -> [String?] {
            [locale.language.languageCode?.identifier, locale.language.script?.identifier, locale.region?.identifier]
        }
        // Pinned: the app language.
        XCTAssertEqual(parts(WidgetLocalization.locale(language: "de", shown: "en", device: Locale(identifier: "nl_NL")))[0], "de")
        // Following the system, words in the device's language: the device's locale, region and all.
        XCTAssertEqual(parts(WidgetLocalization.locale(language: "system", shown: "fr", device: Locale(identifier: "fr_CA"))),
                       parts(Locale(identifier: "fr_CA")))
        // A device language Conduit doesn't ship, so the words fell back to English: English times too.
        XCTAssertEqual(parts(WidgetLocalization.locale(language: "system", shown: "en", device: Locale(identifier: "nl_NL")))[0], "en")
        // Same language, other script: the script the words are in.
        let chinese = WidgetLocalization.locale(language: "system", shown: "zh-Hans", device: Locale(identifier: "zh_TW"))
        XCTAssertEqual(Locale.Language(identifier: chinese.language.maximalIdentifier).script?.identifier, "Hans")
        // A pinned language the bundle doesn't ship falls back to the system's rule, as the words do.
        XCTAssertEqual(parts(WidgetLocalization.locale(language: "xx", shown: "fr", device: Locale(identifier: "fr_CA"))),
                       parts(Locale(identifier: "fr_CA")))
    }

    /// A session at 100% and a rate limit whose reset has passed aren't a
    /// row's limit. The weekly window, still ahead, is. A read kept from
    /// before the reset clears the same way once that time has passed.
    func testAPassedResetIsNotAPlanLimitOnTheWidget() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let past = now.addingTimeInterval(-13 * 3600)
        let future = now.addingTimeInterval(5 * 24 * 3600)
        let quota = ProviderQuota(
            slug: "openai-codex", title: "ChatGPT", windows: [
                QuotaWindow(label: "Session", usedPercent: 100, resetsAt: past, modelScoped: false),
                QuotaWindow(label: "Weekly", usedPercent: 53, resetsAt: future, modelScoped: false),
            ],
            accounts: [], limit: .account(resetsAt: past)
        )
        let rows = UsageWidgetFeed.providers(from: [quota], now: now)
        XCTAssertEqual(rows.map(\.slug), ["openai-codex"])
        XCTAssertEqual(rows[0].windows.map(\.label), ["Weekly"])
        XCTAssertEqual(rows[0].windows[0].usedPercent, 53, accuracy: 0.0001)
        XCTAssertFalse(rows[0].isLimited)
        XCTAssertNil(rows[0].limitedUntil)

        let kept = UsageWidgetProvider(
            slug: "openai-codex", title: "ChatGPT", account: nil,
            windows: [
                UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: past),
                UsageWidgetWindow(label: "Weekly", usedPercent: 53, resetsAt: future),
            ],
            isLimited: true, limitedUntil: past
        )
        let live = kept.current(at: now)
        XCTAssertEqual(live?.windows.map(\.label), ["Weekly"])
        XCTAssertEqual(live?.isLimited, false)
        XCTAssertNil(live?.limitedUntil)

        let onlyExpired = UsageWidgetProvider(
            slug: "nous", title: "Nous", account: nil,
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: past)],
            isLimited: true, limitedUntil: past
        )
        XCTAssertNil(onlyExpired.current(at: now))

        // A limit with no time, and a window with no time, stay.
        let untimed = UsageWidgetProvider(
            slug: "nous", title: "Nous", account: nil,
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: nil)],
            isLimited: true, limitedUntil: nil
        )
        XCTAssertEqual(untimed.current(at: now)?.isLimited, true)
        XCTAssertEqual(untimed.current(at: now)?.windows.map(\.label), ["Session"])

        // A window borrowed from a limited pool account goes when that limit
        // does. The provider's own untimed window stays.
        let borrowed = UsageWidgetProvider(
            slug: "openai-codex", title: "ChatGPT", account: "Work",
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: nil)],
            isLimited: true, limitedUntil: past, borrowedWhileLimited: true
        )
        XCTAssertNil(borrowed.current(at: now))
        let own = UsageWidgetProvider(
            slug: "openai-codex", title: "ChatGPT", account: nil,
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 40, resetsAt: nil)],
            isLimited: true, limitedUntil: past
        )
        XCTAssertEqual(own.current(at: now)?.isLimited, false)
        XCTAssertEqual(own.current(at: now)?.windows.map(\.label), ["Session"])

        let soon = now.addingTimeInterval(10 * 60)
        let reading = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [UsageWidgetProvider(
                slug: "openai-codex", title: "ChatGPT", account: nil,
                windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: soon)],
                isLimited: false, limitedUntil: nil
            )],
            readAt: now
        )
        let plan = UsageWidgetFeed.timeline(at: now, snapshot: reading, refresh: 30 * 60)
        XCTAssertEqual(plan.dates, [now, soon])
        XCTAssertEqual(plan.nextRead, soon.addingTimeInterval(60))

        // One account still limited, another rolled over: the row stays
        // limited until the one still ahead, and its window was borrowed.
        let pool = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Still", windows: [
                    QuotaWindow(label: "Session", usedPercent: 100, resetsAt: nil, modelScoped: false),
                ], state: .limited, resetsAt: future),
                QuotaAccount(id: "b", label: "Done", windows: [
                    QuotaWindow(label: "Session", usedPercent: 100, resetsAt: past, modelScoped: false),
                ], state: .limited, resetsAt: past),
            ],
            limit: nil
        )
        let pooled = UsageWidgetFeed.providers(from: [pool], now: now)
        XCTAssertEqual(pooled.first?.isLimited, true)
        XCTAssertEqual(pooled.first?.limitedUntil, future)
        XCTAssertEqual(pooled.first?.borrowedWhileLimited, true)
        XCTAssertEqual(pooled.first?.windows.map(\.label), ["Session"])
        XCTAssertNil(pooled.first?.current(at: future))

        // Two windowless accounts: the first freeing does not clear the pool.
        let first = now.addingTimeInterval(3600)
        let second = now.addingTimeInterval(3 * 3600)
        let both = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Early", windows: [], state: .limited, resetsAt: first),
                QuotaAccount(id: "b", label: "Late", windows: [], state: .limited, resetsAt: second),
            ],
            limit: nil
        )
        let pair = try XCTUnwrap(UsageWidgetFeed.providers(from: [both], now: now).first)
        XCTAssertEqual(pair.limitedUntil, first)
        XCTAssertEqual(pair.poolResets, [first, second])
        let afterFirst = try XCTUnwrap(pair.current(at: first))
        XCTAssertTrue(afterFirst.isLimited)
        XCTAssertEqual(afterFirst.limitedUntil, second)
        XCTAssertNil(pair.current(at: second))

        // A borrowed window leaves with its account. The other account keeps the row limited.
        let shown = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Shown", windows: [
                    QuotaWindow(label: "Session", usedPercent: 100, resetsAt: nil, modelScoped: false),
                ], state: .limited, resetsAt: first),
                QuotaAccount(id: "b", label: "Other", windows: [], state: .limited, resetsAt: second),
            ],
            limit: nil
        )
        let row = try XCTUnwrap(UsageWidgetFeed.providers(from: [shown], now: now).first)
        let midway = try XCTUnwrap(row.current(at: first))
        XCTAssertTrue(midway.windows.isEmpty)
        XCTAssertTrue(midway.isLimited)
        XCTAssertEqual(midway.limitedUntil, second)

        // A saved read from before borrowing was recorded is not treated as the provider's own window.
        let legacy = UsageWidgetProvider(
            slug: "openai-codex", title: "Codex", account: "Work",
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: nil)],
            isLimited: true, limitedUntil: past
        )
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        object.removeValue(forKey: "borrowedWhileLimited")
        let decoded = try JSONDecoder().decode(UsageWidgetProvider.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.current(at: now))

        // A legacy read that was not limited keeps its own untimed window.
        let open = UsageWidgetProvider(
            slug: "openai-codex", title: "Codex", account: nil,
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 40, resetsAt: nil)],
            isLimited: false, limitedUntil: nil
        )
        var openObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(open)) as! [String: Any]
        openObject.removeValue(forKey: "borrowedWhileLimited")
        let openDecoded = try JSONDecoder().decode(UsageWidgetProvider.self, from: JSONSerialization.data(withJSONObject: openObject))
        XCTAssertEqual(openDecoded.current(at: now)?.windows.map(\.label), ["Session"])

        // An account with no reset keeps the pool limited after the timed one frees.
        let forever = ProviderQuota(
            slug: "openai-codex", title: "Codex", windows: [],
            accounts: [
                QuotaAccount(id: "a", label: "Timed", windows: [], state: .limited, resetsAt: first),
                QuotaAccount(id: "b", label: "Open", windows: [], state: .limited, resetsAt: nil),
            ],
            limit: nil
        )
        let held = try XCTUnwrap(UsageWidgetFeed.providers(from: [forever], now: now).first)
        XCTAssertTrue(held.poolHasUntimedLimit)
        let afterTimed = try XCTUnwrap(held.current(at: first))
        XCTAssertTrue(afterTimed.isLimited)
        XCTAssertNil(afterTimed.limitedUntil)

        // A borrowed window's own reset is on the timeline, even when the
        // account-wide limit ends later.
        let soonBorrowed = now.addingTimeInterval(10 * 60)
        let borrowedRow = UsageWidgetProvider(
            slug: "openai-codex", title: "Codex", account: "Shown",
            windows: [UsageWidgetWindow(label: "Session", usedPercent: 100, resetsAt: nil)],
            isLimited: true, limitedUntil: second,
            borrowedWhileLimited: true, borrowedUntil: soonBorrowed
        )
        let borrowedRead = UsageWidgetSnapshot(
            dashboardID: UUID(), profile: "default", appLanguage: "en",
            providers: [borrowedRow], readAt: now
        )
        XCTAssertEqual(
            UsageWidgetFeed.timeline(at: now, snapshot: borrowedRead, refresh: 30 * 60).dates,
            [now, soonBorrowed]
        )
        let borrowedGone = try XCTUnwrap(borrowedRow.current(at: soonBorrowed))
        XCTAssertTrue(borrowedGone.windows.isEmpty)
        XCTAssertEqual(borrowedGone.limitedUntil, second)
    }

    /// The widget's last read is kept per dashboard and profile, and a
    /// pass for another profile doesn't show it.
    func testPlanLimitsWidgetKeepsItsReadForTheDashboardAndProfileItWasFor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageWidgetStore(directory: directory)
        let dashboard = UUID()
        let window = UsageWidgetWindow(label: "Weekly", usedPercent: 20, resetsAt: Date(timeIntervalSince1970: 1_800_000_000))
        let providers = (0..<4).map {
            UsageWidgetProvider(slug: "p\($0)", title: "P\($0)", account: nil, windows: [window], isLimited: false, limitedUntil: nil)
        }
        let snapshot = UsageWidgetSnapshot(dashboardID: dashboard, profile: "work", appLanguage: "de",
                                           providers: providers, readAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(snapshot.providers.count, UsageWidgetSnapshot.maximumProviders)

        try store.write(snapshot)
        XCTAssertEqual(store.read(), snapshot)
        let pass = LocationHostPass(dashboardID: dashboard, baseURL: "https://hermes.example", headers: [:], expiresAt: nil, savedAt: Date())
        XCTAssertTrue(snapshot.showing(UsageWidgetAccess(dashboardID: dashboard, profile: "work", pass: pass)))
        XCTAssertFalse(snapshot.showing(UsageWidgetAccess(dashboardID: dashboard, profile: "default", pass: pass)))
        XCTAssertFalse(snapshot.showing(UsageWidgetAccess(dashboardID: UUID(), profile: "work", pass: pass)))
        XCTAssertTrue(snapshot.with(needsConduit: true).needsConduit)
        XCTAssertEqual(snapshot.with(needsConduit: true).providers, snapshot.providers)

        XCTAssertEqual(UsageWidgetFeed.path(profile: "default"), "/api/model/options?explicit_only=true")
        XCTAssertEqual(UsageWidgetFeed.path(profile: "work"), "/api/model/options?explicit_only=true&profile=work")

        XCTAssertTrue(store.remove())
        XCTAssertNil(store.read())
        XCTAssertFalse(store.remove())

        // It reads again in half an hour, or a minute after the next reset if sooner.
        let now = Date(timeIntervalSince1970: 1_800_000_000 - 600)
        XCTAssertEqual(UsageWidgetFeed.nextRead(after: now, snapshot: snapshot, refresh: 1800), now.addingTimeInterval(660))
        XCTAssertEqual(UsageWidgetFeed.nextRead(after: now.addingTimeInterval(-7200), snapshot: snapshot, refresh: 1800),
                       now.addingTimeInterval(-7200 + 1800))
        XCTAssertEqual(UsageWidgetFeed.nextRead(after: now.addingTimeInterval(1200), snapshot: snapshot, refresh: 1800),
                       now.addingTimeInterval(1200 + 1800))
        XCTAssertEqual(UsageWidgetFeed.nextRead(after: now, snapshot: nil, refresh: 1800), now.addingTimeInterval(1800))
    }

    /// A read keeps its answer only while Conduit still keeps a pass for
    /// the dashboard and profile it was made for, on success and on both
    /// error paths; a failed read keeps the last good one; an expired
    /// sign-in asks for Conduit unless Conduit already saved a new one.
    func testPlanLimitsWidgetReadKeepsOnlyAnAnswerForThePassInUse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageWidgetStore(directory: directory)
        let dashboard = UUID()
        func access(_ profile: String = "work", token: String = "a") -> UsageWidgetAccess {
            UsageWidgetAccess(dashboardID: dashboard, profile: profile,
                              pass: LocationHostPass(dashboardID: dashboard, baseURL: "https://hermes.example",
                                                     headers: ["Authorization": "Bearer \(token)"], expiresAt: nil, savedAt: Date()))
        }
        let options: [String: Any] = ["providers": [
            ["slug": "openai-codex", "name": "ChatGPT", "usage": ["windows": [
                ["label": "Weekly", "used_percent": 40, "scope": "account"] as [String: Any],
            ] as [[String: Any]]] as [String: Any]] as [String: Any],
        ] as [[String: Any]]]
        let kept = access()
        func read(_ outcome: Result<[String: Any], LocationHostError>, current: UsageWidgetAccess?) async -> UsageWidgetSnapshot? {
            await UsageWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { current }) { pass, path in
                XCTAssertEqual(pass, kept.pass)
                XCTAssertEqual(path, "/api/model/options?explicit_only=true&profile=work")
                return try outcome.get()
            }
        }

        // A Hermes without the route, before any good read: none reported.
        let none = await read(.failure(.http(status: 404, detail: "")), current: kept)
        XCTAssertEqual(none?.providers, [])
        // A good read, with the pass saved again meanwhile: kept.
        let good = await read(.success(options), current: access(token: "a"))
        XCTAssertEqual(good?.providers.map(\.slug), ["openai-codex"])
        XCTAssertEqual(store.read(), good)
        // A 404 or another failure after it keeps that read.
        let after404 = await read(.failure(.http(status: 404, detail: "")), current: kept)
        XCTAssertEqual(after404, good)
        let afterError = await read(.failure(.http(status: 502, detail: "")), current: kept)
        XCTAssertEqual(afterError, good)
        // An expired sign-in shows the last read under Open Conduit...
        let expired = await read(.failure(.signInRequired), current: kept)
        XCTAssertEqual(expired?.needsConduit, true)
        XCTAssertEqual(expired?.providers, good?.providers)
        // ...unless Conduit saved a new sign-in while the read was out:
        // it reads once more with that one, kept read or not.
        let renewed = access(token: "b")
        for keptBefore in [true, false] {
            if !keptBefore { store.remove() }
            var passes: [String] = []
            let rotated = await UsageWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { renewed }) { pass, _ in
                passes.append(pass.headers["Authorization"] ?? "")
                if pass == kept.pass { throw LocationHostError.signInRequired }
                return options
            }
            XCTAssertEqual(passes, ["Bearer a", "Bearer b"])
            XCTAssertEqual(rotated?.needsConduit, false)
            XCTAssertEqual(rotated?.providers, good?.providers)
        }
        // A new sign-in refused too asks for Conduit, after one more read.
        var tries = 0
        let refused = await UsageWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { renewed }) { _, _ in
            tries += 1
            throw LocationHostError.signInRequired
        }
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(refused?.needsConduit, true)
        // Renewed again while the retry was out (a, then b, then c): the
        // last read stays, no Open Conduit, and no third read.
        final class Saved { var access: UsageWidgetAccess; init(_ access: UsageWidgetAccess) { self.access = access } }
        let saved = Saved(access(token: "b"))
        let third = access(token: "c")
        tries = 0
        let renewedTwice = await UsageWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { saved.access }) { _, _ in
            tries += 1
            if tries == 2 { saved.access = third }
            throw LocationHostError.signInRequired
        }
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(renewedTwice?.needsConduit, false)
        XCTAssertEqual(renewedTwice?.providers, good?.providers)
        let latest = store.read()
        XCTAssertEqual(latest?.providers, good?.providers)
        // The retry with the new sign-in failing otherwise (a 502, a 404):
        // two tries, the last read back, no Open Conduit (issue 2902).
        for status in [502, 404] {
            var statuses: [String] = []
            let retryFailed = await UsageWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { renewed }) { pass, _ in
                statuses.append(pass.headers["Authorization"] ?? "")
                if pass == kept.pass { throw LocationHostError.signInRequired }
                throw LocationHostError.http(status: status, detail: "")
            }
            XCTAssertEqual(statuses, ["Bearer a", "Bearer b"], "\(status)")
            XCTAssertEqual(retryFailed?.needsConduit, false, "\(status)")
            XCTAssertEqual(retryFailed?.providers, good?.providers, "\(status)")
        }

        // Conduit moved to another profile or took the pass away meanwhile:
        // nothing of the old one's, whichever way the read ended.
        for current in [access("default"), nil] {
            let outcomes: [Result<[String: Any], LocationHostError>] = [.success(options), .failure(.signInRequired), .failure(.http(status: 502, detail: ""))]
            for outcome in outcomes {
                let answer = await read(outcome, current: current)
                XCTAssertNil(answer)
            }
        }
        XCTAssertEqual(store.read(), latest)

        // No pass at all: what the widget kept goes.
        let gone = await UsageWidgetFeed.read(access: nil, store: store, language: "de", currentAccess: { nil }) { _, _ in options }
        XCTAssertNil(gone)
        XCTAssertNil(store.read())
    }

    /// A pool whose usable accounts report no windows never shows a
    /// signed-out account's last numbers (Settings > Usage counts neither),
    /// nor a limited one's while the pool isn't all limited.
    func testPlanLimitsWidgetShowsOnlyAnAccountHermesWouldUse() throws {
        let quota = try XCTUnwrap(ProviderQuota(row: ["slug": "openai-codex", "usage": ["accounts": [
            ["id": "a", "label": "Old", "state": "unavailable", "windows": [["label": "Weekly", "used_percent": 12] as [String: Any]]] as [String: Any],
            ["id": "b", "state": "ready", "windows": [] as [[String: Any]]] as [String: Any],
        ] as [[String: Any]]] as [String: Any]]))
        XCTAssertEqual(UsageWidgetFeed.providers(from: [quota]), [])

        // Nor a limited account's while another can still be used: its full
        // window would show without Limited.
        let mixed = try XCTUnwrap(ProviderQuota(row: ["slug": "openai-codex", "usage": ["accounts": [
            ["id": "a", "state": "limited", "windows": [["label": "Weekly", "used_percent": 100] as [String: Any]]] as [String: Any],
            ["id": "b", "state": "ready", "windows": [] as [[String: Any]]] as [String: Any],
        ] as [[String: Any]]] as [String: Any]]))
        XCTAssertEqual(UsageWidgetFeed.providers(from: [mixed]), [])
    }

    func testTheBotsWidgetListsEachBotOfTheWorkspaceInUsePinnedFirst() throws {
        // Issue 3666: one widget for every bot, rather than a launcher widget for each.
        let here = UUID(), there = UUID()
        func bot(_ name: String, _ label: String?, pinned: Bool = false, recency: Double) -> WidgetConversationChoice {
            WidgetConversationChoice(
                reference: WidgetConversationReference(kind: .bot, scopeProfile: name, botName: name, botLabel: label,
                                                       sessionID: "bc-\(name)", isUnverified: false),
                title: label ?? name, isPinned: pinned, recency: recency)
        }
        func chat(_ id: String, recency: Double) -> WidgetConversationChoice {
            WidgetConversationChoice(
                reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                       sessionID: id, isUnverified: false),
                title: id, isPinned: false, recency: recency)
        }
        // Thirty newer chats: every Bot Chat is still kept past the twenty.
        let chats = (0..<30).map { chat("c\($0)", recency: 1_000 + Double($0)) }
        let home = WidgetWorkspaceID(dashboardID: here, profile: "default")
        let workspace = WidgetWorkspaceSnapshot(
            id: home, dashboardLabel: "Home", profileLabel: "default", lastConversation: nil,
            choices: chats + [bot("furina", "Furina", recency: 5), bot("tribbie", "Tribbie", pinned: true, recency: 1),
                              bot("nahida", nil, recency: 9)],
            recency: 1)
        XCTAssertEqual(workspace.choices.filter { $0.reference.kind == .bot }.count, 3)
        // Another dashboard's bots aren't this one's.
        let far = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: there, profile: "default"), dashboardLabel: "Far", profileLabel: "default",
            lastConversation: nil, choices: [bot("raiden", "Raiden", recency: 99)], recency: 2)
        // Another profile's older record on this dashboard still holds a bot
        // deleted since: only the workspace in use is listed.
        let stale = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: here, profile: "work"), dashboardLabel: "Home", profileLabel: "work",
            lastConversation: nil, choices: [bot("venti", "Venti", recency: 50), bot("furina", "Furina", recency: 60)],
            recency: 0)
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: home, workspaces: [workspace, far, stale])
        let bots = WidgetBots.bots(in: snapshot)
        XCTAssertEqual(bots.map(\.name), ["Tribbie", "nahida", "Furina"])
        XCTAssertEqual(bots.map(\.profile), ["tribbie", "nahida", "furina"])
        XCTAssertEqual(bots.first?.initial, "T")
        let link = try XCTUnwrap(bots.first?.link)
        let opened = try XCTUnwrap(WidgetLaunchLink(url: link))
        XCTAssertEqual(opened.action, .resume)
        XCTAssertEqual(opened.workspace, home)
        XCTAssertEqual(opened.reference?.botName, "tribbie")
        XCTAssertEqual(bots.map(\.recency), [1, 9, 5])
        XCTAssertEqual(WidgetBots.bots(in: nil), [])
        // With no workspace marked current, the latest one is listed.
        let latest = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: [stale, workspace])
        XCTAssertEqual(WidgetBots.bots(in: latest).map(\.name), ["Tribbie", "nahida", "Furina"])
    }

    func testTheSnapshotKeepsAtMostFortyBotChatsPastTheTwenty() {
        let chats = (0..<25).map { n in
            WidgetConversationChoice(
                reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                       sessionID: "c\(n)", isUnverified: false),
                title: "c\(n)", isPinned: false, recency: 1_000 + Double(n))
        }
        let bots = (0..<45).map { n in
            WidgetConversationChoice(
                reference: WidgetConversationReference(kind: .bot, scopeProfile: "b\(n)", botName: "b\(n)", botLabel: nil,
                                                       sessionID: "bc\(n)", isUnverified: false),
                title: "b\(n)", isPinned: false, recency: Double(n))
        }
        let workspace = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: UUID(), profile: "default"), dashboardLabel: "Home", profileLabel: "default",
            lastConversation: nil, choices: chats + bots, recency: 1)
        XCTAssertEqual(WidgetWorkspaceSnapshot.maxBotChoices, 40)
        XCTAssertEqual(workspace.choices.count, 20 + WidgetWorkspaceSnapshot.maxBotChoices)
        // The newest forty Bot Chats are the ones kept.
        let kept = workspace.choices.filter { $0.reference.kind == .bot }.map(\.reference.botName)
        XCTAssertEqual(kept.count, 40)
        XCTAssertFalse(kept.contains("b0"))
        XCTAssertTrue(kept.contains("b44"))
    }

    func testTheBotsWidgetReadsTheSamePictureCopiesAsPushes() {
        XCTAssertEqual(NotificationAvatars.appGroup, NotificationE2E.appGroup)
    }

    func testWidgetSnapshotAndUsageStoresCoordinateReadWriteAndRemove() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("widget-coord-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var writes = 0
        let snapshotStore = WidgetSnapshotStore(directory: folder, writeObserver: { writes += 1 })
        let snapshot = WidgetSnapshot(appLanguage: "en", currentWorkspaceID: nil, workspaces: [])
        XCTAssertTrue(try snapshotStore.write(snapshot))
        XCTAssertFalse(try snapshotStore.write(snapshot), "unchanged snapshot skips coordinated write")
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(snapshotStore.read(), snapshot)

        let usageStore = UsageWidgetStore(directory: folder)
        let usage = UsageWidgetSnapshot(
            dashboardID: UUID(),
            profile: "default",
            appLanguage: "en",
            providers: [],
            readAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try usageStore.write(usage)
        XCTAssertEqual(usageStore.read(), usage)
        XCTAssertTrue(usageStore.remove())
        XCTAssertFalse(usageStore.remove())
        XCTAssertNil(usageStore.read())
    }
}
