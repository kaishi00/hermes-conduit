#if DEBUG
import AVFAudio
import SwiftUI

/// Deterministic fixture for driving voice messages in the full app on a
/// simulator (issue 3512): hold to record, slide up to lock, pause, resume,
/// send and cancel. DEBUG only, and only with `CONDUIT_UITEST=1` and
/// `-CONDUIT_UI_TEST_VOICE_MESSAGE`.
///
/// What is synthetic, and what is real:
/// - The audio is a generated tone (`SyntheticToneSource`), never the
///   microphone, so nobody's voice is captured; the recorder still writes
///   its real AAC file, pauses and resumes its real source and meters it.
/// - The words come from `SyntheticWordsRecognizer`: one word per second of
///   audio it is fed, so a pause that still fed it would show in the words.
/// - The transport is AppState's own test seam
///   (`ChatResumeLifecycleOperations.uploadAttachment` and `sendPrompt`):
///   the send runs through AppState's real composer path and the fixture
///   records each upload and prompt with its chat, shown in an overlay
///   (`voiceMessageUITestSends`) a test or a person can read.
@MainActor
enum VoiceMessageUITestFixture {
    static let argument = "-CONDUIT_UI_TEST_VOICE_MESSAGE"
    /// Optional: seconds the start's "permission" takes, to exercise a
    /// release or cancel while a start is still coming up.
    static let startDelayArgument = "-CONDUIT_UI_TEST_VOICE_MESSAGE_START_DELAY"
    static let sendsID = "voiceMessageUITestSends"

    static let chatA = "voice-ui-test-chat-a"
    static let chatB = "voice-ui-test-chat-b"
    fileprivate static let profile = "default"
    private static let dashboardID = UUID(uuidString: "5C1E6E0B-7E3A-4B53-9C3C-3512A0000001")!
    private static let dashboardURL = "https://conduit-voice-ui-test.invalid"

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["CONDUIT_UITEST"] == "1"
            && ProcessInfo.processInfo.arguments.contains(argument)
    }

    private static var startDelay: Duration {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: startDelayArgument),
              arguments.indices.contains(index + 1),
              let seconds = Double(arguments[index + 1]) else { return .zero }
        return .milliseconds(Int(seconds * 1000))
    }

    /// The shared recorder under the fixture: the tone, the synthetic
    /// words, and an optional slow start.
    static func makeRecorder() -> VoiceMessageRecorder {
        let delay = startDelay
        return VoiceMessageRecorder(
            source: { _ in SyntheticToneSource() },
            makeRecognizer: { _, _, _ in
                if delay > .zero { try? await Task.sleep(for: delay) }
                return SyntheticWordsRecognizer()
            }
        )
    }

    static func createAppStateIfEnabled() -> AppState? {
        guard isEnabled else { return nil }
        let suiteName = "VoiceMessageUITestFixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(profile, forKey: "conduit.activeProfile")
        defaults.set([profile], forKey: "conduit.knownProfiles.v1")
        // The chat's big button records voice messages (Settings >
        // Appearance > Chat voice button), as a person would pick it.
        UserDefaults.standard.set(ChatVoiceButtonAction.voiceMessage.rawValue, forKey: ChatVoiceButtonAction.key)

        let dashboard = SavedDashboard(id: dashboardID, label: "Voice UI Test", normalizedURL: dashboardURL)
        let sessions = [
            session(chatA, title: "Voice test A"),
            session(chatB, title: "Voice test B"),
        ]
        let log = VoiceMessageUITestLog.shared
        var operations = ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in sessions },
            openSessionWithProfile: { _, requestedID, _, _ in
                guard let chat = sessions.first(where: { $0.id == requestedID }) else {
                    throw VoiceMessageUITestFixtureError.unknownChat
                }
                return SessionResumeResult(
                    sessionId: chat.id,
                    storedSessionId: chat.id,
                    messages: [ChatMessage(
                        id: "\(chat.id)-hello",
                        role: .assistant,
                        content: "This is \(chat.title), a fixture chat. Voice messages sent here are recorded by the test transport.",
                        timestamp: "1"
                    )],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            verifyTransportHealth: { _ in },
            probeActiveSessions: { _ in [] }
        )
        // The prompt's send is recorded, and the "reply" settles a moment
        // later so the next message can go.
        let owner = VoiceMessageUITestAppStateBox()
        operations.sendPrompt = { _, sessionID, text in
            log.recordPrompt(sessionID: sessionID, text: text, chatOnScreen: owner.appState?.activeSessionId)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(800))
                owner.appState?.turnState = .idle
            }
            return .accepted
        }
        operations.uploadAttachment = { _, sessionID, attachment in
            log.recordUpload(sessionID: sessionID, attachment: attachment)
            return "@file:/conduit-ui-test/\(attachment.name)"
        }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: true,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboardID, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            sessionCatalogLoader: { _ in sessions },
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        guard let connection = appState.connection else { return nil }
        appState.client = HermesClient(connection: connection, profile: profile)
        appState.profiles = [profile]
        appState.sessions = sessions
        owner.appState = appState
        return appState
    }

    private static func session(_ id: String, title: String) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: id,
            alternateIds: [],
            title: title,
            model: "Hermes",
            updatedLabel: "",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }
}

@MainActor
private final class VoiceMessageUITestAppStateBox {
    weak var appState: AppState?
}

private enum VoiceMessageUITestFixtureError: Error {
    case unknownChat
}

/// Every upload and prompt the fixture's transport took, in order.
@MainActor
final class VoiceMessageUITestLog: ObservableObject {
    static let shared = VoiceMessageUITestLog()

    struct Send: Equatable {
        let sessionID: String
        let chatOnScreen: String?
        let summary: String
    }

    @Published private(set) var uploads: [String] = []
    @Published private(set) var sends: [Send] = []

    func recordUpload(sessionID: String, attachment: Attachment) {
        let path = URL(string: attachment.uri)?.path ?? attachment.uri
        let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? -1
        uploads.append("\(sessionID) \(attachment.name) \(bytes)B")
    }

    func recordPrompt(sessionID: String, text: String, chatOnScreen: String?) {
        // The voice message's first line: its length and whether words came.
        let header = text.split(separator: "\n").first { $0.hasPrefix("[Voice message") }.map(String.init) ?? "text"
        let words = VoiceMessage.parse(text.components(separatedBy: "\n\n").last ?? text)?.transcript ?? ""
        sends.append(Send(sessionID: sessionID, chatOnScreen: chatOnScreen, summary: "\(header) \(words)"))
    }

    var value: String {
        let last = sends.last.map { "\($0.sessionID) (on screen \($0.chatOnScreen ?? "none")) \($0.summary)" } ?? "none"
        return "sends=\(sends.count); uploads=\(uploads.count); last=\(last)"
    }
}

/// The fixture's readout, drawn small at the top of the window so a
/// screenshot or a recording shows each send and the chat it went to.
struct VoiceMessageUITestFixtureModifier: ViewModifier {
    @ObservedObject private var log = VoiceMessageUITestLog.shared

    func body(content: Content) -> some View {
        if VoiceMessageUITestFixture.isEnabled {
            content.overlay(alignment: .top) {
                Text(verbatim: "Test transport: \(log.value)")
                    .scaledFont(.caption2.monospaced())
                    .lineLimit(3)
                    .padding(4)
                    .background(.yellow.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.black)
                    .padding(.top, 2)
                    .padding(.horizontal, 60)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityLabel(VoiceMessageUITestFixture.sendsID)
                    .accessibilityValue(log.value)
                    .accessibilityIdentifier(VoiceMessageUITestFixture.sendsID)
            }
        } else {
            content
        }
    }
}

/// A generated tone in place of the microphone: 48 kHz mono buffers every
/// 64 ms, its loudness rising and falling so the waveform moves. Pause
/// stops the timer, so no buffers come, as the paused microphone gives none.
@MainActor
final class SyntheticToneSource: VoiceMessageAudioSource {
    let usesMicrophone = false
    let engine: AVAudioEngine? = nil
    private let queue = DispatchQueue(label: "conduit.voice-ui-test.tone")
    private var timer: DispatchSourceTimer?
    private var deliver: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private let phase = SyntheticTonePhase()

    func start(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        self.deliver = deliver
        startTimer()
        return format
    }

    func pause() {
        timer?.cancel()
        timer = nil
    }

    func resume() throws {
        startTimer()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        deliver = nil
    }

    private func startTimer() {
        guard timer == nil, let deliver else { return }
        let format = format
        let phase = phase
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(64))
        timer.setEventHandler {
            guard let buffer = phase.nextBuffer(format: format, frames: 3_072) else { return }
            deliver(buffer)
        }
        timer.resume()
        self.timer = timer
    }
}

/// The tone's running phase, on the timer's queue only.
private final class SyntheticTonePhase: @unchecked Sendable {
    private var sample: Int = 0

    func nextBuffer(format: AVAudioFormat, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frames
        let rate = format.sampleRate
        for index in 0..<Int(frames) {
            let t = Double(sample + index) / rate
            let envelope = 0.15 + 0.35 * (0.5 + 0.5 * sin(2 * .pi * 0.7 * t))
            channel[index] = Float(envelope * sin(2 * .pi * 330 * t))
        }
        sample += Int(frames)
        return buffer
    }
}

/// Words for the fixture: one per second of audio heard, so paused time
/// adds none. Its final text comes when the audio ends.
@MainActor
final class SyntheticWordsRecognizer: DictationRecognizer {
    let settleTimeout: Duration = .milliseconds(600)
    let holdsWordsWhileSettling = false
    private var input: SyntheticWordsInput?

    func begin(format: AVAudioFormat, onUpdate: @escaping @MainActor (DictationUpdate) -> Void) throws -> any DictationAudioInput {
        let input = SyntheticWordsInput(sampleRate: format.sampleRate, onUpdate: onUpdate)
        self.input = input
        return input
    }

    func endAudio() {
        input?.finish()
    }

    func cancel() {
        input?.silence()
        input = nil
    }
}

final class SyntheticWordsInput: DictationAudioInput, @unchecked Sendable {
    static let words = ["synthetic", "test", "audio", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
    private let lock = NSLock()
    private let sampleRate: Double
    private let onUpdate: @MainActor (DictationUpdate) -> Void
    private var frames: Double = 0
    private var spoken = 0
    private var silenced = false

    init(sampleRate: Double, onUpdate: @escaping @MainActor (DictationUpdate) -> Void) {
        self.sampleRate = sampleRate
        self.onUpdate = onUpdate
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        frames += Double(buffer.frameLength)
        let due = min(Self.words.count, Int(frames / sampleRate))
        let changed = due != spoken && !silenced
        spoken = due
        let text = Self.text(count: due)
        lock.unlock()
        guard changed else { return }
        let onUpdate = onUpdate
        Task { @MainActor in onUpdate(.text(text, isFinal: false)) }
    }

    func end() {}

    func finish() {
        lock.lock()
        let text = Self.text(count: spoken)
        let silenced = silenced
        lock.unlock()
        guard !silenced else { return }
        let onUpdate = onUpdate
        Task { @MainActor in onUpdate(.text(text, isFinal: true)) }
    }

    func silence() {
        lock.lock()
        silenced = true
        lock.unlock()
    }

    private static func text(count: Int) -> String {
        words.prefix(count).joined(separator: " ")
    }
}
#endif
