import Combine
import Foundation

extension GuestApp {
    /// One sharing of a bot, as it stands: the owner's running session and the bot. nil once the owner
    /// took it back, also when they've shared it again since; no other bot answers in its place.
    func sharing(_ guest: ShareDraftGuest) -> (session: GuestSession, bot: GuestBot)? {
        guard let session = session(ownerInbox: guest.owner), session.isLive,
              let bot = session.access.bots.first(where: { $0.id == guest.bot }), session.share(of: bot.id) == guest.share else { return nil }
        return (session, bot)
    }

    /// The new chat a call to a shared bot goes in, for a call started away from the guest's home (the car).
    /// It has a draft of its own, so it never takes what waits in the bot's new chat.
    func callChat(_ guest: ShareDraftGuest) -> GuestChatModel? {
        if store.unreadable { store.reload() }
        guard !store.unreadable else { return nil }
        refresh()
        guard let (session, bot) = sharing(guest) else { return nil }
        return GuestChatModel(session: session, bot: bot, chat: nil, downloads: downloads(for: guest.owner), classic: true, uploadsRoot: uploadsRoot)
    }
}

extension GuestSession {
    /// Says once, as it happens, that a call with `bot` has to end, and why: access was revoked or given up,
    /// or the bot was taken back, shared again since or not. Whoever holds the call needs no screen to hear it.
    func callMustEnd(bot: String) -> AnyPublisher<String, Never> {
        let share = self.share(of: bot)
        let wasShared = access.bots.contains { $0.id == bot }
        return Publishers.CombineLatest3($revoked, $stopped, $access).compactMap { revoked, stopped, access -> String? in
            if revoked || stopped { return "revoked" }
            guard wasShared else { return nil }
            return access.bots.contains { $0.id == bot } && access.botShares?[bot] == share ? nil : "access_changed"
        }
        .first()
        .eraseToAnyPublisher()
    }
}

/// Reads words to a guest with a voice on this device: nothing leaves it.
@MainActor
final class GuestReadout {
    private let makeSynthesizer: @MainActor () -> OnDeviceSpeechSynthesizing
    private let playback: SpeechPlaybackService
    private var output: OnDeviceSpeechStream?

    init(makeSynthesizer: @escaping @MainActor () -> OnDeviceSpeechSynthesizing = { SystemSpeechSynthesizer() },
         playback: SpeechPlaybackService? = nil) {
        self.makeSynthesizer = makeSynthesizer
        self.playback = playback ?? AVSpeechPlaybackService()
    }

    /// Until the words are read; true when they were cut short.
    func say(_ text: String) async throws -> Bool {
        let stream = OnDeviceSpeechStream(synthesizer: makeSynthesizer(),
                                          onStart: { [playback] in try playback.start(sampleRate: $0) },
                                          onPCM16: { [playback] in _ = try playback.enqueuePCM16($0, sampleRate: $1) })
        output = stream
        do {
            try await stream.append(text)
            let spoke = try await stream.finish()
            // A voice that went quiet before its first sound left the words
            // unread too; the call says so and goes on.
            guard spoke || stream.cutShort else { throw CancellationError() }
            try Task.checkCancellation()
            if spoke {
                try playback.finish()
                await playback.drain()
                try Task.checkCancellation()
            }
        } catch {
            // Playback lost its audio partway (a route's engine that wouldn't
            // restart): the words are cut, the call isn't over.
            guard playback.cutShort, !Task.isCancelled else { throw error }
            stream.cancel()
        }
        if output === stream { output = nil }
        return stream.cutShort || playback.cutShort
    }

    func stop() {
        output?.cancel()
        output = nil
        playback.stop()
    }
}
