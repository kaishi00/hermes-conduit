//
//  V2SplitLayoutTests.swift
//  Conduit
//
//  V2's wide-window layout: when Chats and Bots split into a list and the
//  open chat, how the list's stack maps onto the tab's path, and the
//  readable-width margins. In an extension of SidebarLayoutTests, so the
//  test planner sees no new class.
//

import SwiftUI
import XCTest
import UIKit
@testable import Conduit

extension SidebarLayoutTests {
    func testV2SplitFollowsWindowWidthNotDevice() {
        // iPhone, an unfolded iPhone Duo (about 669 pt), iPad mini portrait.
        for width: CGFloat in [375, 440, 669, 744, 805] {
            XCTAssertFalse(V2SplitLayout.isSplit(width: width), "\(width) pt keeps one column.")
        }
        // The threshold itself, iPad Air and Pro portrait, landscape.
        for width: CGFloat in [806, 820, 834, 1032, 1180, 1376] {
            XCTAssertTrue(V2SplitLayout.isSplit(width: width), "\(width) pt splits.")
        }
    }

    /// A chat kept beside the open one (all-live stage 2) takes half of
    /// what the list leaves, less where the open chat would fall under its
    /// least width, and no pane at all where the two don't fit.
    func testAChatKeptBesideFitsOnlyWhereBothChatsKeepTheirWidth() {
        // An 11-inch iPad on its side: 1194 pt, less the list and its line.
        XCTAssertEqual(V2SplitLayout.besideChatWidth(chatRoom: 818), 387)
        // A 13-inch iPad: half of the room.
        XCTAssertEqual(V2SplitLayout.besideChatWidth(chatRoom: 1000), 499)
        // The least room, and one point short of it.
        let least = V2SplitLayout.minimumChatWidth + 1 + V2SplitLayout.minimumBesideChatWidth
        XCTAssertEqual(V2SplitLayout.besideChatWidth(chatRoom: least), V2SplitLayout.minimumBesideChatWidth)
        XCTAssertNil(V2SplitLayout.besideChatWidth(chatRoom: least - 1))
        // An iPhone on its side, a portrait iPad.
        XCTAssertNil(V2SplitLayout.besideChatWidth(chatRoom: 580))
        XCTAssertNil(V2SplitLayout.besideChatWidth(chatRoom: 0))

        XCTAssertTrue(V2SplitLayout.showsBesideChat(path: [.conversation], showsSettings: false, inRoom: false))
        XCTAssertFalse(V2SplitLayout.showsBesideChat(path: [], showsSettings: false, inRoom: false), "The placeholder has no chat to sit beside")
        XCTAssertFalse(V2SplitLayout.showsBesideChat(path: [.conversation], showsSettings: true, inRoom: false))
        XCTAssertFalse(V2SplitLayout.showsBesideChat(path: [.conversation], showsSettings: false, inRoom: true))
    }

    func testV2SplitHiddenListKeepsOneColumn() {
        // #1164: the list hidden, a wide window keeps one column (the chat's
        // readable column scales on its own, #1320).
        for width: CGFloat in [806, 1032, 1376] {
            XCTAssertTrue(V2SplitLayout.isSplit(width: width, showsList: true), "\(width) pt splits with the list shown.")
            XCTAssertFalse(V2SplitLayout.isSplit(width: width, showsList: false), "\(width) pt keeps one column with the list hidden.")
        }
        // Showing the list never splits a narrow window.
        XCTAssertFalse(V2SplitLayout.isSplit(width: 805, showsList: true))
        XCTAssertTrue(V2ChatListPreference.defaultValue, "The list shows beside the chat unless the user hides it.")
    }

    func testDraggedColumnWidthsKeepToTheirBoundsAndTheWindow() {
        // #1487: the list's column shows the user's width on a window with
        // room for it and the chat's least width beside it.
        let list = V2SplitLayout.listWidths
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1440, stored: 500).width, 500)
        // A smaller window gives the list what's left beside the chat.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 900, stored: 500).width, 900 - V2SplitLayout.minimumChatWidth - 1)
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1146, stored: Double(list.maximum)).width, list.maximum)
        // Never below the standard width the tab bar needs, nor past its
        // most, nor anything but the standard width for an unreadable value.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 806, stored: 500).width, V2SplitLayout.listWidth)
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1440, stored: 100).width, V2SplitLayout.listWidth)
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 2560, stored: 5000).width, list.maximum)
        XCTAssertEqual(list.resolved(.nan, window: 1440, keeping: V2SplitLayout.minimumChatWidth), list.standard)
        // A widened list never takes the split away: the window splits at
        // the standard width whatever the user's.
        XCTAssertTrue(V2SplitLayout.isSplit(width: 806))

        // A drag adds the pointer's travel to where it began, within the
        // bounds and the room the window has now.
        XCTAssertEqual(list.dragged(from: 375, by: 60, room: 1000), 435)
        XCTAssertEqual(list.dragged(from: 375, by: -60, room: 1000), list.minimum)
        XCTAssertEqual(list.dragged(from: 375, by: 400, room: 1000), list.maximum)
        XCTAssertEqual(list.dragged(from: 375, by: 100, room: 420), 420)
        XCTAssertEqual(list.dragged(from: 375, by: 100, room: 200), list.minimum)

        // Dragging away from the column widens it, right to left too,
        // where a leading column is on the right.
        XCTAssertEqual(ColumnWidth.dragSign(columnEdge: .leading, layoutDirection: .leftToRight), 1)
        XCTAssertEqual(ColumnWidth.dragSign(columnEdge: .trailing, layoutDirection: .leftToRight), -1)
        XCTAssertEqual(ColumnWidth.dragSign(columnEdge: .leading, layoutDirection: .rightToLeft), -1)
        XCTAssertEqual(ColumnWidth.dragSign(columnEdge: .trailing, layoutDirection: .rightToLeft), 1)

        // A drag stores its width once it moved the line; a press doesn't.
        XCTAssertEqual(ColumnWidth.storedAfterDrag(live: 450, began: 375), 450)
        XCTAssertNil(ColumnWidth.storedAfterDrag(live: 375.5, began: 375))
        XCTAssertNil(ColumnWidth.storedAfterDrag(live: nil, began: 375))
        // A VoiceOver step stores only when it moves the line: not at a
        // bound, nor on a window showing less than the stored width.
        XCTAssertEqual(list.storedAfterStep(to: 415, showing: 375, room: 1000), 415)
        XCTAssertNil(list.storedAfterStep(to: 335, showing: 375, room: 1000))
        XCTAssertNil(list.storedAfterStep(to: 600, showing: list.maximum, room: 1000))
        XCTAssertNil(list.storedAfterStep(to: 455, showing: 415, room: 415))

        // Artifacts beside the chat shows at its standard width's window,
        // as before, and can then be dragged narrower or wider.
        let panel = ChatSidePanel.widths
        XCTAssertFalse(ChatSidePanel.fits(width: V2SplitLayout.minimumChatWidth + panel.standard))
        XCTAssertTrue(ChatSidePanel.fits(width: V2SplitLayout.minimumChatWidth + panel.standard + 1))
        XCTAssertLessThan(panel.minimum, panel.standard)
        XCTAssertEqual(panel.resolved(300, window: 1440, keeping: V2SplitLayout.minimumChatWidth), 300)
        XCTAssertEqual(panel.resolved(700, window: 1000, keeping: V2SplitLayout.minimumChatWidth), 1000 - V2SplitLayout.minimumChatWidth - 1)

        // A window with room for Artifacts beside a chat at the list's
        // standard width keeps it, the panel open or not: on an iPad Air in
        // landscape (1180 pt), a list dragged to its most still leaves a
        // chat the panel fits beside, so its toggle stays.
        let ipad = V2SplitLayout.ListColumn(window: 1180, stored: Double(list.maximum))
        XCTAssertGreaterThan(ipad.width, list.minimum)
        XCTAssertTrue(ChatSidePanel.fits(width: 1180 - ipad.width - 1))
        XCTAssertTrue(ChatSidePanel.fits(width: 1180 - ipad.room - 1))
        // A maximized Mac has room for the widest list and the panel.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1440, stored: Double(list.maximum)).width, list.maximum)
        // Too small for the panel anyway: the list keeps only the chat's
        // least width.
        XCTAssertEqual(V2SplitLayout.chatKeeps(window: 1000), V2SplitLayout.minimumChatWidth)
        // Where the panel starts to fit, the list's most drops from its
        // own most to the standard width: one point wider, the window
        // keeps the panel's room instead.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1146, stored: Double(list.maximum)).width, list.maximum)
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1147, stored: Double(list.maximum)).width, list.standard)
        XCTAssertFalse(ChatSidePanel.fits(width: 1000 - V2SplitLayout.listWidth - 1))
        // A drag under way lays the list out at the dragged width.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 1440, stored: 400, dragged: 450).width, 450)
        // A window that narrows mid-drag still leaves the chat its room.
        XCTAssertEqual(V2SplitLayout.ListColumn(window: 900, stored: 400, dragged: 550).width, 900 - V2SplitLayout.minimumChatWidth - 1)

        // The drawer shell's persistent sidebar drags the same way, from
        // the width it turns persistent at.
        let sidebar = SidebarLayoutMetrics.persistentSidebarWidths
        XCTAssertEqual(sidebar.standard, SidebarLayoutMetrics.persistentSidebarWidth)
        XCTAssertEqual(sidebar.resolved(460, window: SidebarLayoutMetrics.minimumPersistentLayoutWidth, keeping: SidebarLayoutMetrics.minimumChatWidth), sidebar.minimum)

        // Each is its own setting on the device.
        XCTAssertEqual(Set([list.key, panel.key, sidebar.key]).count, 3)
    }

    func testV2SplitListLeavesVoiceToTheChatBesideIt() {
        let project = ProjectSummary(id: "p1", title: "Trips", isHome: false, sessionCount: 0, previewSessions: [])
        // A chat beside the list has its own voice button (by the composer,
        // or a Mac's live call in the chat's header).
        XCTAssertTrue(V2SplitLayout.hasChatVoiceBeside(split: true, path: [.conversation], inRoom: false))
        XCTAssertTrue(V2SplitLayout.hasChatVoiceBeside(split: true, path: [.project(project), .conversation], inRoom: false))
        // No chat shown, a group room (no voice button), or one column
        // (the bar is down under a chat): the list keeps its voice.
        XCTAssertFalse(V2SplitLayout.hasChatVoiceBeside(split: true, path: [], inRoom: false))
        XCTAssertFalse(V2SplitLayout.hasChatVoiceBeside(split: true, path: [.project(project)], inRoom: false))
        XCTAssertFalse(V2SplitLayout.hasChatVoiceBeside(split: true, path: [.conversation], inRoom: true))
        XCTAssertFalse(V2SplitLayout.hasChatVoiceBeside(split: false, path: [.conversation], inRoom: false))
    }

    func testV2ListColumnKeepsLiveRowsBesideTheChat() {
        // #1353: the list, or a project's page, beside a chat still shows
        // its rows, so their Running keeps following the live registry.
        let project = ProjectSummary(id: "p1", title: "Trips", isHome: false, sessionCount: 0, previewSessions: [])
        XCTAssertTrue(V2SplitLayout.showsChatRows(split: true, path: [.conversation]))
        XCTAssertTrue(V2SplitLayout.showsChatRows(split: true, path: [.project(project), .conversation]))
        XCTAssertTrue(V2SplitLayout.showsChatRows(split: false, path: [.project(project)]))
        XCTAssertTrue(V2SplitLayout.showsChatRows(split: false, path: []))
        // One column, a chat covers the list; Artifacts shows no chat rows.
        XCTAssertFalse(V2SplitLayout.showsChatRows(split: false, path: [.conversation]))
        XCTAssertFalse(V2SplitLayout.showsChatRows(split: false, path: [.project(project), .conversation]))
        XCTAssertFalse(V2SplitLayout.showsChatRows(split: true, path: [.artifacts, .conversation]))
    }

    func testV2SplitListMarksWhatShowsBesideIt() {
        // #1363: the chat beside the list, or a group room in its place
        // (the open chat stays set under a room, so its row isn't marked).
        XCTAssertEqual(V2SplitLayout.openBeside(chatBeside: true, roomID: nil), .chat)
        XCTAssertEqual(V2SplitLayout.openBeside(chatBeside: true, roomID: "r1"), .room("r1"))
        // The placeholder, or Settings in the chat's column.
        XCTAssertEqual(V2SplitLayout.openBeside(chatBeside: false, roomID: nil), .nothing)
        XCTAssertEqual(V2SplitLayout.openBeside(chatBeside: false, roomID: "r1"), .nothing)

        // Beside the list, only the open chat's row is highlighted.
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: .chat), .open)
        XCTAssertEqual(V2RowSelection.chat(isActive: false, beside: .chat), .none)
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: .room("r1")), .none)
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: .nothing), .none)
        XCTAssertEqual(V2RowSelection.room("r1", beside: .room("r1")), .open)
        XCTAssertEqual(V2RowSelection.room("r2", beside: .room("r1")), .none)
        XCTAssertEqual(V2RowSelection.room("r1", beside: .chat), .none)
        // One column (a phone, or the list hidden) keeps the faint shade
        // Chats rows always had, and a bot's row keeps none.
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: nil), .faint)
        XCTAssertEqual(V2RowSelection.chat(isActive: false, beside: nil), .none)
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: nil, faintAlone: false), .none)
        XCTAssertEqual(V2RowSelection.chat(isActive: true, beside: .chat, faintAlone: false), .open)
        XCTAssertEqual(V2RowSelection.room("r1", beside: nil), .none)
    }

    func testV2TabBarSitsUnderTheListColumnOnly() {
        XCTAssertTrue(V2SplitLayout.tabBarUnderList(split: true, tab: .chats))
        XCTAssertTrue(V2SplitLayout.tabBarUnderList(split: true, tab: .bots))
        // Settings opens beside the Chats list.
        XCTAssertTrue(V2SplitLayout.settingsBesideList(split: true))
        XCTAssertTrue(V2SplitLayout.tabBarUnderList(split: true, tab: .settings))
        // No list column: Tasks, Live Pages, or the list hidden (one column).
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: true, tab: .tasks))
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: true, tab: .pages))
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: true, tab: .pinnedBot))
        XCTAssertFalse(V2SplitLayout.settingsBesideList(split: false))
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: false, tab: .settings))
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: false, tab: .chats))
    }

    // MARK: - The tabs' order (issue 2084)

    func testCodeTabIsOptionalAndDoesNotTakeChatRoutesOrKeys() {
        var layout = V2TabLayout.standard
        XCTAssertTrue(layout.isHidden(.code))
        // Five tabs show already: one gives way first.
        layout.setHidden(.tasks, true)
        layout.setHidden(.code, false)
        XCTAssertEqual(layout.shown, [.bots, .chats, .places, .code, .settings])
        XCTAssertEqual(V2TabLayout(stored: layout.stored), layout)
        XCTAssertFalse(V2Tab.chatTabs.contains(.code))
        XCTAssertEqual(V2Tab.conversationTab(selected: .code, isBotsChat: false), .chats)
        var hidden = V2ShellContext()
        hidden.isTabActive = false
        XCTAssertFalse(hidden.chatTakesKeys)
        layout.reset()
        XCTAssertTrue(layout.isHidden(.code))
    }

    func testAnUnsetTabLayoutIsTheStandardOne() {
        let layout = V2TabLayout(stored: nil)
        XCTAssertEqual(layout.shown, [.bots, .chats, .tasks, .places, .settings])
        // Pulse, Artifacts, Inbox, Live Pages, Studio, Code and Pinned Bot wait before Settings, hidden.
        XCTAssertEqual(layout.order, [.bots, .chats, .tasks, .places, .pulse, .artifacts, .inbox, .pages, .studio, .code, .pinnedBot, .settings])
        XCTAssertTrue(layout.isStandard)
        XCTAssertEqual(layout, V2TabLayout(stored: []))
        XCTAssertEqual(layout.stored, ["bots", "chats", "tasks", "places", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        // A list saved before Places and the pages could be tabs reads the
        // same: Places goes before its Settings.
        XCTAssertEqual(V2TabLayout(stored: ["bots", "chats", "tasks", "settings"]), layout)
    }

    func testConduitOpensOnTheFirstTabShown() {
        XCTAssertEqual(V2TabLayout(stored: ["chats", "bots", "tasks", "settings"]).first, .chats)
        XCTAssertEqual(V2TabLayout(stored: ["tasks", "chats", "bots", "settings"]).first, .tasks)
        // A hidden first tab passes it to the next one.
        XCTAssertEqual(V2TabLayout(stored: ["-bots", "chats", "tasks", "settings"]).first, .chats)
        XCTAssertEqual(V2TabLayout(stored: ["-bots", "-tasks", "settings", "chats"]).first, .settings)
    }

    func testAHiddenTabLeavesTheBarButKeepsItsPlace() {
        var layout = V2TabLayout.standard
        layout.setHidden(.tasks, true)
        XCTAssertEqual(layout.shown, [.bots, .chats, .places, .settings])
        XCTAssertEqual(layout.stored, ["bots", "chats", "-tasks", "places", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        XCTAssertFalse(layout.isStandard)
        layout.setHidden(.tasks, false)
        XCTAssertEqual(layout.shown, [.bots, .chats, .tasks, .places, .settings])
        XCTAssertTrue(layout.isStandard)
    }

    func testSessionsPlacesAndSettingsCannotBeHidden() {
        var layout = V2TabLayout.standard
        layout.setHidden(.chats, true)
        layout.setHidden(.places, true)
        layout.setHidden(.settings, true)
        XCTAssertEqual(layout.shown, [.bots, .chats, .tasks, .places, .settings])
        XCTAssertFalse(layout.canHide(.chats))
        XCTAssertFalse(layout.canHide(.places))
        XCTAssertFalse(layout.canHide(.settings))
        XCTAssertTrue(layout.canHide(.bots))
        XCTAssertTrue(layout.canHide(.tasks))
        // A stored list that hides them (hand-edited, or another build's)
        // shows them anyway.
        let stored = V2TabLayout(stored: ["-chats", "-settings", "-bots", "-tasks", "-places"])
        XCTAssertEqual(stored.shown, [.chats, .settings, .places])
    }

    func testAnOddStoredTabListStillListsEveryTabOnce() {
        // A name twice counts once; a tab left out is shown after the rest.
        let layout = V2TabLayout(stored: ["chats", "chats", "-chats", "settings"])
        XCTAssertEqual(layout.order, [.chats, .settings, .bots, .tasks, .places, .pulse, .artifacts, .inbox, .pages, .studio, .code, .pinnedBot])
        XCTAssertEqual(layout.shown, [.chats, .settings, .bots, .tasks, .places])
        // A tab a newer Conduit added is kept for it, in neither list here.
        let newer = V2TabLayout(stored: ["canvas", "chats", "-files", "bots", "tasks", "settings", ""])
        XCTAssertEqual(newer.shown, [.chats, .bots, .tasks, .places, .settings])
        XCTAssertEqual(newer.stored, ["canvas", "chats", "-files", "bots", "tasks", "places", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        // An edit here keeps them where the newer Conduit put them: each
        // goes with the tab it came after.
        var edited = newer
        edited.setHidden(.tasks, true)
        XCTAssertEqual(edited.stored, ["canvas", "chats", "-files", "bots", "-tasks", "places", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        edited.move(fromOffsets: [0], toOffset: 4)
        XCTAssertEqual(edited.stored, ["canvas", "bots", "-tasks", "places", "chats", "-files", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        XCTAssertEqual(V2TabLayout(stored: edited.stored), edited)
    }

    func testMovingATabChangesTheBarAndTheTabConduitOpensOn() {
        var layout = V2TabLayout.standard
        layout.move(fromOffsets: [1], toOffset: 0)
        XCTAssertEqual(layout.shown, [.chats, .bots, .tasks, .places, .settings])
        XCTAssertEqual(layout.first, .chats)
        layout.reset()
        XCTAssertEqual(layout, .standard)
    }

    func testAHiddenTabStandsInTheBarOnlyWhileItShows() {
        let layout = V2TabLayout(stored: ["chats", "-tasks", "-bots", "settings"])
        XCTAssertEqual(layout.bar(selected: .chats), [.chats, .places, .settings])
        // A link to a task with Tasks hidden: the tab stands in its place
        // until the reader leaves it.
        XCTAssertEqual(layout.bar(selected: .tasks), [.chats, .tasks, .places, .settings])
        XCTAssertEqual(layout.bar(selected: .bots), [.chats, .bots, .places, .settings])
    }

    func testAHiddenBotsTabIsNotMadeAtLaunch() {
        XCTAssertEqual(V2TabLayout.standard.madeAtLaunch(opensOn: .bots), [.bots, .chats])
        let sessionsFirst = V2TabLayout(stored: ["chats", "bots", "tasks", "settings"])
        XCTAssertEqual(sessionsFirst.madeAtLaunch(opensOn: .chats), [.bots, .chats])
        let noBots = V2TabLayout(stored: ["chats", "-bots", "tasks", "settings"])
        XCTAssertEqual(noBots.madeAtLaunch(opensOn: .chats), [.chats])
        // A Bot Chat iOS closed Conduit on opens there all the same.
        XCTAssertEqual(noBots.madeAtLaunch(opensOn: .bots), [.bots, .chats])
        let tasksFirst = V2TabLayout(stored: ["tasks", "-bots", "chats", "settings"])
        XCTAssertEqual(tasksFirst.madeAtLaunch(opensOn: .tasks), [.tasks, .chats])
    }

    @MainActor
    func testTheTabLayoutStoreSavesAndFollowsTheDefaults() throws {
        let suite = "V2TabLayoutStoreTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = V2TabLayoutStore(defaults: defaults)
        XCTAssertTrue(store.layout.isStandard)
        var layout = store.layout
        layout.move(fromOffsets: [1], toOffset: 0)
        layout.setHidden(.bots, true)
        store.save(layout)
        XCTAssertEqual(defaults.stringArray(forKey: V2TabLayout.key), ["chats", "-bots", "tasks", "places", "-pulse", "-artifacts", "-inbox", "-pages", "-studio", "-code", "-pinnedBot", "settings"])
        // Another device's layout, written by Sync across devices.
        defaults.set(["tasks", "chats", "bots", "settings"], forKey: V2TabLayout.key)
        store.reload()
        XCTAssertEqual(store.layout.shown, [.tasks, .chats, .bots, .places, .settings])
        XCTAssertEqual(V2TabLayoutStore(defaults: defaults).layout, store.layout)
        // A dashboard without Pulse: its tab leaves the bar and the keys.
        defaults.set(["pulse", "chats", "bots", "-tasks", "settings"], forKey: V2TabLayout.key)
        store.reload()
        XCTAssertEqual(store.tabs, [.pulse, .chats, .bots, .places, .settings])
        store.setAvailable(.pulse, false)
        XCTAssertEqual(store.tabs, [.chats, .bots, .places, .settings])
        store.setAvailable(.pulse, true)
        XCTAssertEqual(store.tabs.first, .pulse)
    }

    func testPulseAndArtifactsCanBeTabsUpToFive() {
        var layout = V2TabLayout.standard
        // Places fills the standard bar: a page waits for another to come off.
        XCTAssertFalse(layout.canShow(.pulse))
        layout.setHidden(.tasks, true)
        XCTAssertTrue(layout.canShow(.pulse))
        layout.setHidden(.pulse, false)
        XCTAssertEqual(layout.shown, [.bots, .chats, .places, .pulse, .settings])
        XCTAssertFalse(layout.isStandard)
        // The bar is full: Artifacts waits for another to come off.
        XCTAssertFalse(layout.canShow(.artifacts))
        layout.setHidden(.artifacts, false)
        XCTAssertEqual(layout.shown.count, V2TabLayout.mostShown)
        layout.setHidden(.bots, true)
        layout.setHidden(.artifacts, false)
        XCTAssertEqual(layout.shown, [.chats, .places, .pulse, .artifacts, .settings])
        // A stored list from before Places with five shown: Places takes
        // the last page's place, which still opens from Places.
        let six = V2TabLayout(stored: ["bots", "chats", "tasks", "pulse", "artifacts", "settings"])
        XCTAssertEqual(six.shown, [.bots, .chats, .tasks, .places, .settings])
        layout.reset()
        XCTAssertEqual(layout, .standard)
    }

    /// Studio is a page that can be a tab too, off until turned on (Eric
    /// 2026-12-15): it doesn't take a place in the bar by default.
    func testStudioIsAnOptionalTabOffUntilTurnedOn() {
        XCTAssertTrue(V2TabLayout.optional.contains(.studio))
        XCTAssertTrue(V2TabLayout.standard.isHidden(.studio))
        var layout = V2TabLayout(stored: ["bots", "chats", "-tasks", "places", "settings"])
        layout.setHidden(.studio, false)
        XCTAssertEqual(layout.shown, [.bots, .chats, .places, .studio, .settings])
        XCTAssertEqual(V2TabLayout(stored: layout.stored), layout)
        // Not a page a chat is pushed in: it has its own films' stack.
        XCTAssertFalse(V2Tab.chatTabs.contains(.studio))
        XCTAssertTrue(V2Tab.chatTabs.contains(.places))
    }

    func testAPulseTabStaysOutWhereTheDashboardHasNoPulse() {
        let layout = V2TabLayout(stored: ["pulse", "chats", "bots", "-tasks", "places", "settings"])
        XCTAssertEqual(layout.first, .pulse)
        XCTAssertEqual(layout.first(without: [.pulse]), .chats)
        XCTAssertEqual(layout.bar(selected: .chats, without: [.pulse]), [.chats, .bots, .places, .settings])
        // A chat opened from it is still showing: the tab stays until it's left.
        XCTAssertEqual(layout.bar(selected: .pulse, without: [.pulse]).first, .pulse)
        // Its switch can't turn it on there, but can turn it off.
        XCTAssertTrue(layout.canSwitch(.pulse, without: [.pulse]))
        var off = layout
        off.setHidden(.pulse, true)
        XCTAssertFalse(off.canSwitch(.pulse, without: [.pulse]))
        XCTAssertTrue(off.canSwitch(.pulse, without: []))
    }

    /// Five shown with a Pulse this dashboard lacks: Artifacts waits for a
    /// place, and Pulse's switch here gives it one (issue 2432).
    func testAPulseThisDashboardLacksCanGiveBackItsPlace() {
        var layout = V2TabLayout(stored: ["bots", "chats", "pulse", "-artifacts", "places", "settings"])
        XCTAssertFalse(layout.canSwitch(.artifacts, without: [.pulse]))
        XCTAssertTrue(layout.canSwitch(.pulse, without: [.pulse]))
        XCTAssertFalse(layout.canSwitch(.settings, without: [.pulse]))
        layout.setHidden(.pulse, true)
        XCTAssertTrue(layout.canSwitch(.artifacts, without: [.pulse]))
        layout.setHidden(.artifacts, false)
        XCTAssertEqual(layout.bar(selected: .chats, without: [.pulse]), [.bots, .chats, .artifacts, .places, .settings])
    }

    func testAChatOpenedFromAPageTabStaysInIt() {
        XCTAssertEqual(V2Tab.conversationTab(selected: .pulse, isBotsChat: false), .pulse)
        XCTAssertEqual(V2Tab.conversationTab(selected: .pulse, isBotsChat: true), .pulse)
        XCTAssertEqual(V2Tab.conversationTab(selected: .artifacts, isBotsChat: false), .artifacts)
        // A new chat out of a room is an ordinary one wherever it starts.
        XCTAssertEqual(V2Tab.conversationTab(selected: .pulse, isBotsChat: false, fromPageTab: false), .chats)
        // The window keeps it for the launch after iOS ends Conduit.
        let stored = V2ReopenedConversation.record(showing: .pulse, path: [.conversation], roomID: nil)
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: stored, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: true),
            V2ReopenedConversation.Launch(tab: .pulse, path: [.conversation])
        )
        XCTAssertNil(V2ReopenedConversation.launch(stored: stored, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: false))
        let artifacts = V2ReopenedConversation.record(showing: .artifacts, path: [.conversation], roomID: nil)
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: artifacts, lastChat: nil, hasSavedCopy: true, projects: [], showsPulse: false)?.tab,
            .artifacts
        )
        // The page itself showing keeps nothing: the launch opens on the first tab.
        XCTAssertEqual(V2ReopenedConversation.record(showing: .pulse, path: [], roomID: nil), "")
    }

    func testV2SplitListStackLeavesOutTheConversation() {
        let project = ProjectSummary(id: "p1", title: "Trips", isHome: false, sessionCount: 0, previewSessions: [])
        XCTAssertEqual(V2SplitLayout.listRoutes([.conversation]), [])
        XCTAssertEqual(V2SplitLayout.listRoutes([.project(project), .conversation]), [.project(project)])
        XCTAssertEqual(V2SplitLayout.listRoutes([.artifacts]), [.artifacts])
    }

    func testV2SplitListPushKeepsTheConversationLast() {
        let project = ProjectSummary(id: "p1", title: "Trips", isHome: false, sessionCount: 0, previewSessions: [])
        // A page pushed in the list column while a chat is open.
        XCTAssertEqual(
            V2SplitLayout.tabRoutes(listing: [.project(project)], keepsConversation: true),
            [.project(project), .conversation]
        )
        // Popped back to the list: the chat stays open beside it.
        XCTAssertEqual(V2SplitLayout.tabRoutes(listing: [], keepsConversation: true), [.conversation])
        // No chat open: the list's pages only.
        XCTAssertEqual(V2SplitLayout.tabRoutes(listing: [.artifacts], keepsConversation: false), [.artifacts])
    }

    func testColumnsTakeTheWindowSideInsetsOnlyOnTheSidesTheyReach() {
        // An iPhone Duo's inner screen in landscape: its side status bar.
        let window = WindowSideInsets(EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 84), width: 867)
        XCTAssertEqual(window, WindowSideInsets(leading: 0, trailing: 84, width: 867))
        // The list beside a chat never reaches the trailing edge (#1765),
        // and its screens keep to the column's width.
        XCTAssertEqual(window.reaching(.leading, width: 375), WindowSideInsets(leading: 0, trailing: 0, width: 375))
        XCTAssertEqual(window.reaching(.trailing, width: 491), WindowSideInsets(leading: 0, trailing: 84, width: 491))
        // One column reaches both; a landscape iPhone keeps its sensor's side.
        let phone = WindowSideInsets(leading: 62, trailing: 62)
        XCTAssertEqual(phone.reaching([.leading, .trailing]), phone)
        XCTAssertEqual(phone.reaching(.leading), WindowSideInsets(leading: 62, trailing: 0))
        // A column never gets a negative width to keep to.
        XCTAssertEqual(window.reaching(.trailing, width: -4).width, 0)
        // The Duo's outer screen: the shell's 382 pt beside the 84 pt strip
        // caps every screen, so a stack can't grow past it (build 258).
        let outer = WindowSideInsets(EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84), width: 382)
        XCTAssertEqual(outer.width, 382)
    }

    func testTopBarsClearWhatAWindowCornerStandsOverThem() {
        // Nothing in the corners (an iPhone, a full-screen iPad): the
        // bar's own 16 pt.
        XCTAssertEqual(WindowCornerReach.padding(16, reach: 0), 16)
        // The Duo's outer screen's rounded corner reaches 2.33 pt into a
        // bar: inside its padding, so nothing moves.
        let outer = WindowCornerReach(
            adapted: NSDirectionalEdgeInsets(top: 0, leading: 2.33, bottom: 0, trailing: 0),
            plain: NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        )
        XCTAssertEqual(WindowCornerReach.padding(16, reach: outer.leading), 16)
        XCTAssertEqual(WindowCornerReach.padding(16, reach: outer.trailing), 16)
        // A Duo's inner screen in portrait: the clock's panel reaches past
        // the padding, so the controls stand the gap clear of it (a
        // tester's TestFlight report, 2026-11-26).
        XCTAssertEqual(WindowCornerReach.padding(16, reach: 110), 110 + WindowCornerReach.gap)
        // What the corners add to the safe area, never less than nothing.
        let inner = WindowCornerReach(
            adapted: NSDirectionalEdgeInsets(top: 24, leading: 0, bottom: 0, trailing: 120),
            plain: NSDirectionalEdgeInsets(top: 24, leading: 4, bottom: 0, trailing: 10)
        )
        XCTAssertEqual(inner, WindowCornerReach(leading: 0, trailing: 110))
        // The drawer's header, read inside its column's 14 pt: a corner
        // reaching 96 pt past it pads the row the gap clear of it, and a
        // side nothing reaches takes nothing.
        let drawer = WindowCornerReach(leading: 96, trailing: 0).paddings(base: 0)
        XCTAssertEqual(drawer.leading, 96 + WindowCornerReach.gap)
        XCTAssertEqual(drawer.trailing, 0)
        // A sheet's header pads both sides alike, so its title stays
        // centered.
        let sheet = inner.paddings(base: 16, symmetric: true)
        XCTAssertEqual(sheet.leading, sheet.trailing)
        XCTAssertEqual(sheet.trailing, 110 + WindowCornerReach.gap)
    }

    // MARK: - A Duo's fold (issue 3593)

    func testAFoldHalfOpenAsABookSplitsTheWindowInTwoHalves() {
        // The inner screen held like a book: 867 pt beside the 84 pt
        // strip, the crease and its margins 20 pt wide at 466.
        let book = WindowFold(frame: CGRect(x: 456, y: 0, width: 20, height: 669), isActive: true)
        XCTAssertTrue(book.splitsSideBySide)
        XCTAssertFalse(book.splitsTopAndBottom)
        XCTAssertEqual(book.sideBySideHalves(width: 867), WindowFold.Halves(leading: 456, crease: 20, trailing: 391))
        // Fully open the crease is inactive: a layout may span it.
        let flat = WindowFold(frame: book.frame, isActive: false)
        XCTAssertFalse(flat.splitsSideBySide)
        XCTAssertNil(flat.sideBySideHalves(width: 867))
        // Held like a laptop the crease runs side to side.
        let laptop = WindowFold(frame: CGRect(x: 0, y: 465, width: 669, height: 20), isActive: true)
        XCTAssertTrue(laptop.splitsTopAndBottom)
        XCTAssertNil(laptop.sideBySideHalves(width: 669))
        // A column the fold only grazes (the chat beside the list, which
        // starts at the crease) lays out as if there were none.
        let grazing = WindowFold(frame: CGRect(x: -10, y: 0, width: 20, height: 669), isActive: true)
        XCTAssertNil(grazing.sideBySideHalves(width: 391))
        // A half narrower than the Artifacts panel's least width is no half.
        let offCentre = WindowFold(frame: CGRect(x: 560, y: 0, width: 20, height: 669), isActive: true)
        XCTAssertNil(offCentre.sideBySideHalves(width: 867))
    }

    func testAChatHalfOpenAsALaptopKeepsItsBarUnderTheCrease() {
        // The inner screen held like a laptop, 669 x 951 with the chat
        // under its header from y 0: the crease and its margins at 455-496,
        // in the chat's own coordinates, the chat 880 pt tall.
        let laptop = WindowFold(frame: CGRect(x: 0, y: 455, width: 669, height: 41), isActive: true)
        let deck = ChatFoldDeck.make(height: 880, fold: laptop)
        XCTAssertEqual(deck, ChatFoldDeck(upper: 455, crease: 41, lower: 384))
        // The bar's top is the crease's: the transcript ends above it.
        XCTAssertEqual(880 - (deck?.height ?? 0), 455)
        // The keyboard up: the chat ends at its top, a few points under the
        // crease, so the chat keeps its usual layout.
        XCTAssertNil(ChatFoldDeck.make(height: 506, fold: laptop))
        // Still held like a laptop, so a card shown in the deck stays in
        // the bar, over the composer, with its focus.
        XCTAssertTrue(ChatFoldDeck.isLaptop(fold: laptop))
        XCTAssertFalse(ChatFoldDeck.isLaptop(fold: WindowFold(frame: laptop.frame, isActive: false)))
        // Fully open, held like a book, or no fold: no deck.
        XCTAssertNil(ChatFoldDeck.make(height: 880, fold: WindowFold(frame: laptop.frame, isActive: false)))
        XCTAssertNil(ChatFoldDeck.make(height: 880, fold: WindowFold(frame: CGRect(x: 456, y: 0, width: 20, height: 669), isActive: true)))
        XCTAssertNil(ChatFoldDeck.make(height: 880, fold: nil))
        // A crease near the chat's top leaves the transcript too little.
        let high = WindowFold(frame: CGRect(x: 0, y: 120, width: 669, height: 41), isActive: true)
        XCTAssertNil(ChatFoldDeck.make(height: 880, fold: high))
        XCTAssertFalse(ChatFoldDeck.isLaptop(fold: high))
    }

    func testASheetHalfOpenAsALaptopOpensUnderTheCrease() {
        // The window's 384 pt under the crease: the medium detent becomes
        // that, so the grabber sits under the fold; large stays.
        let detents = FoldSheetDetents.detents([.medium, .large], lower: 384)
        XCTAssertEqual(detents, [.height(384), .large])
        // Flat, or a sheet with no medium detent: as given.
        XCTAssertEqual(FoldSheetDetents.detents([.medium, .large], lower: nil), [.medium, .large])
        XCTAssertEqual(FoldSheetDetents.detents([.large], lower: 384), [.large])
        // A sheet that only opens half way: the half under the crease, and
        // large, since that half is less than medium.
        XCTAssertEqual(FoldSheetDetents.detents([.medium], lower: 384), [.height(384), .large])
    }

    func testBotScreenHalfOpenAsALaptopKeepsTheScreenAboveTheCrease() {
        // The scroll's 16 pt top padding and 12 pt above the crease come off
        // the room over it; the crease pads the group underneath.
        let deck = ChatFoldDeck(upper: 455, crease: 41, lower: 384)
        XCTAssertEqual(BotScreenFoldLayout.screenRoom(deck), 427)
        XCTAssertEqual(BotScreenFoldLayout.screenRoom(deck) + 16 + 12, deck.upper)
        // A crease right at the top leaves no negative room.
        XCTAssertEqual(BotScreenFoldLayout.screenRoom(ChatFoldDeck(upper: 20, crease: 41, lower: 384)), 0)
    }

    func testTheColumnsMeetAtABooksCreaseWhateverTheUserDragged() {
        let halves = WindowFold.Halves(leading: 456, crease: 20, trailing: 391)
        let column = V2SplitLayout.ListColumn(window: 867, stored: 560, dragged: 400, fold: halves)
        XCTAssertEqual(column.width, 456)
        XCTAssertEqual(column.room, 456)
        XCTAssertEqual(column.crease, 20)
        XCTAssertTrue(column.meetsAtFold)
        XCTAssertFalse(column.isSetAside)
        // The chat's Work or Artifacts panel takes the list's half.
        let aside = V2SplitLayout.ListColumn(window: 867, stored: 560, fold: halves, setAside: true)
        XCTAssertEqual(aside.width, 0)
        XCTAssertNil(aside.crease)
        XCTAssertTrue(aside.isSetAside)
        XCTAssertTrue(aside.meetsAtFold)
        // A list the user hid shows again half open as a book, and hides
        // again flat.
        XCTAssertTrue(V2SplitLayout.showsList(userBeside: false, fold: halves))
        XCTAssertFalse(V2SplitLayout.showsList(userBeside: false, fold: nil))
        XCTAssertTrue(V2SplitLayout.showsList(userBeside: true, fold: nil))
        // Without a fold the list is as wide as the user dragged it.
        let flat = V2SplitLayout.ListColumn(window: 1366, stored: 420)
        XCTAssertEqual(flat.width, 420)
        XCTAssertNil(flat.crease)
        XCTAssertFalse(flat.meetsAtFold)
    }

    func testTheTabsStandInADuosStatusStripOnly() {
        // An iPhone Duo's outer screen: the strip's 84 pt on the right.
        let outer = V2StatusStrip(insets: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 84), isPhone: true)
        XCTAssertEqual(outer?.edge, .trailing)
        XCTAssertEqual(outer?.width, 84)
        // The tabs take the 50 pt column of iOS's own controls in the
        // strip, 24 pt in from the screen's edge (issue 2118).
        XCTAssertEqual(outer?.columnWidth, 50)
        XCTAssertEqual(outer?.columnOuterMargin, 24)
        // A narrower strip keeps the column inside it.
        let narrow = V2StatusStrip(insets: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 72), isPhone: true)
        XCTAssertEqual(narrow?.columnWidth, 50)
        XCTAssertEqual(narrow?.columnOuterMargin, 18)
        // A strip on the left works the same.
        XCTAssertEqual(V2StatusStrip(insets: EdgeInsets(top: 0, leading: 84, bottom: 20, trailing: 0), isPhone: true)?.edge, .leading)
        // A landscape iPhone's sensor insets both sides: the floating bar.
        XCTAssertNil(V2StatusStrip(insets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62), isPhone: true))
        // A portrait phone, and a side inset too narrow for the tabs.
        XCTAssertNil(V2StatusStrip(insets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0), isPhone: true))
        XCTAssertNil(V2StatusStrip(insets: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 44), isPhone: true))
        // An iPad or Mac window never has one, whatever its insets.
        XCTAssertNil(V2StatusStrip(insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 84), isPhone: false))
    }

    func testAPageBesideADuosStripTabsFoldsItsToolbar() {
        // Pulse as its tab's root on the outer screen: its buttons share
        // the strip with the tabs, so it keeps two (issue 4680).
        XCTAssertTrue(V2StatusStrip.pageToolbarFolds(trailingStrip: true, isSplit: false, isRootCovered: false))
        XCTAssertEqual(V2StatusStrip.pageToolbarLimit, 2)
        // Pushed over a tab's root, the page hides the tabs and keeps all.
        XCTAssertFalse(V2StatusStrip.pageToolbarFolds(trailingStrip: true, isSplit: false, isRootCovered: true))
        // Beside the list, and on every window without a strip, nothing folds.
        XCTAssertFalse(V2StatusStrip.pageToolbarFolds(trailingStrip: true, isSplit: true, isRootCovered: false))
        // A leading strip, or none: the trailing buttons have their corner.
        XCTAssertFalse(V2StatusStrip.pageToolbarFolds(trailingStrip: false, isSplit: false, isRootCovered: false))
        // Pulse: Add with Quiet, Left out and Learned folds them into More.
        XCTAssertTrue(V2PulsePage.foldsSecondaryButtons(besideStripTabs: true, takesAsks: true, offersQuiet: true, explainsLearning: true))
        // Add and Learned alone (quiet now, no Left out) are two: no fold.
        XCTAssertFalse(V2PulsePage.foldsSecondaryButtons(besideStripTabs: true, takesAsks: true, offersQuiet: false, explainsLearning: false))
        // No Add: Quiet and Learned fit, a third folds.
        XCTAssertFalse(V2PulsePage.foldsSecondaryButtons(besideStripTabs: true, takesAsks: false, offersQuiet: true, explainsLearning: false))
        XCTAssertTrue(V2PulsePage.foldsSecondaryButtons(besideStripTabs: true, takesAsks: false, offersQuiet: true, explainsLearning: true))
        // Not beside the strip's tabs: all four stay, whatever they are.
        XCTAssertFalse(V2PulsePage.foldsSecondaryButtons(besideStripTabs: false, takesAsks: true, offersQuiet: true, explainsLearning: true))
    }

    func testReadableWidthMarginCentersAndNeverGoesNegative() {
        XCTAssertEqual(ReadableWidth.margin(available: 400, maxWidth: ReadableWidth.chat), 0)
        XCTAssertEqual(ReadableWidth.margin(available: 760, maxWidth: 760), 0)
        XCTAssertEqual(ReadableWidth.margin(available: 1000, maxWidth: 760), 120)
        XCTAssertEqual(ReadableWidth.margin(available: 1001, maxWidth: 760), 120)
    }

    func testChatColumnWidensWithTheWindowUpToItsCap() {
        // A phone, and an iPad beside the list, keep the 760 pt column.
        for width: CGFloat in [375, 760, 1001, 1056] {
            XCTAssertEqual(ReadableWidth.chat(available: width, systemGrowsTextStyles: true), ReadableWidth.chat, "\(width) pt keeps 760 pt.")
        }
        // A wider window widens it with the window.
        XCTAssertEqual(ReadableWidth.chat(available: 1057, systemGrowsTextStyles: true), 761)
        XCTAssertEqual(ReadableWidth.chat(available: 1376, systemGrowsTextStyles: true), 990)
        XCTAssertGreaterThan(ReadableWidth.chat(available: 1300, systemGrowsTextStyles: true), ReadableWidth.chat(available: 1200, systemGrowsTextStyles: true))
        // A maximized window stops at the cap.
        for width: CGFloat in [1445, 1800, 3000] {
            XCTAssertEqual(ReadableWidth.chat(available: width, systemGrowsTextStyles: true), ReadableWidth.chatMax, "\(width) pt stops at the cap.")
        }
        XCTAssertEqual(ReadableWidth.margin(available: 1800, maxWidth: ReadableWidth.chat(available: 1800, systemGrowsTextStyles: true)), 380)
        // A Mac's takes most of the window, up to where its text stops
        // growing (760 x 1.5 x 2.2).
        XCTAssertEqual(ReadableWidth.chat(available: 1001, systemGrowsTextStyles: false), 800)
        XCTAssertEqual(ReadableWidth.chat(available: 2240, systemGrowsTextStyles: false), 1792)
        XCTAssertEqual(ReadableWidth.chat(available: 4000, systemGrowsTextStyles: false), 2508, accuracy: 0.001)
        XCTAssertEqual(ReadableWidth.settings(available: 2240, systemGrowsTextStyles: false), 1792)
    }

    func testChatTextStepsUpWithTheColumn() {
        // A phone, and an iPad beside the list, keep the system's size.
        for width: CGFloat in [375, 1001, 1056, 1180] {
            XCTAssertEqual(ReadableWidth.textSteps(column: ReadableWidth.chat(available: width, systemGrowsTextStyles: true), base: ReadableWidth.chat), 0, "\(width) pt keeps the size.")
        }
        // Each step once the column holds as many words a line at it.
        XCTAssertEqual(ReadableWidth.textSteps(column: 850, base: ReadableWidth.chat), 1)
        XCTAssertEqual(ReadableWidth.textSteps(column: 938, base: ReadableWidth.chat), 1)
        XCTAssertEqual(ReadableWidth.textSteps(column: 939, base: ReadableWidth.chat), 2)
        // An iPad's whole window with the list hidden, and a maximized one.
        XCTAssertEqual(ReadableWidth.textSteps(column: ReadableWidth.chat(available: 1376, systemGrowsTextStyles: true), base: ReadableWidth.chat), 2)
        XCTAssertEqual(ReadableWidth.textSteps(column: ReadableWidth.chat(available: 1800, systemGrowsTextStyles: true), base: ReadableWidth.chat), 3)
        // From the system's size: never past the largest standard size, and
        // none at an accessibility size.
        XCTAssertEqual(ReadableWidth.textSteps(column: 1040, base: ReadableWidth.chat, from: .large), 3)
        XCTAssertEqual(ReadableWidth.textSteps(column: 1040, base: ReadableWidth.chat, from: .xxLarge), 1)
        XCTAssertEqual(ReadableWidth.textSteps(column: 1040, base: ReadableWidth.chat, from: .xxxLarge), 0)
        XCTAssertEqual(ReadableWidth.textSteps(column: 1040, base: ReadableWidth.chat, from: .accessibility1), 0)
    }

    func testSettingsColumnWidensAndStepsItsText() {
        // A sheet, and an iPad's window beside nothing wider, keep 720 pt.
        for width: CGFloat in [375, 720, 1000] {
            XCTAssertEqual(ReadableWidth.settings(available: width, systemGrowsTextStyles: true), ReadableWidth.settings, "\(width) pt keeps 720 pt.")
            XCTAssertEqual(ReadableWidth.textSteps(column: ReadableWidth.settings(available: width, systemGrowsTextStyles: true), base: ReadableWidth.settings), 0)
        }
        XCTAssertEqual(ReadableWidth.settings(available: 1200, systemGrowsTextStyles: true), 864)
        XCTAssertEqual(ReadableWidth.textSteps(column: 864, base: ReadableWidth.settings), 1)
        // A maximized window stops at the cap, three steps up.
        XCTAssertEqual(ReadableWidth.settings(available: 1800, systemGrowsTextStyles: true), ReadableWidth.settingsMax)
        XCTAssertEqual(ReadableWidth.textSteps(column: ReadableWidth.settingsMax, base: ReadableWidth.settings), 3)
    }

    func testColumnsSetTheirTextForTheirContent() {
        // A maximized chat steps its own text and its transcript, and is
        // the base for the cards inside it.
        let chat = ReadableWidth.columnText(column: ReadableWidth.chatMax, base: ReadableWidth.chat, scalesChatText: true, size: .large, systemGrowsTextStyles: true)
        XCTAssertEqual(chat.size, .xxxLarge)
        XCTAssertEqual(chat.chatSteps, 3)
        XCTAssertEqual(chat.text, ColumnText(base: .large))
        // Settings steps its own text; no transcript takes the steps.
        let settings = ReadableWidth.columnText(column: ReadableWidth.settingsMax, base: ReadableWidth.settings, scalesChatText: false, size: .large, systemGrowsTextStyles: true)
        XCTAssertEqual(settings.size, .xxxLarge)
        XCTAssertEqual(settings.chatSteps, 0)
        XCTAssertEqual(settings.text, ColumnText(base: .large))
        // A fixed column (a call, a list alone) changes nothing and is no base.
        let fixed = ReadableWidth.columnText(column: 2000, base: nil, scalesChatText: false, size: .large, systemGrowsTextStyles: true)
        XCTAssertEqual(fixed.size, .large)
        XCTAssertEqual(fixed.chatSteps, 0)
        XCTAssertNil(fixed.text)
        // An accessibility size stays as the user set it.
        let accessible = ReadableWidth.columnText(column: ReadableWidth.chatMax, base: ReadableWidth.chat, scalesChatText: true, size: .accessibility2, systemGrowsTextStyles: true)
        XCTAssertEqual(accessible.size, .accessibility2)
        XCTAssertEqual(accessible.chatSteps, 0)
        XCTAssertEqual(accessible.text, ColumnText(base: .accessibility2))
    }

    func testMacColumnsGrowTheirTextByScale() {
        // A Mac draws every size alike: no steps, a scale with the column
        // from 1.5 times its base width, up to 2.2.
        let wide = ReadableWidth.columnText(column: 1792, base: ReadableWidth.chat, scalesChatText: true, size: .large, systemGrowsTextStyles: false)
        XCTAssertEqual(wide.size, .large)
        XCTAssertEqual(wide.chatSteps, 0)
        XCTAssertEqual(wide.text, ColumnText(base: .large, scale: 1.55))
        let narrow = ReadableWidth.columnText(column: 1040, base: ReadableWidth.chat, scalesChatText: true, size: .large, systemGrowsTextStyles: false)
        XCTAssertEqual(narrow.text, ColumnText(base: .large, scale: 1))
        let widest = ReadableWidth.columnText(column: 4000, base: ReadableWidth.settings, scalesChatText: false, size: .large, systemGrowsTextStyles: false)
        XCTAssertEqual(widest.text, ColumnText(base: .large, scale: 2.2))
        let fixed = ReadableWidth.columnText(column: 2000, base: nil, scalesChatText: false, size: .large, systemGrowsTextStyles: false)
        XCTAssertNil(fixed.text)

        XCTAssertTrue(ScaledFont.systemGrowsTextStyles(drawn: ChatTypography.standardBodySizes))
        XCTAssertFalse(ScaledFont.systemGrowsTextStyles(drawn: Array(repeating: 17, count: 7)))

        // Transcript, cards' UIKit text and text styles all grow by the scale.
        let column = ColumnText(base: .large, scale: 1.5)
        XCTAssertEqual(ChatTextAppearance(size: .default).widened(steps: 0, in: column).widthScale, 1.5, accuracy: 0.0001)
        let subheadline = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        XCTAssertEqual(UIFont.preferredFont(forTextStyle: .subheadline, in: .large, from: column).pointSize, subheadline * 1.5, accuracy: 0.001)
        XCTAssertEqual(ScaledFont.caption.font(in: column), Font.system(size: 18, weight: .regular, design: .default))
        // A Mac draws text styles at their default size whatever the
        // system's, an accessibility size included: scaled from there.
        XCTAssertEqual(ScaledFont.caption.font(in: ColumnText(base: .accessibility2, scale: 1.5)), Font.system(size: 18, weight: .regular, design: .default))
        XCTAssertNotEqual(
            ChatTextAppearance(size: .default).widened(steps: 0, in: column).cacheIdentity,
            ChatTextAppearance(size: .default).cacheIdentity
        )
    }

    func testScaledFontIsTheTextStyleUnlessScaled() {
        XCTAssertEqual(ScaledFont.caption.font(), Font.caption)
        XCTAssertEqual(ScaledFont.subheadline.weight(.semibold).font(), Font.subheadline.weight(.semibold))
        XCTAssertEqual(ScaledFont.footnote.monospaced().font(), Font.footnote.monospaced())
        XCTAssertEqual(ScaledFont.caption2.monospacedDigit().font(), Font.caption2.monospacedDigit())
        XCTAssertEqual(ScaledFont.system(.title, design: .rounded).font(), Font.system(.title, design: .rounded))
        // A column that only steps (iOS) keeps the text style.
        XCTAssertEqual(ScaledFont.caption.font(in: ColumnText(base: .large)), Font.caption)

        XCTAssertEqual(ScaledFont.points(.body, at: .xxxLarge), 23)
        XCTAssertEqual(ScaledFont.points(.caption, at: .xLarge), 14)
        XCTAssertEqual(ScaledFont.points(.title2, at: .large), 22)
        XCTAssertNil(ScaledFont.points(.body, at: .accessibility1))
        let doubled = ColumnText(base: .large, scale: 2)
        XCTAssertEqual(ScaledFont.headline.font(in: doubled), Font.system(size: 34, weight: .semibold, design: .default))
        XCTAssertEqual(ScaledFont.caption.monospaced().font(in: doubled), Font.system(size: 24, weight: .regular, design: .monospaced))
        XCTAssertEqual(ScaledFont.system(.body, design: .rounded, weight: .bold).font(in: doubled), Font.system(size: 34, weight: .bold, design: .rounded))
        XCTAssertEqual(ScaledFont.footnote.monospacedDigit().font(in: doubled), Font.system(size: 26, weight: .regular, design: .default).monospacedDigit())
        // Every text style has iOS's seven standard sizes.
        for (style, points) in ScaledFont.standardPoints {
            XCTAssertEqual(points.count, ChatTypography.standardDynamicTypeSizes.count, "\(style)")
        }
    }

    func testWideColumnStepsScaleTranscriptFonts() {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let base = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        // Two steps from the default size: body text grows as 17 pt to 21.
        let stepped = ChatTextAppearance(size: .default).widened(steps: 2, in: ColumnText(base: .large))
        XCTAssertEqual(stepped.widthScale, 21.0 / 17, accuracy: 0.0001)
        // By point size, not by resolving at the larger Dynamic Type size,
        // which an iPad app on a Mac ignores (#1393 did nothing there).
        XCTAssertEqual(ChatTypography.font(for: .body, appearance: stepped, compatibleWith: traits).pointSize, base.pointSize * 21 / 17, accuracy: 0.001)
        let heading = UIFont.preferredFont(forTextStyle: .title2, compatibleWith: traits).pointSize
        XCTAssertEqual(ChatTypography.font(for: .heading(level: 1), appearance: stepped, compatibleWith: traits).pointSize, heading * 21 / 17, accuracy: 0.001)
        // A view whose environment the column already stepped up resolves
        // at the system's size and isn't stepped twice.
        XCTAssertEqual(
            ChatTypography.font(for: .body, appearance: stepped, environmentCategory: .extraExtraLarge).pointSize,
            base.pointSize * 21 / 17,
            accuracy: 0.001
        )
        // The user's chat text size still multiplies.
        let larger = ChatTextAppearance(size: .larger).widened(steps: 2, in: ColumnText(base: .large))
        XCTAssertEqual(
            ChatTypography.font(for: .body, appearance: larger, compatibleWith: traits).pointSize,
            base.pointSize * 21 / 17 * ChatTextSize.larger.scale,
            accuracy: 0.001
        )
        // The column and its transcript step through the same sizes, and
        // body text's sizes are iOS's.
        XCTAssertEqual(ChatTypography.standardDynamicTypeSizes, ChatTypography.standardCategories.map { DynamicTypeSize($0) })
        XCTAssertEqual(
            ChatTypography.standardBodySizes,
            ChatTypography.standardCategories.map { UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: $0)).pointSize }
        )
        // Steps stop at the largest standard size; accessibility sizes stay.
        XCTAssertEqual(ChatTypography.widthScale(steps: 3, from: .xxLarge), 23.0 / 21, accuracy: 0.0001)
        XCTAssertEqual(ChatTypography.widthScale(steps: 2, from: .xxxLarge), 1)
        XCTAssertEqual(ChatTypography.widthScale(steps: 2, from: .accessibility2), 1)
        XCTAssertEqual(ReadableWidth.chatTextGrowth, [19.0 / 17, 21.0 / 17, 23.0 / 17])
        XCTAssertEqual(ChatTextAppearance(size: .default).widened(steps: 2, in: ColumnText(base: .accessibility2)), ChatTextAppearance(size: .default))
        XCTAssertEqual(ChatTypography.lowered(.extraExtraLarge, by: 2), .large)
        XCTAssertEqual(ChatTypography.lowered(.accessibilityMedium, by: 2), .accessibilityMedium)
        // In-column cards' UIKit text: nothing added where the system sizes
        // text as iOS does, or outside a stepped column; where it draws
        // every size alike (a Mac), the growth iOS would give from the
        // column's base, the transcript's widthScale, never a shrink.
        let mac = [CGFloat](repeating: 17, count: 7)
        XCTAssertEqual(ChatTypography.missingGrowth(at: .extraExtraExtraLarge, from: .large), 1)
        XCTAssertEqual(ChatTypography.missingGrowth(at: .extraExtraExtraLarge, from: nil, drawn: mac), 1)
        XCTAssertEqual(ChatTypography.missingGrowth(at: .small, from: .small, drawn: mac), 1)
        XCTAssertEqual(ChatTypography.missingGrowth(at: .accessibilityLarge, from: .large, drawn: mac), 1)
        // There, transcript and cards both land on iOS's size for the
        // stepped size, whatever the base: the transcript resolves at the
        // system's 17 pt and grows by widthScale, the cards resolve at the
        // stepped size (17 pt too) and grow by missingGrowth.
        for (base, steps, expected) in [(DynamicTypeSize.large, 3, CGFloat(23)), (.xxLarge, 1, 23), (.medium, 1, 17), (.xLarge, 1, 21)] {
            let stepped = ChatTypography.standardCategories[ChatTypography.standardDynamicTypeSizes.firstIndex(of: base)! + steps]
            XCTAssertEqual(17 * ChatTypography.widthScale(steps: steps, from: base, drawn: mac), expected, accuracy: 0.001, "\(base) + \(steps)")
            XCTAssertEqual(17 * ChatTypography.missingGrowth(at: stepped, from: base, drawn: mac), expected, accuracy: 0.001, "\(base) + \(steps)")
        }
        XCTAssertEqual(
            UIFont.preferredFont(forTextStyle: .subheadline, in: .extraExtraExtraLarge, from: ColumnText(base: .large)).pointSize,
            UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .extraExtraExtraLarge)).pointSize,
            accuracy: 0.001
        )
        // Caches tell the steps apart; no steps keeps today's keys.
        XCTAssertEqual(ChatTextAppearance(size: .default).cacheIdentity, ChatTextSize.default.cacheIdentity)
        XCTAssertNotEqual(stepped.cacheIdentity, ChatTextAppearance(size: .default).cacheIdentity)
        XCTAssertNotEqual(stepped.cacheIdentity, ChatTextAppearance(size: .default).widened(steps: 2, in: ColumnText(base: .xLarge)).cacheIdentity)
        XCTAssertEqual(ChatTypography.dimension(10, appearance: stepped), 10 * 21 / 17, accuracy: 0.001)
    }

    /// Profiles tapped while a switch runs: the last tap goes once it ends,
    /// and a tap on where it landed (or no tap) starts nothing.
    func testV2ProfileTappedDuringASwitchGoesOnceItEnds() {
        let dashboard = UUID()
        var pick = V2QueuedProfilePick()
        XCTAssertNil(pick.take(landedOn: "work", dashboardID: dashboard), "No tap, no further switch.")

        pick.tap("home", dashboardID: dashboard)
        pick.tap("lab", dashboardID: dashboard)
        XCTAssertEqual(pick.take(landedOn: "work", dashboardID: dashboard), "lab", "The last tap wins.")
        XCTAssertNil(pick.take(landedOn: "lab", dashboardID: dashboard), "Taken once.")

        pick.tap("work", dashboardID: dashboard)
        XCTAssertNil(pick.take(landedOn: "work", dashboardID: dashboard), "A tap on where the switch lands starts nothing.")

        pick.tap("lab", dashboardID: dashboard)
        XCTAssertNil(pick.take(landedOn: "work", dashboardID: UUID()), "A tap on another dashboard is dropped.")
        XCTAssertNil(pick.take(landedOn: "work", dashboardID: dashboard), "Dropped, not kept for later.")

        pick.tap("lab", dashboardID: dashboard, leavesAll: true)
        XCTAssertTrue(pick.leavesAll, "A pick from under All keeps that until it goes.")
        pick.tap("home", dashboardID: dashboard)
        XCTAssertFalse(pick.leavesAll, "A newer tap made with All already off replaces it.")
        pick.tap("lab", dashboardID: dashboard, leavesAll: true)
        XCTAssertEqual(pick.take(landedOn: "work", dashboardID: dashboard), "lab")
        XCTAssertFalse(pick.leavesAll, "Taking the pick clears it.")
    }
}
