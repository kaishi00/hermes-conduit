//
//  AppStoreScreenshotTests.swift
//  ConduitScreenshots
//
//  Walks the app against the demo dashboard that
//  scripts/app-store/start-demo-hermes.sh starts, and keeps a named
//  screenshot of each App Store screen as a test attachment
//  (.github/workflows/app-store-screenshots.yml exports them). Skipped
//  unless CONDUIT_DEMO_URL is set (xcodebuild passes TEST_RUNNER_CONDUIT_DEMO_URL),
//  so it never runs against nothing.
//

import XCTest

final class AppStoreScreenshotTests: XCTestCase {
    private var app: XCUIApplication!

    private var demoURL: String? { ProcessInfo.processInfo.environment["CONDUIT_DEMO_URL"] }
    private var demoUser: String { ProcessInfo.processInfo.environment["CONDUIT_DEMO_USER"] ?? "demo" }
    private var demoPassword: String { ProcessInfo.processInfo.environment["CONDUIT_DEMO_PASSWORD"] ?? "" }

    override func setUpWithError() throws {
        continueAfterFailure = true
        guard demoURL != nil else { throw XCTSkip("CONDUIT_DEMO_URL is not set") }
        if name.contains("testRecordPreview"), ProcessInfo.processInfo.environment["CONDUIT_RECORD_PREVIEW"] != "1" {
            throw XCTSkip("Only the preview recording runs this")
        }
        app = XCUIApplication()
        app.launchEnvironment["TZ"] = Self.timeZoneNearStatusBarTime()
        // No tips over the screens (BotsHomeGesturesTip).
        app.launchEnvironment["CONDUIT_HIDE_TIPS"] = "1"
        // A still backdrop, so XCUITest's settle wait doesn't hang on its
        // drift and every shot shows the glows in the same place.
        app.launchEnvironment["CONDUIT_STILL_BACKDROP"] = "1"
        // Passwords AutoFill off the sign-in fields, as in the UI tests
        // (`DashboardCredentialAutoFill`): typing the password with it on
        // could leave the app never settling. The sign-in isn't a shot.
        app.launchEnvironment["CONDUIT_NO_PASSWORD_AUTOFILL"] = "1"
        app.launch()
    }

    /// The status bar reads 9:41, so run the app in the zone where the demo
    /// chats, seeded minutes ago, were sent a little before that: 9 a.m.
    /// local, or 8 a.m. late in the hour so no time reads after 9:41.
    static func timeZoneNearStatusBarTime(now: Date = Date()) -> String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let parts = utc.dateComponents([.hour, .minute], from: now)
        var offset = ((parts.minute ?? 0) <= 41 ? 9 : 8) - (parts.hour ?? 0)
        if offset > 14 { offset -= 24 }
        if offset < -12 { offset += 24 }
        // POSIX zone names flip the sign: Etc/GMT-5 is five hours ahead.
        return offset == 0 ? "Etc/GMT" : String(format: "Etc/GMT%+d", -offset)
    }

    func testCaptureAppStoreScreens() throws {
        signInIfNeeded()
        openSessions()
        dismissFinishSetupCard()
        // The list fills from the dashboard; wait for the newest chat.
        if !app.staticTexts["Weekend trip to Big Sur"].waitForExistence(timeout: 30) {
            XCTFail("The seeded chats never showed in the Chats list")
        }
        settle()
        snap("01-chats")

        if openChat("Q3 spending summary", waitingFor: "Dining out") { snap("02-chat-steps") }
        backToTabs()

        if openChat("Weekend trip to Big Sur", waitingFor: "Sierra Mar") { snap("03-chat-trip") }
        backToTabs()

        if openChat("Fix the flaky upload test", waitingFor: "50 runs") { snap("04-chat-code") }
        backToTabs()

        for (number, tab) in [(5, "Tasks"), (7, "Bots"), (8, "Settings")] {
            let button = app.buttons[tab]
            guard button.waitForExistence(timeout: 5) else {
                XCTFail("No \(tab) tab, so no \(tab) screenshot")
                continue
            }
            button.tap()
            if tab == "Tasks" { showBoardWork() }
            settle(3)
            snap(String(format: "%02d-%@", number, tab.lowercased()))
            if tab == "Tasks" {
                // The scheduled jobs share the tab with the board.
                let scheduled = app.buttons["Scheduled"]
                if scheduled.waitForExistence(timeout: 5) {
                    scheduled.tap()
                    if !app.staticTexts["Morning briefing"].waitForExistence(timeout: 10) {
                        XCTFail("The seeded scheduled jobs never showed")
                    }
                    settle(2)
                    snap("06-scheduled")
                    app.buttons["Board"].tap()
                } else {
                    XCTFail("No Scheduled button on the Tasks tab, so no scheduled screenshot")
                }
            }
            if tab == "Settings" {
                // Skills, tools, MCP servers and plugins, for the website's tour.
                // By identifier: the row's name follows the language and the map.
                let capabilities = app.buttons["settings.skills-tools"]
                if capabilities.waitForExistence(timeout: 5) {
                    capabilities.tap()
                    // The skills load from the dashboard; wait them out.
                    if !app.textFields["capabilities.search"].waitForExistence(timeout: 10) {
                        XCTFail("The Skills & tools screen never opened")
                    }
                    let loading = app.descendants(matching: .any)["capabilities.loading"]
                    if !loading.waitForNonExistence(timeout: 30) {
                        XCTFail("Skills & tools never finished loading")
                    }
                    settle(3)
                    snap("11-capabilities")
                    let back = app.navigationBars.buttons.firstMatch
                    if back.exists { back.tap() }
                    settle(1)
                } else {
                    XCTFail("No Skills & tools row in Settings, so no capabilities screenshot")
                }
            }
        }
        app.buttons["Sessions"].tap()

        // Live voice: the real call screen over a scripted conversation
        // (Conduit/Services/ScreenshotCallFixture.swift); the sign-in is saved.
        for (number, state) in [(9, "speaking"), (10, "listening")] {
            app.terminate()
            app.launchArguments = ["-conduitScreenshotCall", state]
            app.launch()
            settle(5)
            snap(String(format: "%02d-voice-%@", number, state))
        }
    }

    /// Waits for the board, then scrolls it past the empty Triage column:
    /// to Ready on a phone, to Ready and Running on an iPad.
    private func showBoardWork() {
        guard app.staticTexts["Book campsite for Big Sur"].waitForExistence(timeout: 30) else {
            XCTFail("The seeded board never loaded")
            return
        }
        let window = app.windows.firstMatch.frame
        let target = window.width > 700 ? "Compare flights to Tokyo" : "Book campsite for Big Sur"
        let card = app.staticTexts[target]
        let board = app.windows.firstMatch
        for _ in 0..<5 {
            if card.exists, window.contains(card.frame) { return }
            board.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.55))
                .press(forDuration: 0.05, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.55)))
            settle(1)
        }
        if card.exists, window.contains(card.frame) { return }
        XCTFail("Could not scroll the board to \(target)")
    }

    /// The App Preview: the workflow records the screen while this runs.
    /// Starts on the Sessions list, opens a new chat, asks, and lets the
    /// scripted answer stream in.
    /// setUp skips it unless the recording asked for it.
    func testRecordPreview() throws {
        signInIfNeeded()
        openSessions()
        dismissFinishSetupCard()
        guard app.staticTexts["Weekend trip to Big Sur"].waitForExistence(timeout: 30) else {
            XCTFail("The seeded chats never showed, so the preview would start on an empty list")
            return
        }
        settle(2)
        // Wall-clock markers in the test log, so the recording can be cut
        // to the part worth showing (scripts/app-store/cut-preview.sh).
        print("PREVIEW_MARK start \(Date().timeIntervalSince1970)")
        let newChat = app.buttons["New Chat"]
        guard newChat.waitForExistence(timeout: 10) else {
            snap("debug-no-new-chat")
            XCTFail("No New Chat button, so the preview has nothing to record")
            return
        }
        newChat.tap()
        settle(1.5)
        let composer = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        // The composer can miss its first tap while the new chat settles.
        for _ in 0..<3 {
            composer.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break }
        }
        waitForKeyboardFocus(composer)
        composer.typeText("What should we pack?")
        settle(0.5)
        app.buttons["Send message"].tap()
        // The scripted answer streams for about 15 s.
        let done = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'trip notes'")).firstMatch
        if !done.waitForExistence(timeout: 40) {
            XCTFail("The scripted packing answer never arrived")
        }
        settle(3)
        print("PREVIEW_MARK end \(Date().timeIntervalSince1970)")
        snap("10-preview-end")
        // The recording's last frame is the home screen this brings up, so
        // the cut dates the video from here (recordVideo starts late).
        app.terminate()
        print("PREVIEW_MARK stop \(Date().timeIntervalSince1970)")
    }

    /// Opens a seeded chat and waits for its answer. False (and a failed
    /// test) when either is missing, so no other screen is saved under the
    /// chat's name.
    private func openChat(_ title: String, waitingFor text: String) -> Bool {
        let row = app.staticTexts[title]
        guard row.waitForExistence(timeout: 15) else {
            snap("debug-missing-\(title)")
            XCTFail("Seeded chat \(title) is not in the list")
            return false
        }
        row.tap()
        let content = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
        guard content.waitForExistence(timeout: 20) else {
            snap("debug-slow-\(title)")
            XCTFail("\(title) never showed \(text)")
            return false
        }
        settle(3)
        return true
    }

    /// The app opens on Bots; the chats are the Sessions tab.
    private func openSessions() {
        let sessions = app.buttons["Sessions"].firstMatch
        if sessions.waitForExistence(timeout: 10) { sessions.tap() }
    }

    /// Back to the Sessions list. The list and tab bar stay in the hierarchy
    /// under a pushed chat, so the chat's own menu button is the sign a
    /// chat is still showing. Beside the list on an iPad, the chat's Close.
    private func backToTabs() {
        let chatMenu = app.buttons["conversation.menu"]
        let close = app.buttons["conversation.close"]
        if close.exists {
            close.tap()
            _ = chatMenu.waitForNonExistence(timeout: 4)
        }
        for _ in 0..<3 where chatMenu.exists {
            // The V2 conversation's Back: the small round button top left.
            let screen = app.frame
            let back = app.buttons.allElementsBoundByIndex.first { button in
                let f = button.frame
                return f.width > 0 && f.width <= 64 && f.minX < screen.width * 0.15 && f.minY < screen.height * 0.12
            }
            if let back, back.isHittable {
                back.tap()
            } else {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            }
            let deadline = Date().addingTimeInterval(4)
            while chatMenu.exists, Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
        }
        if chatMenu.exists {
            snap("debug-back-failed")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "debug-back-tree"
            tree.lifetime = .keepAlways
            add(tree)
            XCTFail("Could not leave the chat after 3 Back attempts")
        }
        settle()
    }

    // MARK: - Steps

    /// Waits until a field has the keyboard, for a step about to type in it
    /// (as ConduitUITests' `XCUIElement.waitForKeyboardFocus`, which this
    /// target can't see). A simulator's first keyboard after a fresh install
    /// can take several seconds to come up, and typing before it fails with
    /// "Neither element nor any descendant has keyboard focus". Taps again
    /// once, halfway through, if the first tap was lost.
    private func waitForKeyboardFocus(
        _ field: XCUIElement,
        timeout: TimeInterval = 40,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        let retapAt = Date().addingTimeInterval(timeout / 2)
        var tappedAgain = false
        while Date() < deadline {
            if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { return }
            if !tappedAgain, Date() >= retapAt {
                tappedAgain = true
                if field.isHittable { field.tap() }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let name = field.identifier.isEmpty ? field.label : field.identifier
        XCTFail("\(name.isEmpty ? "The field" : name) never got keyboard focus", file: file, line: line)
    }

    private func signInIfNeeded() {
        let serverField = app.textFields["login.server-url"]
        guard serverField.waitForExistence(timeout: 15) else { return }
        serverField.tap()
        waitForKeyboardFocus(serverField)
        serverField.typeText(demoURL ?? "")
        snap("debug-login-address")
        // Return submits the address. Tapping Continue under the keyboard
        // can land on the keyboard toolbar's Done instead.
        serverField.typeText("\n")

        let username = app.textFields["login.username"]
        if !username.waitForExistence(timeout: 30) {
            snap("debug-no-sign-in-step")
            XCTFail("Sign-in step missing. Tree:\n\(app.debugDescription)")
            return
        }
        snap("debug-login-password-step")
        username.tap()
        waitForKeyboardFocus(username)
        if let current = username.value as? String, !current.isEmpty, current != "Username" {
            username.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        username.typeText(demoUser)
        let password = app.secureTextFields["login.password"]
        password.tap()
        waitForKeyboardFocus(password)
        password.typeText(demoPassword + "\n")
        snap("debug-after-sign-in")
        dismissSystemAlerts()
    }

    private func dismissFinishSetupCard() {
        // Chats and Bots each draw the card, and both tabs stay in the
        // hierarchy. Answer the copy that's on screen; if a tap misses,
        // try the next copy rather than a point where no button is.
        let cards = app.buttons.matching(identifier: "finish-setup.not-now")
        if cards.firstMatch.waitForExistence(timeout: 10) {
            snap("debug-finish-setup")
            let screen = app.windows.firstMatch.frame
            var tried = Set<Int>()
            while cards.firstMatch.exists {
                let copies = cards.allElementsBoundByIndex.enumerated().filter {
                    !tried.contains($0.offset) && $0.element.exists && !$0.element.frame.isEmpty
                }
                // A coordinate tap lands on the centre, so only a copy whose
                // centre is in the window can take one.
                let tappable = copies.filter {
                    screen.contains(CGPoint(x: $0.element.frame.midX, y: $0.element.frame.midY))
                }
                guard let pick = copies.first(where: { $0.element.isHittable }) ?? tappable.first else { break }
                tried.insert(pick.offset)
                let notNow = pick.element
                // Beside the empty chat column on an iPad, accessibility's hit
                // test misses the button though a touch lands; tap its point.
                if notNow.isHittable {
                    notNow.tap()
                } else {
                    notNow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                }
                if cards.firstMatch.waitForNonExistence(timeout: 5) { break }
            }
            if cards.firstMatch.exists {
                snap("debug-finish-setup-stayed")
            }
        }
        settle()
    }

    private func dismissSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow", "Don’t Allow", "Not Now", "OK"] {
            let button = springboard.buttons[label]
            if button.waitForExistence(timeout: 2) { button.tap() }
        }
    }

    // MARK: - Capture

    private func settle(_ seconds: TimeInterval = 2) {
        // Screenshots want the screen at rest, not a condition: animations,
        // image loads and the streaming caret all finish within this.
        Thread.sleep(forTimeInterval: seconds)
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
