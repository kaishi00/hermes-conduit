//
//  ChatListSectionsTests.swift
//  Conduit
//
//  The Chats list's date sections and their saved open/closed state
//  (#696). An extension of the nesting suite, so the planner gains no
//  class.
//

import XCTest
@testable import Conduit

extension SessionNestingModelTests {
    private var sectionCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    /// Friday 17 October 2026, 10:00 in Berlin.
    private var sectionNow: Date {
        sectionCalendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 10))!
    }

    private func at(day: Int, hour: Int) -> TimeInterval {
        sectionCalendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!.timeIntervalSince1970
    }

    private func sectionRow(_ id: String, activity: TimeInterval?, children: [SessionNesting.Node] = []) -> SessionNesting.Node {
        SessionNesting.Node(
            session: SessionSummary(
                id: id,
                alternateIds: [],
                title: id,
                model: "claude",
                updatedLabel: "",
                lastActivityAt: activity,
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false
            ),
            children: children
        )
    }

    private func sectionLayout(_ groups: [ChatListSection.DateGroup]) -> [ChatListSection: [String]] {
        Dictionary(uniqueKeysWithValues: groups.map { ($0.section, $0.nodes.map(\.id)) })
    }

    func testDateSectionsFollowCalendarDays() {
        let section = { ChatListSection.dateSection(for: $0, now: self.sectionNow, calendar: self.sectionCalendar) }
        XCTAssertEqual(section(at(day: 17, hour: 0)), .today)
        XCTAssertEqual(section(at(day: 16, hour: 23)), .yesterday)
        XCTAssertEqual(section(at(day: 16, hour: 0)), .yesterday)
        XCTAssertEqual(section(at(day: 15, hour: 23)), .lastSevenDays)
        XCTAssertEqual(section(at(day: 11, hour: 0)), .lastSevenDays)
        XCTAssertEqual(section(at(day: 10, hour: 23)), .older)
    }

    func testRecentRootsSplitByDayInListOrderWithoutEmptySections() {
        let groups = ChatListSection.byDate(
            [
                sectionRow("a", activity: at(day: 17, hour: 9)),
                sectionRow("b", activity: at(day: 17, hour: 8)),
                sectionRow("c", activity: at(day: 13, hour: 8)),
                sectionRow("d", activity: at(day: 1, hour: 8)),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(groups.map(\.section), [.today, .lastSevenDays, .older])
        XCTAssertEqual(sectionLayout(groups), [.today: ["a", "b"], .lastSevenDays: ["c"], .older: ["d"]])
    }

    func testANestFilesUnderItsNewestRow() {
        let call = sectionRow("call", activity: at(day: 17, hour: 9))
        let groups = ChatListSection.byDate(
            [sectionRow("chat", activity: at(day: 2, hour: 8), children: [call])],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(sectionLayout(groups), [.today: ["chat"]])
    }

    func testARowWithoutATimestampFollowsTheRowBeforeIt() {
        let groups = ChatListSection.byDate(
            [
                sectionRow("untimed-top", activity: nil),
                sectionRow("old", activity: at(day: 1, hour: 8)),
                sectionRow("untimed", activity: nil),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(sectionLayout(groups), [.today: ["untimed-top"], .older: ["old", "untimed"]])
    }

    /// Every root active today goes over the category headings, filed or
    /// not (Eric, 2026-12-10); the older ones go to the headings and the
    /// older days.
    func testTodaysRootsGoAboveTheHeadingsFiledOrNot() {
        let split = ChatListSection.aroundHeadings(
            [
                sectionRow("filed-today", activity: at(day: 17, hour: 9)),
                sectionRow("untimed", activity: nil),
                sectionRow("old-parent", activity: at(day: 2, hour: 8), children: [sectionRow("call", activity: at(day: 17, hour: 8))]),
                sectionRow("yesterday", activity: at(day: 16, hour: 8)),
                sectionRow("old", activity: at(day: 1, hour: 8)),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(split.today.map(\.id), ["filed-today", "untimed", "old-parent"])
        XCTAssertEqual(split.older.map(\.id), ["yesterday", "old"])
    }

    /// A chat filed and active today is in the Today band only, never also
    /// under its heading, which keeps the older filed chats.
    func testAFiledChatActiveTodayLeavesItsHeading() {
        let categories = ChatCategories(chats: ["default": ["filed-today": "Work", "filed-old": "Work"]])
        let result = ChatListSection.categorized(
            [
                sectionRow("filed-today", activity: at(day: 17, hour: 9)),
                sectionRow("new", activity: at(day: 17, hour: 8)),
                sectionRow("filed-old", activity: at(day: 13, hour: 8)),
                sectionRow("old", activity: at(day: 1, hour: 8)),
            ],
            categories: categories,
            category: { categories.chats["default"]?[$0.id] },
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(result.today.map(\.id), ["filed-today", "new"])
        XCTAssertEqual(result.headings.map(\.name), ["Work"])
        XCTAssertEqual(result.headings.first?.items.map(\.id), ["filed-old"])
        XCTAssertEqual(result.unfiled.map(\.id), ["old"])
    }

    /// Today's roots are Today over the headings, and the older ones in no
    /// category never make a second Today under them.
    func testDayGroupsAroundTheHeadings() {
        let days = ChatListSection.dayGroups(
            today: [sectionRow("new", activity: at(day: 17, hour: 9))],
            unfiled: [sectionRow("untimed", activity: nil), sectionRow("old", activity: at(day: 1, hour: 8))],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(days.above.map(\.section), [.today])
        XCTAssertEqual(sectionLayout(days.below), [.yesterday: ["untimed"], .older: ["old"]])
        // No chat filed: Today is still over what comes between (Group
        // Chats, issue 5660), the older days under it.
        let unfiled = ChatListSection.dayGroups(
            today: [],
            unfiled: [sectionRow("new", activity: at(day: 17, hour: 9)), sectionRow("old", activity: at(day: 1, hour: 8))],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(sectionLayout(unfiled.above), [.today: ["new"]])
        XCTAssertEqual(sectionLayout(unfiled.below), [.older: ["old"]])
        // Nothing active today: no band.
        let quiet = ChatListSection.dayGroups(
            today: [],
            unfiled: [sectionRow("old", activity: at(day: 1, hour: 8))],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertTrue(quiet.above.isEmpty)
        XCTAssertEqual(sectionLayout(quiet.below), [.older: ["old"]])
    }

    func testTheReorderValueFollowsTheDateSectionsTheListDraws() {
        // B's message from yesterday, then A, whose own last word was days
        // ago but whose job ran today: the list draws A's nest in Today.
        let job = sectionRow("c", activity: at(day: 17, hour: 7))
        let before = ChatListSection.byDate(
            [
                sectionRow("b", activity: at(day: 16, hour: 8)),
                sectionRow("a", activity: at(day: 12, hour: 8), children: [job]),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        let shown = V2ChatsListItem.order(before.map(\.nodes), expanded: ["a"])
        XCTAssertEqual(shown, ["a", "nest:a", "c", "b"])

        // B gets a message today, newer than the job: it moves above A
        // though the roots' raw order is the same, so the value changes.
        let after = ChatListSection.byDate(
            [
                sectionRow("b", activity: at(day: 17, hour: 9)),
                sectionRow("a", activity: at(day: 12, hour: 8), children: [job]),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(V2ChatsListItem.order(after.map(\.nodes), expanded: ["a"]), ["b", "a", "nest:a", "c"])

        // In All by profile, group after group, each id under its row's
        // scope: a chat moving to another profile's section moves in it.
        let scoped = V2ChatsListItem.order(
            [[sectionRow("x", activity: nil)], [sectionRow("y", activity: nil), sectionRow("z", activity: nil)]],
            expanded: [],
            rowID: { ($0.id == "x" ? "work\u{1F}" : "home\u{1F}") + V2ChatRowIdentities.base($0) }
        )
        XCTAssertEqual(scoped, ["work\u{1F}x", "home\u{1F}y", "home\u{1F}z"])
    }

    func testCollapsedSectionsRoundTripAndDefaultToTheOlderOnes() {
        XCTAssertEqual(ChatListSection.collapsed(from: ChatListSection.defaultCollapsedRaw), [.lastSevenDays, .older])
        XCTAssertEqual(ChatListSection.storageValue([.older, .pinned]), "pinned,older")
        XCTAssertEqual(ChatListSection.collapsed(from: "pinned,older,bogus"), [.pinned, .older])
        XCTAssertEqual(ChatListSection.collapsed(from: ""), [])
        XCTAssertEqual(ChatListSection.storageValue([.older, .groupChats]), "groupChats,older")
    }

    // MARK: - Group Chats (desktop#2649)

    /// Issue 5660: shown until hidden, and a search still finds them then.
    func testHiddenGroupChatsAreListedOnlyByASearch() throws {
        let suite = "ChatListSectionsTests.groupChats.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(GroupChatsInChats.lists(in: defaults, searching: false))
        defaults.set(false, forKey: GroupChatsInChats.key)
        XCTAssertFalse(GroupChatsInChats.lists(in: defaults, searching: false))
        XCTAssertTrue(GroupChatsInChats.lists(in: defaults, searching: true))
    }

    private func listedRoom(_ id: String, unread: Bool = false, open: Bool = false, far: UUID? = nil) -> ChatListGroupChat {
        let room = GroupRoom(roomID: id, name: id.capitalized, members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: nil)
        let kind: ChatListGroupChat.Kind
        if let far {
            kind = .far(CombinedRoomTile(dashboardID: far, kind: .hosted(room)))
        } else {
            kind = .hosted(room)
        }
        return ChatListGroupChat(kind: kind, isUnread: unread, isOpen: open)
    }

    /// The first three, and an unread or open one past them where it
    /// stands, so Show more never hides either.
    func testGroupChatsPreviewKeepsTheUnreadAndTheOpenOne() {
        let few = ["a", "b", "c"].map { listedRoom($0) }
        XCTAssertEqual(ChatListGroupChat.preview(few), few)
        let many = few + [listedRoom("d"), listedRoom("e", unread: true), listedRoom("f"), listedRoom("g", open: true)]
        XCTAssertEqual(ChatListGroupChat.preview(many).map(\.name), ["A", "B", "C", "E", "G"])
    }

    /// Dashboards narrows them, Unread keeps the unread ones, any other
    /// filter hides them, and a search finds them by name.
    func testGroupChatsFollowTheListsFiltersAndSearch() {
        let here = UUID(), other = UUID()
        let chats = [listedRoom("trip", unread: true), listedRoom("plans"), listedRoom("zoo", unread: true, far: other)]
        func names(_ filters: Set<V2SessionFilter>, _ query: String = "") -> [String] {
            ChatListGroupChat.matching(chats, selection: V2FilterSelection(filters: filters),
                                       activeDashboardID: here, query: query).map(\.name)
        }
        XCTAssertEqual(names([]), ["Trip", "Plans", "Zoo"])
        XCTAssertEqual(names([.dashboard(here)]), ["Trip", "Plans"])
        XCTAssertEqual(names([.dashboard(other)]), ["Zoo"])
        XCTAssertEqual(names([.unread]), ["Trip", "Zoo"])
        XCTAssertEqual(names([.unread, .dashboard(here)]), ["Trip"])
        XCTAssertEqual(names([.starred]), [])
        XCTAssertEqual(names([.unread, .scheduled]), [])
        XCTAssertEqual(names([.unread, .running]), ["Trip", "Zoo"], "Any chosen status lists it")
        XCTAssertEqual(names([.running]), [])
        XCTAssertEqual(names([], " PLA "), ["Plans"])
        XCTAssertEqual(names([], "nothing"), [])
    }

    func testTheSameRoomIDOnTwoDashboardsIsTwoRows() {
        XCTAssertNotEqual(listedRoom("trip").id, listedRoom("trip", far: UUID()).id)
    }

    func testTheActiveRowsSectionIsWhereverItsRootIsListed() {
        let pinned = [sectionRow("pin", activity: at(day: 1, hour: 8))]
        let recent = ChatListSection.byDate(
            [
                sectionRow("new", activity: at(day: 17, hour: 9)),
                sectionRow("old", activity: at(day: 1, hour: 8), children: [sectionRow("job", activity: at(day: 2, hour: 8))]),
            ],
            now: sectionNow,
            calendar: sectionCalendar
        )
        XCTAssertEqual(ChatListSection.section(of: "pin", pinned: pinned, recent: recent), .pinned)
        XCTAssertEqual(ChatListSection.section(of: "new", pinned: pinned, recent: recent), .today)
        XCTAssertEqual(ChatListSection.section(of: "job", pinned: pinned, recent: recent), .older)
        XCTAssertNil(ChatListSection.section(of: "gone", pinned: pinned, recent: recent))
    }

    /// A change on a quiet list glides; changes that keep coming land at
    /// once, until the list has been quiet again (issue 4081).
    func testRowsGlideOnAQuietListAndLandAtOnceThroughABurst() {
        var clock = ChatListReorderSettleClock()
        let start = Date(timeIntervalSince1970: 1_000)

        // The first change, and one long after the last, glide.
        XCTAssertFalse(clock.noteChange(now: start))
        XCTAssertFalse(clock.noteChange(now: start.addingTimeInterval(5)))
        // A change that follows another closely is a burst: the rows land.
        XCTAssertTrue(clock.noteChange(now: start.addingTimeInterval(5.2)))
        XCTAssertTrue(clock.noteChange(now: start.addingTimeInterval(5.4)))
        // The wait for quiet starts over with every change.
        XCTAssertTrue(clock.settle(now: start.addingTimeInterval(5.9)))
        XCTAssertFalse(clock.settle(now: start.addingTimeInterval(6.2)))
        // Quiet again: the next change glides.
        XCTAssertFalse(clock.noteChange(now: start.addingTimeInterval(20)))
    }

    func testProjectChatsSettingListsRecentOnesFromTodayAndYesterday() {
        let shows = { (choice: ProjectChatsInChats, activity: TimeInterval?) in
            choice.shows(lastActivity: activity, now: self.sectionNow, calendar: self.sectionCalendar)
        }
        XCTAssertFalse(shows(.hidden, at(day: 17, hour: 9)))
        XCTAssertTrue(shows(.recent, at(day: 17, hour: 0)))
        XCTAssertTrue(shows(.recent, at(day: 16, hour: 0)))
        XCTAssertFalse(shows(.recent, at(day: 15, hour: 23)))
        XCTAssertFalse(shows(.recent, nil))
        XCTAssertTrue(shows(.all, at(day: 1, hour: 0)))
        XCTAssertTrue(shows(.all, nil))
        XCTAssertEqual(ProjectChatsInChats.stored(nil), .recent)
        XCTAssertEqual(ProjectChatsInChats.stored("bogus"), .recent)
        XCTAssertEqual(ProjectChatsInChats.stored("hidden"), .hidden)
    }

    /// Recent unless a choice was made, on any device, an install from
    /// before #1317 included: the Off #1317 kept for it on the device is
    /// read no more (issue 1583).
    func testProjectChatsDefaultIsRecentUnlessChosen() {
        let suite = "ChatListSectionsTests.projectChats.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(ProjectChatsInChats.hidden.rawValue, forKey: ProjectChatsInChats.retiredDeviceDefaultKey)
        XCTAssertEqual(ProjectChatsInChats.stored(in: defaults), .recent)
        // A choice, synced from another device or made here, wins.
        defaults.set(ProjectChatsInChats.hidden.rawValue, forKey: ProjectChatsInChats.key)
        XCTAssertEqual(ProjectChatsInChats.stored(in: defaults), .hidden)
        defaults.set(ProjectChatsInChats.all.rawValue, forKey: ProjectChatsInChats.key)
        XCTAssertEqual(ProjectChatsInChats.stored(in: defaults), .all)
    }

    /// Launch clears the retired Off and leaves a choice alone (issue 1583).
    func testLaunchClearsTheRetiredProjectChatsOff() throws {
        let suite = "ChatListSectionsTests.retiredOff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ProjectChatsInChats.hidden.rawValue, forKey: ProjectChatsInChats.retiredDeviceDefaultKey)
        defaults.set(ProjectChatsInChats.all.rawValue, forKey: ProjectChatsInChats.key)

        _ = AppState(defaults: defaults, loadSavedConnection: false)

        XCTAssertNil(defaults.object(forKey: ProjectChatsInChats.retiredDeviceDefaultKey))
        XCTAssertEqual(ProjectChatsInChats.stored(in: defaults), .all)
    }

    /// Filter > Projects keeps each profile's hidden projects apart, and a
    /// pinned chat stays listed.
    func testHiddenChatProjectsArePerProfileAndSparePinnedChats() {
        var stored: Any? = HiddenChatProjects.setting(["work", HiddenChatProjects.noProject], profile: "default", in: nil)
        stored = HiddenChatProjects.setting(["home-lab"], profile: "coder", in: stored)
        XCTAssertEqual(HiddenChatProjects.ids(in: stored, profile: "default"), ["work", HiddenChatProjects.noProject])
        XCTAssertEqual(HiddenChatProjects.ids(in: stored, profile: "coder"), ["home-lab"])
        XCTAssertEqual(HiddenChatProjects.ids(in: stored, profile: "other"), [])

        stored = HiddenChatProjects.setting([], profile: "coder", in: stored)
        XCTAssertEqual((stored as? [String: [String]])?.keys.sorted(), ["default"])
        XCTAssertEqual(HiddenChatProjects.ids(in: "garbage", profile: "default"), [])

        let hidden: Set<String> = ["work", HiddenChatProjects.noProject]
        XCTAssertTrue(HiddenChatProjects.hides(projectID: "work", pinned: false, hidden: hidden))
        XCTAssertTrue(HiddenChatProjects.hides(projectID: nil, pinned: false, hidden: hidden))
        XCTAssertFalse(HiddenChatProjects.hides(projectID: "work", pinned: true, hidden: hidden))
        XCTAssertFalse(HiddenChatProjects.hides(projectID: "music", pinned: false, hidden: hidden))
        // Needs approval lists a hidden project's wait; nothing else spares it.
        XCTAssertFalse(HiddenChatProjects.hides(projectID: "work", pinned: false, listedWait: true, hidden: hidden))
        XCTAssertFalse(HiddenChatProjects.hides(projectID: nil, pinned: false, listedWait: true, hidden: hidden))
        XCTAssertTrue(HiddenChatProjects.hides(projectID: "work", pinned: false, listedWait: false, hidden: hidden))
    }

    /// Issue 3483: Filter > Sources > Show in Chats keeps each dashboard's
    /// profile's hidden sources apart, offers only other apps' sources, and
    /// spares a pinned chat, a listed wait and a source the filter chose.
    /// Issue 3498: another dashboard's row carries Hermes' tag as written,
    /// "Work", while that dashboard saved its choice under "work".
    func testAHiddenSourceChoiceMatchesARowsProfileWhateverItsCase() {
        let stored = HiddenChatSources.setting([.telegram], dashboard: "far", profile: "work", in: nil)
        let choice = HiddenChatSources.Choice(stored)
        XCTAssertEqual(choice.hidden(dashboard: "far", profile: "Work"), [.telegram])
        XCTAssertEqual(choice.hidden(dashboard: "far", profile: " work "), [.telegram])
        XCTAssertEqual(choice.hidden(dashboard: "near", profile: "Work"), [])
        XCTAssertEqual(choice.hidden(dashboard: "far", profile: "worker"), [])
    }

    func testHiddenChatSourcesArePerProfileAndSparePinnedWaitsAndChosenSources() {
        XCTAssertTrue(HiddenChatSources.isOffered(.telegram))
        XCTAssertTrue(HiddenChatSources.isOffered(.imessage))
        XCTAssertFalse(HiddenChatSources.isOffered(.chat))
        XCTAssertFalse(HiddenChatSources.isOffered(.voice))
        XCTAssertFalse(HiddenChatSources.isOffered(.voiceJob))
        XCTAssertFalse(HiddenChatSources.isOffered(.cron))

        var stored: Any? = HiddenChatSources.setting([.telegram, .imessage, .chat], dashboard: "A", profile: "default", in: nil)
        stored = HiddenChatSources.setting([.discord], dashboard: "B", profile: "default", in: stored)
        XCTAssertEqual(HiddenChatSources.sources(in: stored, dashboard: "A", profile: "default"), [.telegram, .imessage])
        XCTAssertEqual(HiddenChatSources.sources(in: stored, dashboard: "B", profile: "default"), [.discord])
        XCTAssertEqual(HiddenChatSources.sources(in: stored, dashboard: "A", profile: "coder"), [])
        XCTAssertEqual((stored as? [String: [String]])?["A|default"], ["imessage", "telegram"])

        let choice = HiddenChatSources.Choice(stored)
        XCTAssertFalse(choice.isEmpty)
        XCTAssertEqual(choice.hidden(dashboard: "B", profile: "default"), [.discord])
        XCTAssertTrue(HiddenChatSources.Choice.empty.isEmpty)
        XCTAssertTrue(HiddenChatSources.Choice("garbage").isEmpty)

        stored = HiddenChatSources.setting([], dashboard: "B", profile: "default", in: stored)
        XCTAssertEqual((stored as? [String: [String]])?.keys.sorted(), ["A|default"])

        let hidden: Set<SessionSource> = [.telegram]
        XCTAssertTrue(HiddenChatSources.hides(source: .telegram, pinned: false, hidden: hidden))
        XCTAssertFalse(HiddenChatSources.hides(source: .discord, pinned: false, hidden: hidden))
        XCTAssertFalse(HiddenChatSources.hides(source: .telegram, pinned: true, hidden: hidden))
        XCTAssertFalse(HiddenChatSources.hides(source: .telegram, pinned: false, listedWait: true, hidden: hidden))
        XCTAssertFalse(HiddenChatSources.hides(source: .telegram, pinned: false, chosen: true, hidden: hidden))
    }

    /// Issue 1583: a section's rows slide only on a list at rest, for a
    /// short section, once the last toggle's slide is over.
    func testASectionToggleSlidesOnlyAtRestForAShortSectionAfterTheLastSlide() {
        let calm = ChatListSectionToggle.settleInterval
        XCTAssertTrue(ChatListSectionToggle.animates(listMoving: false, rows: 12, sinceLastToggle: calm))
        XCTAssertTrue(ChatListSectionToggle.animates(listMoving: false, rows: 0, sinceLastToggle: .infinity))
        XCTAssertFalse(ChatListSectionToggle.animates(listMoving: true, rows: 12, sinceLastToggle: calm))
        XCTAssertFalse(ChatListSectionToggle.animates(listMoving: false, rows: 257, sinceLastToggle: calm))
        XCTAssertTrue(ChatListSectionToggle.animates(listMoving: false, rows: ChatListSectionToggle.animatedRowLimit, sinceLastToggle: calm))
        XCTAssertFalse(ChatListSectionToggle.animates(listMoving: false, rows: 12, sinceLastToggle: calm / 2))
    }

    /// Issue 1583: only a list showing none of its content counts as
    /// resting past its end; one at its last row or bouncing doesn't.
    func testAListRestsPastItsEndOnlyWhenNoneOfItsContentShows() {
        XCTAssertTrue(ChatListSectionToggle.restsPastEnd(visibleMinY: 4_000, contentHeight: 900))
        XCTAssertTrue(ChatListSectionToggle.restsPastEnd(visibleMinY: 900, contentHeight: 900))
        XCTAssertFalse(ChatListSectionToggle.restsPastEnd(visibleMinY: 899, contentHeight: 900))
        XCTAssertFalse(ChatListSectionToggle.restsPastEnd(visibleMinY: -60, contentHeight: 900))
        XCTAssertFalse(ChatListSectionToggle.restsPastEnd(visibleMinY: 0, contentHeight: 0))
    }

    /// Issue 1583: each list's clock counts every toggle, slid or not, so
    /// a quick burst never slides mid-burst.
    func testAToggleClockHoldsSlidesUntilTheLastToggleSettles() {
        var clock = ChatListSectionToggleClock()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(clock.animates(listMoving: false, rows: 5, now: start))
        XCTAssertFalse(clock.animates(listMoving: false, rows: 5, now: start.addingTimeInterval(0.2)))
        XCTAssertFalse(clock.animates(listMoving: false, rows: 5, now: start.addingTimeInterval(0.4)))
        XCTAssertTrue(clock.animates(listMoving: false, rows: 5, now: start.addingTimeInterval(0.4 + ChatListSectionToggle.settleInterval)))
        XCTAssertFalse(clock.animates(listMoving: true, rows: 5, now: start.addingTimeInterval(10)))
        XCTAssertEqual(clock.last, start.addingTimeInterval(10))
    }
}
