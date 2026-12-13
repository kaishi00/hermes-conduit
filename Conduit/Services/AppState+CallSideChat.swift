//
//  AppState+CallSideChat.swift
//  Conduit
//
//  A live call started from a long chat runs its requests in a side chat
//  (notifier issue 1247). A long chat compresses often, and a call joined
//  to it paused each time, for a minute or more. The chat stays the call's
//  home: the call is seeded from it, saved with it and carded in it, and
//  at hang-up the host recaps the call there. Its requests run in a side
//  chat the first one makes, as an unattached call's do (#1250), filed
//  under the chat as one of the call's jobs. A short chat is joined as
//  before.
//

import Foundation

enum CallSideChat {
    /// The plugin recaps a call to its chat when the save names the side
    /// chat (notifier#1247). Without it the chat would never hear what the
    /// call did, so the call joins the chat as before.
    static let capability = "voice-side-chat-recap"
    /// The plugin also recaps a resumed call's new side chat turns to the
    /// row's home chat (hermes-conduit issue 3916). Without it a resumed
    /// call joins its home, as it always did.
    static let resumeCapability = "voice-resume-side-chat-recap"
    /// A chat this full is long: half of Hermes' default compression point
    /// (half the model's window), so a call's requests can't push it over.
    static let contextShare = 0.25
    /// The most a call's start waits to learn whether the chat compressed.
    static let usageWait: Duration = .milliseconds(1500)

    /// Whether a chat is long enough for its calls to run in a side chat:
    /// it has compressed (it keeps a running summary, and compresses again
    /// as it grows), or its context is past `contextShare` of its window.
    static func isLong(contextUsed: Int, contextMax: Int, compressions: Int?) -> Bool {
        if let compressions, compressions > 0 { return true }
        guard contextMax > 0, contextUsed > 0 else { return false }
        return Double(contextUsed) >= Double(contextMax) * contextShare
    }

    /// A call from a long chat goes on in the side chat of that chat's last
    /// call when that call ended this recently, so hanging up and calling
    /// again (or a dropped call) keeps everything Hermes did and heard
    /// (Eric, 2026-12-13, from Attila's report).
    static let continueWindow: TimeInterval = 3600
    /// The side chats kept, newest last.
    static let keptRecords = 20
    static let recordsKey = "conduit.voice.callSideChats"

    /// A call's side chat and the long chat it's filed under, on a dashboard
    /// and the call's profile, and when the call ended (nil while it runs).
    struct Record: Codable, Equatable {
        var home: VoiceThreadTarget
        var side: VoiceThreadTarget
        var dashboard: String
        var profile: String
        var endedAt: Date?

        func isHome(_ thread: VoiceThreadTarget) -> Bool {
            [thread.storedSessionID, thread.runtimeSessionID].compactMap { $0 }.contains { home.owns(sessionID: $0) }
        }
    }

    /// The newest record for `home`'s last call, on `dashboard` and `profile`,
    /// that ended within `continueWindow` of `now`.
    static func latest(in records: [Record], home: VoiceThreadTarget, dashboard: String, profile: String, now: Date) -> Record? {
        records.last { record in
            guard record.dashboard == dashboard, record.profile == profile, record.isHome(home),
                  let ended = record.endedAt else { return false }
            let gap = now.timeIntervalSince(ended)
            return gap >= 0 && gap <= continueWindow
        }
    }

    /// `records` with `record` as the newest for its home, within `keptRecords`.
    static func keeping(_ record: Record, in records: [Record]) -> [Record] {
        var kept = records.filter { !($0.dashboard == record.dashboard && $0.profile == record.profile && $0.isHome(record.home)) }
        kept.append(record)
        return Array(kept.suffix(keptRecords))
    }

    /// Which calls from a chat may run in a side chat: a new one. A call
    /// from Hermes answered in the chat joins it, since Hermes waits there
    /// for what it asked.
    static func applies(to source: PendingVoiceIntent.Source) -> Bool {
        source != .hermesCall
    }
}

extension AppState {
    /// Whether a call starting from `thread`, the chat on screen, runs its
    /// requests in a side chat. Read from the open chat's context ring,
    /// else its compressions (the usage route, waited for briefly). A host
    /// that can't recap the call keeps it in the chat.
    func callWantsSideChat(_ thread: VoiceThreadTarget) async -> Bool {
        guard isOpenChat(thread), case .reported(_, let capabilities) = notifierPlugin.state,
              capabilities.contains(CallSideChat.capability) else { return false }
        let runtime = chatRuntimeState
        let used = runtime.contextIsBaseline ? 0 : runtime.contextUsed
        if CallSideChat.isLong(contextUsed: used, contextMax: runtime.contextMax, compressions: nil) { return true }
        let compressions: Int? = await withTaskGroup(of: Int?.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return nil }
                let read = await (self.openChatUsageForTesting ?? self.loadOpenChatUsage)()
                guard case .loaded(let usage)? = read else { return nil }
                return usage.compressions
            }
            group.addTask {
                try? await Task.sleep(for: CallSideChat.usageWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // Still the chat asked about: another chat opened meanwhile isn't it.
        guard isOpenChat(thread) else { return false }
        return CallSideChat.isLong(contextUsed: used, contextMax: runtime.contextMax, compressions: compressions)
    }

    /// The chat a new live call from `thread` attaches to: `thread`, or
    /// none when the chat is long, with `thread` set as the call's home for
    /// the attach that follows. A chat with a picture waiting (a screenshot
    /// question's, a photo) keeps the call, so the picture goes with its
    /// first request: a side chat's first request can't carry the chat's.
    ///
    /// A call a scheduled job's run placed never joins the run, whose chat
    /// Hermes keeps read-only (`cron_session_read_only`): the run is its home
    /// (its seed and the first request's context), and the chat that first
    /// request makes is the call's own (issue 4376). Any host: nothing is
    /// recapped to the run.
    func liveCallAttachment(from thread: VoiceThreadTarget?, source: PendingVoiceIntent.Source) async -> VoiceThreadTarget? {
        voiceBackgroundJobSupervisor.pendingSideChat = nil
        if let thread, source == .hermesCall, pendingHermesCall?.scheduled == true {
            voiceBackgroundJobSupervisor.pendingSideChat = thread
            voiceBackgroundJobSupervisor.pendingSideChatTakesNoTurns = true
            return nil
        }
        guard let thread, CallSideChat.applies(to: source), pendingScreenshot(forThread: thread) == nil,
              await callWantsSideChat(thread),
              // Again after the usage read: a picture staged during it keeps the call too.
              pendingScreenshot(forThread: thread) == nil else { return thread }
        voiceBackgroundJobSupervisor.pendingSideChat = thread
        let continuing = await lastCallSideChat(home: thread)
        // Another start may have staged its own home during the read.
        guard voiceBackgroundJobSupervisor.pendingSideChat == thread else { return nil }
        // A picture staged during the read keeps the call in the chat too.
        if pendingScreenshot(forThread: thread) != nil {
            voiceBackgroundJobSupervisor.pendingSideChat = nil
            return thread
        }
        voiceBackgroundJobSupervisor.pendingSideChatContinuing = continuing
        return nil
    }

    // MARK: The last call's side chat

    private var callSideChatRecords: [CallSideChat.Record] {
        get {
            guard let data = defaults.data(forKey: CallSideChat.recordsKey) else { return [] }
            return (try? JSONDecoder().decode([CallSideChat.Record].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: CallSideChat.recordsKey) }
        }
    }

    /// The live call runs its requests in `side`, filed under its home: kept
    /// at hang-up for the home's next call.
    func noteCallSideChatInUse(_ side: VoiceThreadTarget) {
        let supervisor = voiceBackgroundJobSupervisor
        guard let home = supervisor.sideChatHome, !supervisor.sideChatHomeTakesNoTurns else { return }
        callSideChatInUse = CallSideChat.Record(
            home: home, side: side,
            dashboard: (liveCallDashboardID ?? activeDashboardID)?.uuidString ?? "-",
            profile: liveCallProfile ?? activeProfile
        )
    }

    /// The call ended: its side chat is kept for its home's next call.
    func keepCallSideChatAtHangUp(now: Date = Date()) {
        guard var record = callSideChatInUse else { return }
        callSideChatInUse = nil
        record.endedAt = now
        callSideChatRecords = CallSideChat.keeping(record, in: callSideChatRecords)
    }

    /// The side chat a new call from `home` goes on in: its last call's,
    /// when that call ended within the hour, the side chat is still there
    /// and hasn't compressed (a long side chat would pause the call as its
    /// home did, so the call makes a new one). Nil makes a new side chat.
    func lastCallSideChat(home: VoiceThreadTarget, now: Date = Date()) async -> VoiceThreadTarget? {
        let dashboard = activeDashboardID?.uuidString ?? "-"
        guard let record = CallSideChat.latest(in: callSideChatRecords, home: home, dashboard: dashboard,
                                                profile: activeProfile, now: now),
              !voiceBackgroundJobSupervisor.isDeletedChat(record.side),
              // A side chat an earlier call left paused on an approval or a
              // question would refuse every request this call makes, and
              // the call can't answer it: a new side chat instead.
              !voiceBackgroundJobSupervisor.chatWaitsOnInput(record.side) else { return nil }
        let profile = activeProfile
        let read: SessionUsageReadout? = await withTaskGroup(of: SessionUsageReadout?.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return nil }
                return await (self.chatUsageForTesting ?? self.loadChatUsage)(record.side)
            }
            group.addTask {
                try? await Task.sleep(for: CallSideChat.usageWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // Again after the read: deleted, paused, or another dashboard or
        // profile is now the active one (its side chat isn't this one's).
        guard !voiceBackgroundJobSupervisor.isDeletedChat(record.side),
              !voiceBackgroundJobSupervisor.chatWaitsOnInput(record.side),
              (activeDashboardID?.uuidString ?? "-") == dashboard, activeProfile == profile else { return nil }
        // An unread usage doesn't count as long, as for a home; one Hermes
        // has no row for is gone (deleted elsewhere), so a new one is made.
        switch read {
        case .loaded(let usage)? where usage.compressions > 0: return nil
        case .nothingYet?: return nil
        default: return record.side
        }
    }

    /// Whether a resumed call's new requests run in a side chat: the host
    /// recaps a resumed call, and the saved call's home chat is long. The home
    /// isn't on screen (a resume starts in the call's own row), so its context
    /// ring isn't there to read: its usage says whether it compressed, and a
    /// home with no stored id can't be named in the save.
    /// Whether the host can recap a resumed call's new turns to its home.
    var resumeSideChatIsSupported: Bool {
        guard case .reported(_, let capabilities) = notifierPlugin.state else { return false }
        return capabilities.contains(CallSideChat.resumeCapability)
    }

    func resumedCallWantsSideChat(_ thread: VoiceThreadTarget, profile: String) async -> Bool {
        guard resumeSideChatIsSupported,
              thread.storedSessionID?.isEmpty == false,
              // A Bot Chat's home is on its bot's profile, where this save
              // (the call's row) can't file its recap.
              thread.profile == nil || thread.profile == profile,
              !voiceBackgroundJobSupervisor.isDeletedChat(thread) else { return false }
        let read: SessionUsageReadout? = await withTaskGroup(of: SessionUsageReadout?.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return nil }
                return await (self.chatUsageForTesting ?? self.loadChatUsage)(thread)
            }
            group.addTask {
                try? await Task.sleep(for: CallSideChat.usageWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // The home may have gone during the read; a deleted chat is never one.
        guard !voiceBackgroundJobSupervisor.isDeletedChat(thread),
              case .loaded(let usage)? = read else { return false }
        return CallSideChat.isLong(contextUsed: 0, contextMax: 0, compressions: usage.compressions)
    }
}
