import AVFAudio

struct VoiceAudioSessionConfiguration: Equatable {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions
    let outputSampleRate: Double
    let outputChannelCount: AVAudioChannelCount

    static let capture = Self(
        category: .playAndRecord,
        mode: .voiceChat,
        options: [.allowBluetoothHFP, .defaultToSpeaker],
        outputSampleRate: 16_000,
        outputChannelCount: 1
    )

    /// The conversation's policy while a call from Hermes is up in CallKit
    /// (#449): the same as `capture` without `.defaultToSpeaker`. With that
    /// option iOS sends a cleared override to the loudspeaker, not the
    /// earpiece, so a Speaker button could never turn the speaker off.
    /// The call starts on the earpiece, and only a Speaker button moves it:
    /// CallKit's, or the one on Conduit's call screen, which covers
    /// CallKit's while the app is open.
    static let nativeCall = Self(
        category: capture.category,
        mode: capture.mode,
        options: [.allowBluetoothHFP],
        outputSampleRate: capture.outputSampleRate,
        outputChannelCount: capture.outputChannelCount
    )

    /// Output-only policy for standalone speech (Read Aloud, TTS provider
    /// test): `.playback` never claims the microphone, and `.mixWithOthers` +
    /// `.duckOthers` let already-playing media (Spotify, Audible) continue at
    /// reduced volume while Conduit speaks instead of being interrupted.
    /// Ducking ends the moment the session deactivates, so standalone speech
    /// stops affecting other media immediately when it finishes. Deliberately
    /// not `.voiceChat`: these flows never record, and a record category
    /// keeps other media suppressed even while idle.
    /// The sample-rate fields below belong to the capture policy and are
    /// unused by playback; the values mirror the gateway speech stream.
    static let standalonePlayback = Self(
        category: .playback,
        mode: .default,
        options: [.mixWithOthers, .duckOthers],
        outputSampleRate: 24_000,
        outputChannelCount: 1
    )

    /// Standalone speech with no other media playing (#373): the same
    /// output-only `.playback`, but not mixable, so iOS makes Conduit the
    /// Now Playing app and routes lock-screen, Control Center, and headphone
    /// play/pause to Read Aloud. `.spokenAudio` lets navigation prompts pause
    /// the reply rather than talk over it, like a podcast.
    static let standaloneNowPlaying = Self(
        category: .playback,
        mode: .spokenAudio,
        options: [],
        outputSampleRate: 24_000,
        outputChannelCount: 1
    )

    /// A card's audio or video (issue 826): plays with the ringer switch
    /// off and pauses other apps' media as a player does; ending it hands
    /// their audio back.
    static let mediaPlayback = Self(
        category: .playback,
        mode: .default,
        options: [],
        outputSampleRate: 24_000,
        outputChannelCount: 1
    )

    /// Foreground wake phrase listening (#174): records from the microphone
    /// while letting other apps' audio keep playing at full volume. `.default`
    /// rather than `.voiceChat` so no voice processing ducks other media, and
    /// A2DP stays allowed so Bluetooth headphones keep their music route.
    /// HFP is deliberately left out: it would drop headphones to call
    /// quality, so wake listening uses the phone's own microphone.
    /// `.defaultToSpeaker`: without headphones a record category plays out of
    /// the earpiece, and other apps' audio mixed into this session can
    /// follow it there. By default wake does not listen at all while other
    /// apps play (AppState), so this matters when the user keeps it on.
    /// `.allowAirPlay`: a record category has no AirPlay output without
    /// it, so wake starting to listen could take the phone's route off a
    /// Wi-Fi speaker, the likely cause of music there stopping when
    /// Conduit opened (notifier issue 1349; not yet tried on a device).
    /// That may reach a user who never kept wake on over other audio too:
    /// a speaker that plays the stream itself, with the phone as its
    /// remote, may not count as another app playing audio here.
    static let wakeListening = Self(
        category: .playAndRecord,
        mode: .default,
        options: [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay, .defaultToSpeaker],
        outputSampleRate: 16_000,
        outputChannelCount: 1
    )
}
