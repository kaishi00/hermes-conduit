//
//  ShortcutSendTests.swift
//  ConduitTests
//
//  The "Send to Hermes" Shortcuts action: which chat a run goes to, what it
//  hands back, and how long it waits for Hermes's reply. An extension of
//  ScreenQuestionTests (the other Shortcuts action) so the test plan gains
//  no class.
//

import XCTest
@testable import Conduit

/// A scripted Hermes with a clock that moves only when the run sleeps.
private final class FakeHermes {
    var now = Date(timeIntervalSince1970: 1_000_000)
    var connects = true
    var created: [(profile: String, title: String)] = []
    var resumed: [VoiceThreadTarget] = []
    var resumeFails = false
    var submitted: [(runtimeID: String, text: String)] = []
    var submitOutcome: PromptSubmissionOutcome = .accepted
    /// Runtimes Hermes no longer has: a send to one answers "session not found".
    var goneRuntimes: Set<String> = []
    var reopened: [VoiceThreadTarget] = []
    var retriesLanded = 0
    /// One list per poll; the last one repeats.
    var polls: [[LiveSessionStatus]] = []
    var replies: [ShortcutReply?] = []
    var replyReads = 0
    /// iOS ends the run while it waits.
    var cancelsSleep = false
    /// Picked chats asked for, and what each resolves to (nil: gone).
    var picks: [ShortcutPickedChat] = []
    var pickedTarget: VoiceThreadTarget?
    /// The connection drops under the next steps of each kind, once per entry.
    var createErrors: [Error] = []
    var resumeErrors: [Error] = []
    var submitErrors: [Error] = []
    var reconnects = 0
    var reconnectsLand = true
    /// Seconds a reconnect takes on the run's clock.
    var reconnectTakes: Double = 0

    func backend() -> ShortcutSendBackend {
        ShortcutSendBackend(
            connect: { _ in self.connects },
            reconnect: { _ in
                self.reconnects += 1
                self.now = self.now.addingTimeInterval(self.reconnectTakes)
                return self.reconnectsLand
            },
            activeProfile: { "default" },
            pickedChat: { picked in
                self.picks.append(picked)
                guard let target = self.pickedTarget else { throw ShortcutSendError.chatUnavailable }
                return target
            },
            createChat: { profile, title in
                if !self.createErrors.isEmpty { throw self.createErrors.removeFirst() }
                self.created.append((profile, title))
                let id = "run-\(self.created.count)"
                return VoiceThreadTarget(runtimeSessionID: id, storedSessionID: "stored-\(self.created.count)",
                                         title: title, profile: profile)
            },
            resumeChat: { chat in
                if !self.resumeErrors.isEmpty { throw self.resumeErrors.removeFirst() }
                self.resumed.append(chat)
                if self.resumeFails { throw HermesError.invalidResponse }
                return "resumed-\(self.resumed.count)"
            },
            reopenChat: { chat in
                self.reopened.append(chat)
                return "reopened-\(self.reopened.count)"
            },
            submit: { _, runtimeID, text in
                if !self.submitErrors.isEmpty { throw self.submitErrors.removeFirst() }
                if self.goneRuntimes.contains(runtimeID) {
                    throw RpcError(code: 4001, message: "session not found")
                }
                self.submitted.append((runtimeID, text))
                return self.submitOutcome
            },
            liveSessions: { _ in
                let rows = self.polls.first ?? []
                if self.polls.count > 1 { self.polls.removeFirst() }
                return rows
            },
            latestReply: { _ in
                defer { self.replyReads += 1 }
                guard !self.replies.isEmpty else { return nil }
                return self.replies.count > 1 ? self.replies.removeFirst() : self.replies[0]
            },
            retryLanded: { self.retriesLanded += 1 },
            sleep: { seconds in
                if self.cancelsSleep { throw CancellationError() }
                self.now = self.now.addingTimeInterval(seconds)
            },
            now: { self.now }
        )
    }
}

extension ScreenQuestionTests {
    /// A chat list of its own for each test, removed when the test ends.
    private func shortcutChats() -> ShortcutChatStore {
        let defaults = makeScratchDefaults("ShortcutSendTests")
        return ShortcutChatStore(defaults: defaults)
    }

    @MainActor
    private func sender(_ hermes: FakeHermes, _ chats: ShortcutChatStore) -> ShortcutSender {
        ShortcutSender(backend: hermes.backend(), chats: chats)
    }

    private func shortcutRequest(_ text: String, chat: String? = nil, profile: String? = nil, wait: Bool = false) -> ShortcutSendRequest {
        ShortcutSendRequest(text: text, chatName: chat, profile: profile, waitsForAnswer: wait)
    }

    private func liveRow(_ id: String, _ status: String) -> LiveSessionStatus {
        LiveSessionStatus(runtimeSessionId: id, storedSessionId: "", status: status)
    }

    // MARK: - Which chat

    private func pickedChat(_ session: String = "chat-7") -> ShortcutPickedChat {
        ShortcutPickedChat(
            dashboardID: UUID(uuidString: "00000000-0000-0000-0000-000000000007")!,
            reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "work", botName: nil, botLabel: nil,
                                                   sessionID: session, isUnverified: false),
            title: "Trip planning")
    }

    // MARK: - A connection that drops under the run (issue 2473)

    /// Off screen the run often starts on a socket iOS let die during the
    /// suspension: the first request finds it dead, and the run goes on
    /// over the reconnect instead of failing.
    @MainActor
    func testADropUnderTheNewChatWaitsForTheReconnectAndSends() async throws {
        let hermes = FakeHermes()
        hermes.createErrors = [HermesError.connectionClosed]
        let outcome = try await sender(hermes, shortcutChats())
            .send(shortcutRequest("Buy milk", chat: "Groceries"), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(hermes.reconnects, 1)
        XCTAssertEqual(hermes.created.map(\.title), ["Groceries"])
        XCTAssertEqual(hermes.submitted.map(\.text), ["Buy milk"])
    }

    /// A drop while resuming a named chat says nothing about the chat: the
    /// run resumes it once reconnected, and never makes a second one.
    @MainActor
    func testADropResumingANamedChatResumesItAfterTheReconnect() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        chats.save(VoiceThreadTarget(runtimeSessionID: "old", storedSessionID: "stored-log", title: "Log", profile: "default"),
                   named: "Log", profile: "default")
        hermes.resumeErrors = [HermesError.notConnected]
        _ = try await sender(hermes, chats)
            .send(shortcutRequest("Ran 5 km", chat: "Log"), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(hermes.reconnects, 1)
        XCTAssertTrue(hermes.created.isEmpty)
        XCTAssertEqual(hermes.resumed.map(\.storedSessionID), ["stored-log"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["resumed-1"])
    }

    /// A prompt whose send found the socket closed never went: it goes
    /// again once reconnected. One the socket dropped under after it went
    /// may have reached Hermes, so it is never sent twice.
    @MainActor
    func testOnlyAPromptThatNeverWentIsSentAgainAfterADrop() async throws {
        let unsent = FakeHermes()
        unsent.submitErrors = [HermesError.notConnected]
        let outcome = try await sender(unsent, shortcutChats())
            .send(shortcutRequest("Buy milk"), deadline: unsent.now.addingTimeInterval(25))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(unsent.reconnects, 1)
        XCTAssertEqual(unsent.submitted.map(\.text), ["Buy milk"])

        let maybeSent = FakeHermes()
        maybeSent.submitErrors = [HermesError.connectionClosed]
        do {
            _ = try await sender(maybeSent, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: maybeSent.now.addingTimeInterval(25))
            XCTFail("a prompt Hermes may have taken isn't sent again")
        } catch {
            XCTAssertTrue(ShortcutSender.isDrop(error))
        }
        XCTAssertEqual(maybeSent.reconnects, 0)
        XCTAssertTrue(maybeSent.submitted.isEmpty)
    }

    /// A reconnect that doesn't land says Conduit couldn't reach Hermes, and
    /// a connection that keeps dropping is given up on after two tries.
    @MainActor
    func testARunGivesUpWhenTheReconnectFailsOrKeepsDropping() async throws {
        let unreachable = FakeHermes()
        unreachable.createErrors = [HermesError.connectionClosed]
        unreachable.reconnectsLand = false
        do {
            _ = try await sender(unreachable, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: unreachable.now.addingTimeInterval(25))
            XCTFail("nothing reconnected")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .notConnected)
        }

        let flapping = FakeHermes()
        flapping.createErrors = Array(repeating: HermesError.connectionClosed, count: ShortcutSender.maximumReconnects + 1)
        do {
            _ = try await sender(flapping, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: flapping.now.addingTimeInterval(25))
            XCTFail("it kept dropping")
        } catch {
            XCTAssertTrue(ShortcutSender.isDrop(error))
        }
        XCTAssertEqual(flapping.reconnects, ShortcutSender.maximumReconnects)
        XCTAssertTrue(flapping.submitted.isEmpty)
    }

    /// A reconnect that used up the run sends nothing after it.
    @MainActor
    func testAReconnectThatUsesUpTheRunSendsNothing() async throws {
        let hermes = FakeHermes()
        hermes.submitErrors = [HermesError.notConnected]
        hermes.reconnectTakes = 30
        do {
            _ = try await sender(hermes, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: hermes.now.addingTimeInterval(25))
            XCTFail("the run was out of time")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .outOfTime)
        }
        XCTAssertTrue(hermes.submitted.isEmpty)

        // Out of time when the drop is found: the same words, nothing waited for.
        let late = FakeHermes()
        late.createErrors = [HermesError.connectionClosed]
        do {
            _ = try await sender(late, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: late.now)
            XCTFail("the run was out of time")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .outOfTime)
        }
        XCTAssertEqual(late.reconnects, 0)
    }

    /// The two reconnects are the run's, not each step's.
    @MainActor
    func testTheReconnectsAreSharedAcrossTheRunsSteps() async throws {
        let hermes = FakeHermes()
        hermes.createErrors = [HermesError.connectionClosed, HermesError.connectionClosed]
        hermes.submitErrors = [HermesError.notConnected]
        do {
            _ = try await sender(hermes, shortcutChats())
                .send(shortcutRequest("Buy milk"), deadline: hermes.now.addingTimeInterval(25))
            XCTFail("the run had no reconnects left")
        } catch {
            XCTAssertTrue(ShortcutSender.isDrop(error))
        }
        XCTAssertEqual(hermes.reconnects, ShortcutSender.maximumReconnects)
        XCTAssertTrue(hermes.submitted.isEmpty)
    }

    @MainActor
    func testAPickedChatIsResumedAndWinsOverAChatName() async throws {
        let hermes = FakeHermes()
        hermes.pickedTarget = VoiceThreadTarget(runtimeSessionID: "chat-7", storedSessionID: "chat-7",
                                                title: "Trip planning", profile: "work")
        let chats = shortcutChats()
        var request = shortcutRequest("Book the train", chat: "Log")
        request.chat = pickedChat()
        let outcome = try await sender(hermes, chats).send(request, deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(hermes.picks, [pickedChat()])
        XCTAssertEqual(hermes.resumed.map(\.storedSessionID), ["chat-7"])
        XCTAssertEqual(hermes.resumed.map(\.profile), ["work"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["resumed-1"])
        XCTAssertTrue(hermes.created.isEmpty)
        // The name wasn't kept for a later run.
        XCTAssertNil(chats.chat(named: "Log", profile: "default"))
    }

    @MainActor
    func testAPickedChatHermesNoLongerHasSendsNothingAndMakesNoChat() async throws {
        let hermes = FakeHermes()
        hermes.pickedTarget = VoiceThreadTarget(runtimeSessionID: "chat-7", storedSessionID: "chat-7",
                                                title: "Trip planning", profile: "work")
        hermes.resumeFails = true
        var request = shortcutRequest("Book the train")
        request.chat = pickedChat()
        do {
            _ = try await sender(hermes, shortcutChats()).send(request, deadline: hermes.now.addingTimeInterval(25))
            XCTFail("A gone chat must fail the run")
        } catch let error as ShortcutSendError {
            XCTAssertEqual(error, .chatUnavailable)
        }
        hermes.pickedTarget = nil
        hermes.resumeFails = false
        do {
            _ = try await sender(hermes, shortcutChats()).send(request, deadline: hermes.now.addingTimeInterval(25))
            XCTFail("A pick that can't be found must fail the run")
        } catch let error as ShortcutSendError {
            XCTAssertEqual(error, .chatUnavailable)
        }
        XCTAssertTrue(hermes.submitted.isEmpty)
        XCTAssertTrue(hermes.created.isEmpty)
    }

    @MainActor
    func testEachRunWithoutAChatNameStartsANewChatTitledFromTheText() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        let first = try await sender(hermes, chats).send(shortcutRequest("  Weather: rain at 4\nmore  "), deadline: deadline)
        _ = try await sender(hermes, chats).send(shortcutRequest("Second"), deadline: deadline)

        XCTAssertEqual(first, .sent)
        XCTAssertEqual(hermes.created.map(\.title), ["Shortcut: Weather: rain at 4", "Shortcut: Second"])
        XCTAssertEqual(hermes.created.map(\.profile), ["default", "default"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["run-1", "run-2"])
        XCTAssertEqual(hermes.submitted.first?.text, "Weather: rain at 4\nmore")
        XCTAssertTrue(hermes.resumed.isEmpty)
    }

    @MainActor
    func testANamedChatIsReusedPerProfileWhateverTheCase() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Morning notes"), deadline: deadline)
        _ = try await sender(hermes, chats).send(shortcutRequest("two", chat: " morning NOTES "), deadline: deadline)
        _ = try await sender(hermes, chats).send(shortcutRequest("three", chat: "Morning notes", profile: "work"), deadline: deadline)

        XCTAssertEqual(hermes.created.map(\.title), ["Morning notes", "Morning notes"])
        XCTAssertEqual(hermes.created.map(\.profile), ["default", "work"])
        XCTAssertEqual(hermes.resumed.map(\.storedSessionID), ["stored-1"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["run-1", "resumed-1", "run-2"])
    }

    @MainActor
    func testANamedChatThatCannotBeResumedIsReplacedByANewOne() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Log"), deadline: deadline)
        hermes.resumeFails = true
        _ = try await sender(hermes, chats).send(shortcutRequest("two", chat: "Log"), deadline: deadline)
        hermes.resumeFails = false
        _ = try await sender(hermes, chats).send(shortcutRequest("three", chat: "Log"), deadline: deadline)

        XCTAssertEqual(hermes.created.count, 2)
        XCTAssertEqual(hermes.resumed.map(\.storedSessionID), ["stored-1", "stored-2"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["run-1", "run-2", "resumed-2"])
    }

    @MainActor
    func testARuntimeHermesNoLongerHasIsReopenedAndTheTextSentOnce() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Drop box"), deadline: deadline)
        // A cold launch: the chat's runtime is the one from before.
        hermes.goneRuntimes = ["resumed-1"]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("two", chat: "Drop box"), deadline: deadline)
        _ = try await sender(hermes, chats).send(shortcutRequest("three", chat: "Drop box"), deadline: deadline)

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(hermes.created.count, 1)
        XCTAssertEqual(hermes.reopened.map(\.storedSessionID), ["stored-1"])
        XCTAssertEqual(hermes.submitted.map(\.text), ["one", "two", "three"])
        XCTAssertEqual(hermes.submitted.map(\.runtimeID), ["run-1", "reopened-1", "resumed-2"])
        XCTAssertEqual(hermes.retriesLanded, 1, "only the retried send clears a failed try")
        XCTAssertEqual(chats.chat(named: "Drop box", profile: "default")?.storedSessionID, "stored-1")
    }

    @MainActor
    func testARunEndedWhileTheChatReopensSendsNothing() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Drop box"), deadline: deadline)
        hermes.goneRuntimes = ["resumed-1"]
        var backend = hermes.backend()
        backend.reopenChat = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return "reopened-1"
        }
        do {
            _ = try await ShortcutSender(backend: backend, chats: chats)
                .send(shortcutRequest("two", chat: "Drop box"), deadline: deadline)
            XCTFail("the run should end")
        } catch is CancellationError {}
        XCTAssertEqual(hermes.submitted.map(\.text), ["one"])
    }

    /// A reopen that fails, or a reopened runtime that's gone too, ends the
    /// run with Conduit's own words, never Hermes's raw "session not found"
    /// for Siri to read out (#1056). Nothing was sent either way.
    @MainActor
    func testAChatThatCannotBeReopenedSaysNothingWasSent() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Drop box"), deadline: deadline)
        hermes.goneRuntimes = ["resumed-1"]
        var backend = hermes.backend()
        backend.reopenChat = { _ in throw RpcError(code: 4001, message: "session not found") }
        do {
            _ = try await ShortcutSender(backend: backend, chats: chats)
                .send(shortcutRequest("two", chat: "Drop box"), deadline: deadline)
            XCTFail("the run should fail")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .reopenFailed)
        }

        hermes.goneRuntimes = ["resumed-2", "reopened-1"]
        do {
            _ = try await sender(hermes, chats).send(shortcutRequest("three", chat: "Drop box"), deadline: deadline)
            XCTFail("the run should fail")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .reopenFailed)
        }
        XCTAssertEqual(hermes.submitted.map(\.text), ["one"])
        XCTAssertEqual(hermes.retriesLanded, 0)
    }

    @MainActor
    func testOtherSendFailuresAreNotRetried() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        var failing = hermes.backend()
        failing.submit = { _, _, _ in throw HermesError.invalidResponse }
        do {
            _ = try await ShortcutSender(backend: failing, chats: chats)
                .send(shortcutRequest("one", chat: "Drop box"), deadline: hermes.now.addingTimeInterval(25))
            XCTFail("the send should fail")
        } catch {}
        XCTAssertTrue(hermes.reopened.isEmpty)
    }

    @MainActor
    func testTheChatListKeepsOnlyTheMostRecentChats() {
        let store = shortcutChats()
        for index in 0...ShortcutChatStore.maximumChats {
            store.save(VoiceThreadTarget(runtimeSessionID: "r\(index)", title: "c\(index)", profile: "default"),
                       named: "c\(index)", profile: "default", at: Date(timeIntervalSince1970: Double(index)))
        }
        XCTAssertNil(store.chat(named: "c0", profile: "default"))
        XCTAssertEqual(store.chat(named: "c1", profile: "default")?.runtimeSessionID, "r1")
        store.forget(named: "c1", profile: "default")
        XCTAssertNil(store.chat(named: "c1", profile: "default"))
    }

    // MARK: - What comes back

    @MainActor
    func testWaitingReturnsTheReplyOnceTheTurnEnds() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.polls = [[liveRow("run-1", "working")], [liveRow("run-1", "working")], [liveRow("run-1", "idle")]]
        hermes.replies = [ShortcutReply(text: "It will rain at 4.")]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Weather?", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .answered("It will rain at 4."))
        XCTAssertEqual(outcome.text, "It will rain at 4.")
    }

    @MainActor
    func testAnIdleRowRightAfterTheSendIsNotTakenAsTheEnd() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.polls = [[liveRow("run-1", "idle")], [liveRow("run-1", "idle")], [liveRow("run-1", "working")], [liveRow("run-1", "idle")]]
        hermes.replies = [nil, nil, ShortcutReply(text: "Done.")]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Go", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .answered("Done."))
        XCTAssertEqual(hermes.replyReads, 3, "Each early idle poll only looked for a reply")
    }

    @MainActor
    func testAReusedChatsOldReplyIsNotTakenAsTheAnswer() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("one", chat: "Log"), deadline: deadline)
        hermes.polls = [[liveRow("resumed-1", "working")], [liveRow("resumed-1", "idle")]]
        hermes.replies = [ShortcutReply(text: "Old reply.", rowID: 7)]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("two", chat: "Log", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .stillWorking)
    }

    @MainActor
    func testANewReplyWordedLikeTheOldOneIsStillTheAnswer() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        _ = try await sender(hermes, chats).send(shortcutRequest("Lights off", chat: "Home"), deadline: deadline)
        hermes.polls = [[liveRow("resumed-1", "working")], [liveRow("resumed-1", "idle")]]
        // Read before sending, then the new turn's reply: a row of its own.
        hermes.replies = [ShortcutReply(text: "Done.", rowID: 7), ShortcutReply(text: "Done.", rowID: 9)]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Lights off", chat: "Home", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .answered("Done."))
    }

    /// Read from the saved history before sending and from the open chat
    /// after: the ids can't be compared, but the new reply answers what
    /// this run sent (#996).
    @MainActor
    func testASameWordedReplyInTheOpenChatAfterASavedOneIsTheAnswer() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        _ = try await sender(hermes, chats).send(shortcutRequest("Lights off", chat: "Home"), deadline: hermes.now.addingTimeInterval(25))
        hermes.polls = [[liveRow("resumed-1", "working")], [liveRow("resumed-1", "idle")]]
        hermes.replies = [
            ShortcutReply(text: "Done.", rowID: 7, prompt: "Lights on"),
            ShortcutReply(text: "Done.", openChatID: "live", prompt: "Lights off"),
        ]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Lights off", chat: "Home", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .answered("Done."))
    }

    func testARepliesPromptTellsTurnsApartAcrossReads() {
        let saved = ShortcutReply(text: "Done.", rowID: 7, prompt: "Lights on")
        XCTAssertFalse(ShortcutReply(text: "Done.", openChatID: "live", prompt: "Lights off").mayBe(saved, sent: "Lights off"),
                       "the open chat's reply to this run, after a saved reply to another message")
        XCTAssertFalse(ShortcutReply(text: "Done.", rowID: 9, prompt: "Lights off")
            .mayBe(ShortcutReply(text: "Done.", openChatID: "a", prompt: "Lights on"), sent: "Lights off"),
                       "saved since, after an open chat's reply to another message")
        // The same reply read again answers the same message: still the old one.
        XCTAssertTrue(ShortcutReply(text: "Done.", openChatID: "live", prompt: "Lights on").mayBe(saved, sent: "Lights off"))
        // The same message sent twice: only the wording is left to go by.
        XCTAssertTrue(ShortcutReply(text: "Done.", openChatID: "live", prompt: "Lights off")
            .mayBe(ShortcutReply(text: "Done.", rowID: 7, prompt: "Lights off"), sent: "Lights off"))
        // The earlier read didn't reach its message: the same.
        XCTAssertTrue(ShortcutReply(text: "Done.", openChatID: "live", prompt: "Lights off")
            .mayBe(ShortcutReply(text: "Done.", rowID: 7), sent: "Lights off"))
    }

    func testARepliesIdentityDecidesBeforeItsWording() {
        let saved = ShortcutReply(text: "Done.", rowID: 7)
        XCTAssertTrue(ShortcutReply(text: "Done.", rowID: 7).mayBe(saved))
        XCTAssertFalse(ShortcutReply(text: "Done.", rowID: 9).mayBe(saved), "a newer row")
        XCTAssertFalse(ShortcutReply(text: "Done.", openChatID: "live").mayBe(ShortcutReply(text: "Done.", rowID: 7, openChatID: "7")),
                       "streaming in the open chat after a saved reply")
        XCTAssertFalse(ShortcutReply(text: "Done.", openChatID: "b").mayBe(ShortcutReply(text: "Done.", openChatID: "a")))
        XCTAssertTrue(ShortcutReply(text: "Done.", openChatID: "a").mayBe(ShortcutReply(text: "Done.", openChatID: "a")))
        // The streamed reply was saved since: only its text can say.
        XCTAssertTrue(ShortcutReply(text: "Done.", rowID: 7, openChatID: "7").mayBe(ShortcutReply(text: "Done.", openChatID: "live")))
        XCTAssertFalse(ShortcutReply(text: "On it.", rowID: 7).mayBe(ShortcutReply(text: "Done.")))
        XCTAssertTrue(ShortcutReply(text: "Done.").mayBe(ShortcutReply(text: "Done.")))
    }

    @MainActor
    func testAQuestionFromHermesSaysTheChatNeedsAnAnswer() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.polls = [[liveRow("run-1", "working")], [liveRow("run-1", "waiting")]]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Book it", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(outcome, .needsInput)
    }

    @MainActor
    func testALongTurnRunsOutOfTimeAndSaysWhereTheAnswerWillBe() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let start = hermes.now
        hermes.polls = [[liveRow("run-1", "working")]]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Research", wait: true), deadline: start.addingTimeInterval(25))

        XCTAssertEqual(outcome, .stillWorking)
        XCTAssertLessThanOrEqual(hermes.now.timeIntervalSince(start), 25)
        XCTAssertEqual(hermes.replyReads, 1, "Only the last look when time is up")
    }

    @MainActor
    func testABusyNamedChatQueuesWithoutWaiting() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.submitOutcome = .queued
        let queued = try await sender(hermes, chats).send(shortcutRequest("Later", wait: true), deadline: hermes.now.addingTimeInterval(25))
        hermes.submitOutcome = .steered
        let joined = try await sender(hermes, chats).send(shortcutRequest("Also", wait: true), deadline: hermes.now.addingTimeInterval(25))

        XCTAssertEqual(queued, .queued)
        XCTAssertEqual(joined, .joinedRunningReply)
        XCTAssertEqual(hermes.replyReads, 0)
    }

    @MainActor
    func testEmptyTextAndNoConnectionFailWithoutSending() async {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        let deadline = hermes.now.addingTimeInterval(25)
        do {
            _ = try await sender(hermes, chats).send(shortcutRequest(" \n "), deadline: deadline)
            XCTFail("empty text was sent")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .empty)
        }
        hermes.connects = false
        do {
            _ = try await sender(hermes, chats).send(shortcutRequest("Hello"), deadline: deadline)
            XCTFail("sent without a connection")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .notConnected)
        }
        XCTAssertTrue(hermes.submitted.isEmpty)
        XCTAssertTrue(hermes.created.isEmpty)
    }

    @MainActor
    func testACancelledRunEndsAsCancelledNotAsSent() async {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.cancelsSleep = true
        do {
            _ = try await sender(hermes, chats).send(shortcutRequest("Wait", wait: true), deadline: hermes.now.addingTimeInterval(25))
            XCTFail("a cancelled run reported an outcome")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testATurnThatEndsBetweenPollsStillAnswers() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        // Never seen running: idle, idle, then the reply is there.
        hermes.polls = [[liveRow("run-1", "idle")]]
        hermes.replies = [nil, nil, ShortcutReply(text: "Quick answer.")]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Hi", wait: true), deadline: hermes.now.addingTimeInterval(25))
        XCTAssertEqual(outcome, .answered("Quick answer."))
    }

    @MainActor
    func testAReplyThatLandsAsTimeRunsOutStillAnswers() async throws {
        let hermes = FakeHermes()
        let chats = shortcutChats()
        hermes.polls = [[liveRow("run-1", "working")]]
        hermes.replies = [ShortcutReply(text: "Made it.")]
        let outcome = try await sender(hermes, chats).send(shortcutRequest("Long", wait: true), deadline: hermes.now.addingTimeInterval(25))
        XCTAssertEqual(outcome, .answered("Made it."))
        XCTAssertEqual(hermes.replyReads, 1, "Read once, at the end")
    }

    @MainActor
    func testSiriSpeaksAShortenedLongAnswer() {
        XCTAssertEqual(SendToHermesIntent.spoken("Short."), "Short.")
        XCTAssertEqual(SendToHermesIntent.spoken(String(repeating: "a", count: 700)).count, 600)
    }

    @MainActor
    func testALongFirstLineIsShortenedInTheTitle() {
        let title = ShortcutSender.title(for: String(repeating: "a", count: 100))
        XCTAssertEqual(title, "Shortcut: " + String(repeating: "a", count: 59) + "…")
    }

    // MARK: - A picked Bot Chat

    /// A picked Bot Chat opens the bot's chat now, as its Bots row would; a
    /// bot not in the list yet is looked up before it's called gone, and a
    /// hidden or missing bot, an unconfirmed lookup or another dashboard
    /// sends nothing.
    @MainActor
    func testAPickedBotChatOpensTheBotsChatNowAndNeverAnotherOne() async throws {
        let defaults = makeScratchDefaults("ShortcutSendBotPickTests")
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://one.example")
        func bot(_ name: String, hidden: Bool = false, canonical: String? = nil) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden, appearanceColor: nil,
                       canonicalSession: canonical.map { BotCanonicalSession(id: $0, resolvedID: nil, lastActive: nil, preview: nil) },
                       lastActive: nil)
        }
        var roster: [BotProfile] = []
        var rosterReads = 0
        let lookups: [String: [BotChatLookupRow]] = [
            "atlas": [BotChatLookupRow(id: "atlas-durable", resolvedID: "atlas-tip", title: BotMode.canonicalChatTitle)],
        ]
        var operations = ChatResumeLifecycleOperations()
        operations.botRoster = { _ in
            rosterReads += 1
            return BotRosterSnapshot(bots: roster, supportsBotProtocol: true)
        }
        operations.findBotChat = { _, profile in lookups[profile] ?? [] }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        let backend = appState.makeShortcutSendBackend()
        func pick(_ name: String, on dashboardID: UUID = dashboard.id) -> ShortcutPickedChat {
            ShortcutPickedChat(dashboardID: dashboardID,
                               reference: WidgetConversationReference(kind: .bot, scopeProfile: name, botName: name, botLabel: name,
                                                                      sessionID: "picked-then", isUnverified: false),
                               title: name)
        }
        func refusal(_ chat: ShortcutPickedChat) async -> ShortcutSendError? {
            do {
                _ = try await backend.pickedChat(chat)
                return nil
            } catch {
                return error as? ShortcutSendError
            }
        }

        // Another dashboard: nothing is looked up.
        let away = await refusal(pick("atlas", on: UUID()))
        XCTAssertEqual(away, .chatOnAnotherDashboard)
        XCTAssertEqual(rosterReads, 0)

        // Not in the list yet: the list is asked for before the run gives up.
        roster = [bot("atlas")]
        let opened = try await backend.pickedChat(pick("atlas"))
        XCTAssertEqual(rosterReads, 1)
        XCTAssertEqual(opened.runtimeSessionID, "atlas-tip", "the chat's tip now, not the one picked")
        XCTAssertEqual(opened.profile, "atlas")

        // Hidden, or gone from Hermes: nothing sent.
        roster = [bot("atlas"), bot("kai", hidden: true)]
        let hidden = await refusal(pick("kai"))
        XCTAssertEqual(hidden, .chatUnavailable)
        let missing = await refusal(pick("nobody"))
        XCTAssertEqual(missing, .chatUnavailable)

        // The connection dropped under the lookup: that says nothing about the
        // bot, so the run waits out the drop rather than call it gone (issue 2473).
        appState.isConnected = false
        do {
            _ = try await backend.pickedChat(pick("nobody"))
            XCTFail("a dropped lookup isn't an answer")
        } catch {
            XCTAssertTrue(ShortcutSender.isDrop(error))
        }
        appState.isConnected = true

        // The moment after the socket failed and the client let it go, before
        // handleDisconnect clears AppState's flag (issue 2496): still a drop.
        // A client that never connected (above) isn't one.
        appState.client?.setDroppedForTesting(true)
        do {
            _ = try await backend.pickedChat(pick("nobody"))
            XCTFail("a lookup the connection dropped under isn't an answer")
        } catch {
            XCTAssertTrue(ShortcutSender.isDrop(error))
        }
        appState.client?.setDroppedForTesting(false)

        // A bot with no chat is never given a new one from here, and an empty
        // lookup for a chat the roster names is worth a retry, not "gone".
        roster = [bot("atlas"), bot("rei"), bot("nia", canonical: "nia-durable")]
        await appState.refreshBotRoster()
        let noChat = await refusal(pick("rei"))
        XCTAssertEqual(noChat, .chatUnavailable)
        let unconfirmed = await refusal(pick("nia"))
        XCTAssertEqual(unconfirmed, .chatUnconfirmed)

        // A backend bound to another dashboard (a widget Do it whose dashboard
        // was switched away) makes no chat and sends nothing.
        let elsewhere = appState.makeShortcutSendBackend(onlyOn: UUID())
        let chat = VoiceThreadTarget(runtimeSessionID: "r", storedSessionID: "r", title: "Card", profile: "default")
        let attempts: [@MainActor () async throws -> Void] = [
            { _ = try await elsewhere.createChat("default", "Card") },
            { _ = try await elsewhere.submit(chat, "r", "Do it") },
        ]
        for attempt in attempts {
            do {
                try await attempt()
                XCTFail("ran on another dashboard")
            } catch {
                XCTAssertEqual(error as? ShortcutSendError, .chatOnAnotherDashboard)
            }
        }
    }

    // MARK: - The named chat is the chat on screen

    /// A cold launch with the named chat on screen: the app still has the
    /// runtime id from before, which Hermes no longer has.
    @MainActor
    private func openChatAfterColdLaunch(probeFails: Bool = false) -> (AppState, ShortcutChatStore, OpenChatHermes) {
        let defaults = makeScratchDefaults("ShortcutSendOpenChatTests")
        let hermes = OpenChatHermes()
        hermes.probeFails = probeFails
        var operations = ChatResumeLifecycleOperations()
        operations.openSession = { _, id, _ in
            hermes.resumed.append(id)
            return SessionResumeResult(sessionId: "fresh", storedSessionId: "stored-1", messages: [],
                                       snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
        }
        let row = SessionSummary(
            id: "dead", storedSessionId: "stored-1", alternateIds: ["stored-1"], title: "Drop box", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        // The composer's own recovery reloads the chat list after a failed send.
        operations.loadCatalog = { _, _ in [row] }
        operations.refreshContext = { _, _ in }
        operations.probeActiveSessions = { _ in
            // A gateway without the live-session list, or a failed read.
            if hermes.probeFails { throw HermesError.invalidResponse }
            return hermes.resumed.isEmpty ? [] : [LiveSessionStatus(runtimeSessionId: "fresh", storedSessionId: "stored-1", status: "idle")]
        }
        operations.sendPrompt = { _, sessionID, text in
            if sessionID == "dead" { throw RpcError(code: 4001, message: "session not found") }
            hermes.sent.append((sessionID, text))
            return .accepted
        }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [row]
        appState.activeSessionId = "dead"
        let chats = shortcutChats()
        chats.save(VoiceThreadTarget(runtimeSessionID: "dead", storedSessionID: "stored-1", title: "Drop box", profile: "default"),
                   named: "Drop box", profile: "default")
        return (appState, chats, hermes)
    }

    @MainActor
    func testReopeningTheChatOnScreenMovesTheScreenToTheNewRuntime() async throws {
        let (appState, _, _) = openChatAfterColdLaunch()
        let chat = VoiceThreadTarget(runtimeSessionID: "dead", storedSessionID: "stored-1", title: "Drop box")

        let runtimeID = try await appState.makeShortcutSendBackend().reopenChat(chat)

        XCTAssertEqual(runtimeID, "fresh")
        XCTAssertEqual(appState.activeSessionId, "fresh")
        XCTAssertTrue(appState.isOpenChat(VoiceThreadTarget(runtimeSessionID: "fresh", storedSessionID: "stored-1", title: "Drop box")))
    }

    @MainActor
    func testARunIntoTheChatOnScreenWithAGoneRuntimeLeavesNoFailedSend() async throws {
        let (appState, chats, hermes) = openChatAfterColdLaunch()
        var backend = appState.makeShortcutSendBackend()
        backend.connect = { _ in true }

        let outcome = try await ShortcutSender(backend: backend, chats: chats)
            .send(ShortcutSendRequest(text: "No more mayo", chatName: "Drop box", profile: nil, waitsForAnswer: false),
                  deadline: Date().addingTimeInterval(25))

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(hermes.resumed, ["stored-1"])
        XCTAssertEqual(hermes.sent.map(\.sessionID), ["fresh"], "the dead runtime never gets the text")
        XCTAssertEqual(hermes.sent.map(\.text), ["No more mayo"])
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.activeSessionId, "fresh")
        XCTAssertEqual(chats.chat(named: "Drop box", profile: "default")?.runtimeSessionID, "fresh")
    }

    @MainActor
    func testWhenTheRuntimeCheckCantReadTheFailedTryLeavesNoErrorOnceTheRetryLands() async throws {
        let (appState, chats, hermes) = openChatAfterColdLaunch(probeFails: true)
        var backend = appState.makeShortcutSendBackend()
        backend.connect = { _ in true }

        let outcome = try await ShortcutSender(backend: backend, chats: chats)
            .send(ShortcutSendRequest(text: "No more mayo", chatName: "Drop box", profile: nil, waitsForAnswer: false),
                  deadline: Date().addingTimeInterval(25))

        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(hermes.sent.filter { $0.text == "No more mayo" }.map(\.sessionID), ["fresh"], "sent once, to the live runtime")
        XCTAssertNil(appState.errorMessage, "the composer's failed try doesn't stay on screen")
        XCTAssertEqual(appState.activeSessionId, "fresh")
    }

    /// The same "Failed to send" already on screen from an earlier send:
    /// the composer's failed try still counts as this run's, so it goes
    /// once the retry lands.
    @MainActor
    func testAFailedTryWhoseTextRepeatsTheBannerLeavesNoErrorOnceTheRetryLands() async throws {
        let (appState, chats, _) = openChatAfterColdLaunch(probeFails: true)
        let failure = AppLocalization.string(
            "Failed to send: \(UserFacingError.message(for: RpcError(code: 4001, message: "session not found")))"
        )
        appState.errorMessage = failure
        var backend = appState.makeShortcutSendBackend()
        backend.connect = { _ in true }

        let outcome = try await ShortcutSender(backend: backend, chats: chats)
            .send(ShortcutSendRequest(text: "No more mayo", chatName: "Drop box", profile: nil, waitsForAnswer: false),
                  deadline: Date().addingTimeInterval(25))

        XCTAssertEqual(outcome, .sent)
        XCTAssertNil(appState.errorMessage, "the repeated failed try doesn't stay on screen")
    }

    @MainActor
    func testSignedOutShortcutSendAndBackgroundConnectFailImmediately() async {
        let defaults = makeScratchDefaults("ShortcutSendSignedOutTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: nil, dashboards: []),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        XCTAssertTrue(appState.isSignedOutForBackgroundRun)

        let started = Date()
        do {
            _ = try await appState.sendFromShortcut(
                ShortcutSendRequest(text: "Hello", chatName: nil, profile: nil, waitsForAnswer: false),
                deadline: started.addingTimeInterval(25)
            )
            XCTFail("expected signInRequired when signed out")
        } catch {
            XCTAssertEqual(error as? ShortcutSendError, .signInRequired)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "signed-out shortcut send fails immediately without 10–12s wait")

        let connectStarted = Date()
        let connected = await appState.connectForBackgroundRun(deadline: connectStarted.addingTimeInterval(25))
        XCTAssertFalse(connected)
        XCTAssertLessThan(Date().timeIntervalSince(connectStarted), 1)
    }

    @MainActor
    func testProfileOnScreenReleasesLaunchDashboardChoiceBeforeCheckingActiveDashboard() throws {
        let defaults = makeScratchDefaults("ShortcutProfileOnScreenTests")
        let dashboardID = UUID(uuidString: "00000000-0000-0000-0000-00000000a111")!
        let dashboard = SavedDashboard(id: dashboardID, label: "Home", normalizedURL: "https://home.example")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboardID, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.launchAwaitsDashboardChoice = true

        let scopedID = ConduitProfileEntity.farID(profile: "work", dashboardID: dashboardID)
        let resolved = try SendToHermesIntent.profileOnScreen(scopedID, appState: appState)
        XCTAssertFalse(appState.launchAwaitsDashboardChoice, "launch dashboard choice is released before evaluating profileOnScreen")
        XCTAssertEqual(resolved.profile, "work")
        XCTAssertEqual(resolved.dashboardID, dashboardID)
    }

    @MainActor
    func testFocusFilterBoundedShareReturnsPromptlyOnTimeoutAndCancelsWork() async {
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        let started = Date()
        let cancelled = FlagBox()
        await HermesFocusFilter.bounded(timeout: 0.08) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                        continuation.resume()
                    }
                }
            } onCancel: {
                cancelled.set()
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "bounded share never hangs past timeout even when sync ignores cancellation")
        XCTAssertTrue(cancelled.isSet, "stalled sync task is cancelled when timeout elapses")
    }
}

/// What the open-chat tests' Hermes was asked.
private final class OpenChatHermes {
    var probeFails = false
    var resumed: [String] = []
    var sent: [(sessionID: String, text: String)] = []
}
