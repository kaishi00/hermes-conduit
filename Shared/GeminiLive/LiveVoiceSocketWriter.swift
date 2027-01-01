import Foundation
import os

private let liveVoiceWriterLogger = Logger(subsystem: "com.milim.relay", category: "LiveVoiceWriter")

/// Sends one connection's frames in order, one at a time, so a socket that
/// stops taking them holds a short queue instead of a task and payload for
/// every microphone chunk (#999, F1-68). Audio past `maxQueuedAudio`, the
/// frame on the socket included, is dropped as it arrives: the model can't
/// use speech that late. Everything else (text turns and tool answers, a
/// few each turn) is never dropped on its own: past `maxQueuedOther` the
/// socket has stopped taking frames, so the writer gives up on it and fails
/// everything it holds with `Backlogged`, which the session treats as a
/// lost connection and reconnects. Each frame's own failure handler then
/// hands its result back, as for any send that failed.
///
/// Audio alone never reaches that bound, so a call with nothing but the
/// microphone to send sat on "Listening" with every chunk dropped behind a
/// send that never completed (issue 5207). A microphone frame that stays on
/// the socket for about five seconds with more waiting behind it
/// (`LiveSendStall`) is given up on the same way. So is any send that
/// blocks the microphone long enough to keep dropping chunks (#5725).
@MainActor
final class LiveVoiceSocketWriter {
    /// A count of capture chunks, not a time: for Gemini, about two
    /// seconds of the tap's 1,024-frame buffers at 48 kHz (21 ms each),
    /// longer on a route that captures at a lower rate. Grok and Local Live
    /// count their own capture chunks the same way.
    static let defaultMaxQueuedAudio = 96
    /// Text turns, context notes and tool answers come a few a turn; this
    /// many outstanding (the frame on the socket included) means the socket
    /// stopped taking frames.
    static let defaultMaxQueuedOther = 32

    /// The socket stopped taking frames: everything queued failed with this.
    struct Backlogged: Error {}

    /// What one frame sends.
    enum Payload {
        /// Text frames, sent together in order.
        case texts([String])
        /// A microphone chunk the socket encodes as it sends it, off the
        /// main actor on a network socket (issue 1959).
        case audio(Data, encode: @Sendable (Data) throws -> String)
    }

    private struct Frame {
        let payload: Payload
        let permitted: (@MainActor () -> Bool)?
        let isAudio: Bool
        let done: @MainActor (Error?) -> Void
    }

    let socket: any GeminiLiveSocket
    let maxQueuedAudio: Int
    let maxQueuedOther: Int
    private var queue: [Frame] = []
    private var queuedAudio = 0
    private var queuedOther = 0
    private var drainTask: Task<Void, Never>?
    private var isClosed = false
    private(set) var droppedAudio = 0
    /// The frame on the socket now is a microphone chunk. A picture or a
    /// long text turn can take a slow link longer than a chunk may.
    private var audioIsOnTheSocket = false
    private var droppedSinceCheck = false
    /// Completed socket sends, including each piece of a long reply.
    private var framesDone = 0
    private var stall = LiveSendStall()
    private var stallTask: Task<Void, Never>?
    private let stallCheckInterval: Duration

    init(
        socket: any GeminiLiveSocket,
        maxQueuedAudio: Int = LiveVoiceSocketWriter.defaultMaxQueuedAudio,
        maxQueuedOther: Int = LiveVoiceSocketWriter.defaultMaxQueuedOther,
        stallCheckInterval: Duration = .seconds(1)
    ) {
        self.socket = socket
        self.maxQueuedAudio = maxQueuedAudio
        self.maxQueuedOther = maxQueuedOther
        self.stallCheckInterval = stallCheckInterval
    }

    /// Queues `texts` to go out together, in order, after everything queued
    /// before. `done` gets nil once the last one is sent, or the error that
    /// stopped them (a closed writer's is `CancellationError`, a stalled
    /// socket's `Backlogged`). False, with `done` never called, when the
    /// queue is full of audio and this audio was dropped.
    @discardableResult
    func enqueue(_ texts: [String], isAudio: Bool, done: @escaping @MainActor (Error?) -> Void) -> Bool {
        enqueue(.texts(texts), isAudio: isAudio, done: done)
    }

    /// `enqueue` for any payload: an audio chunk counts as audio whatever
    /// `isAudio` says.
    @discardableResult
    func enqueue(_ payload: Payload, isAudio: Bool, permitted: (@MainActor () -> Bool)? = nil, done: @escaping @MainActor (Error?) -> Void) -> Bool {
        var isAudio = isAudio
        if case .audio = payload { isAudio = true }
        guard !isClosed else {
            done(CancellationError())
            return true
        }
        if isAudio {
            guard queuedAudio < maxQueuedAudio else {
                droppedSinceCheck = true
                droppedAudio += 1
                // The first of a run, then every 50th: a slow link that
                // loses speech shows in the log without flooding it.
                if droppedAudio % 50 == 1 {
                    liveVoiceWriterLogger.notice("Live voice audio dropped: \(self.droppedAudio, privacy: .public) frames behind a slow connection")
                }
                return false
            }
            queuedAudio += 1
        } else {
            guard queuedOther < maxQueuedOther else {
                liveVoiceWriterLogger.error("Live voice socket stopped taking frames: \(self.queuedOther, privacy: .public) outstanding")
                fail(with: Backlogged(), also: done)
                return true
            }
            queuedOther += 1
        }
        queue.append(Frame(payload: payload, permitted: permitted, isAudio: isAudio, done: done))
        if drainTask == nil {
            drainTask = Task { [weak self] in await self?.drain() }
        }
        if stallTask == nil { watchForAStall() }
        return true
    }

    /// Checks on the socket about once a second while anything is queued.
    private func watchForAStall() {
        let interval = stallCheckInterval
        stallTask = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: interval)
            } while self?.checkForAStall() == true
        }
    }

    /// False once there is nothing left to watch.
    private func checkForAStall() -> Bool {
        guard !isClosed, drainTask != nil else {
            stallTask = nil
            droppedSinceCheck = false
            stall = LiveSendStall()
            return false
        }
        // A private frame that lost its permission will never go out, so it
        // isn't waiting: alone, it's cancelled in its turn as `drain` does.
        // A slow picture gets extra time until audio actually overflows.
        // Require fresh loss each check: a burst followed by mute isn't a stall.
        let waiting = queue.contains { frame in
            (audioIsOnTheSocket || (droppedSinceCheck && frame.isAudio)) && frame.permitted?() != false
        }
        droppedSinceCheck = false
        guard stall.check(done: framesDone, waiting: waiting) else { return true }
        liveVoiceWriterLogger.error("Live voice socket stopped taking audio: \(self.queue.count + 1, privacy: .public) frames outstanding")
        fail(with: Backlogged())
        return false
    }

    /// Fails everything still queued; nothing more is sent.
    func close() {
        fail(with: CancellationError())
    }

    /// Closes the writer, then fails what it held, oldest first, and
    /// `also` last: a handler that sends again finds it closed.
    private func fail(with error: Error, also extra: (@MainActor (Error?) -> Void)? = nil) {
        guard !isClosed else {
            extra?(CancellationError())
            return
        }
        isClosed = true
        drainTask?.cancel()
        drainTask = nil
        stallTask?.cancel()
        stallTask = nil
        let dropped = queue
        queue = []
        queuedAudio = 0
        queuedOther = 0
        for frame in dropped { frame.done(error) }
        extra?(error)
    }

    private func drain() async {
        while !isClosed, !queue.isEmpty {
            let frame = queue.removeFirst()
            // An optional private frame can lose consent behind stalled
            // audio. Drop just that frame, not the call or its next turn.
            if frame.permitted?() == false {
                if frame.isAudio { queuedAudio -= 1 } else { queuedOther -= 1 }
                frame.done(CancellationError())
                continue
            }
            var error: Error?
            audioIsOnTheSocket = frame.isAudio
            do {
                switch frame.payload {
                case .texts(let texts):
                    for text in texts {
                        try Task.checkCancellation()
                        try await socket.send(text)
                        // Each piece is progress, even if the whole reply takes
                        // longer than the stall limit to send.
                        framesDone += 1
                        droppedSinceCheck = false
                    }
                case .audio(let pcm16, let encode):
                    try await socket.sendAudio(pcm16, encode: encode)
                    framesDone += 1
                }
            } catch let failure {
                error = failure
            }
            audioIsOnTheSocket = false
            droppedSinceCheck = false
            // Counted until it left: the bound covers the frame on the
            // socket too. A close meanwhile already reset the count.
            if !isClosed {
                if frame.isAudio { queuedAudio -= 1 } else { queuedOther -= 1 }
            }
            frame.done(error)
            // The socket failed: what waits behind it fails with it, once,
            // rather than each frame trying the dead socket in turn.
            if let error, !isClosed {
                let rest = queue
                queue = []
                queuedAudio = 0
                queuedOther = 0
                for waiting in rest { waiting.done(error) }
                break
            }
        }
        if !isClosed { drainTask = nil }
    }
}

/// Whether a live call's microphone sends stopped completing, checked about
/// once a second. It counts checks rather than time, so a suspension, during
/// which nothing could complete, is one check and not a stall.
struct LiveSendStall {
    /// Checks in a row, after the first, that find nothing sent since: the
    /// socket has had four to five seconds.
    static let limit = 4

    private var lastDone: Int?
    private var stuck = 0

    /// `done` counts completed sends; `waiting` says a microphone send is
    /// blocked or is blocking more work. True once we give up on the socket.
    mutating func check(done: Int, waiting: Bool) -> Bool {
        defer { lastDone = done }
        guard waiting, done == lastDone else {
            stuck = 0
            return false
        }
        stuck += 1
        return stuck >= Self.limit
    }
}
