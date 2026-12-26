import AVFoundation
import XCTest
@testable import Conduit

/// Settings > Voice > Microphone names the microphone chosen in iOS's input
/// picker. Outside a call the route has no input, so the row used to show
/// nothing at all for "Same as System".
///
/// Hosted as an extension of an existing voice-audio test class, as
/// VoiceAudioEngineRecoveryTests is, so the CI planner gets no new class.
/// Expectations read through AppLocalization, as the code does, so a host in
/// another language passes too.
extension VoiceAudioSessionCoordinatorTests {
    private func voice(_ key: String) -> String {
        AppLocalization.string(String.LocalizationValue(key), table: .voice)
    }

    func testInputChoiceNamesSameAsSystemWhenNothingIsPicked() {
        XCTAssertEqual(VoiceAudioRouteNames.inputChoice(preferredInput: nil, micMode: nil), voice("Same as System"))
        XCTAssertEqual(VoiceAudioRouteNames.inputChoice(preferredInput: "", micMode: nil), voice("Same as System"))
    }

    func testInputChoiceNamesThePickedMicrophoneAndAModeOtherThanStandard() {
        XCTAssertEqual(VoiceAudioRouteNames.inputChoice(preferredInput: "AirPods Pro", micMode: nil), "AirPods Pro")
        XCTAssertEqual(
            VoiceAudioRouteNames.inputChoice(preferredInput: "AirPods Pro", micMode: "Voice Isolation"),
            "AirPods Pro · Voice Isolation"
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.inputChoice(preferredInput: nil, micMode: "Wide Spectrum"),
            "\(voice("Same as System")) · Wide Spectrum"
        )
    }

    func testMicModeNameLeavesStandardOut() {
        XCTAssertNil(VoiceAudioRouteNames.micModeName(.standard))
        XCTAssertEqual(VoiceAudioRouteNames.micModeName(.voiceIsolation), voice("Voice Isolation"))
        XCTAssertEqual(VoiceAudioRouteNames.micModeName(.wideSpectrum), voice("Wide Spectrum"))
    }

    /// Issue #5185: when AVAudioSession reports a raw port identifier such as
    /// `"MicrophoneBuiltIn"` (seen on the iOS simulator), the mic chip and
    /// Settings row show a friendly localized label instead of the raw ID,
    /// while leaving real iOS port names untouched.
    func testDisplayNameNormalizesRawBuiltInPortIdentifierAndKeepsRealNames() {
        XCTAssertEqual(
            VoiceAudioRouteNames.displayName(portName: AVAudioSession.Port.builtInMic.rawValue, portType: .builtInMic),
            voice("Microphone")
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.displayName(portName: "MicrophoneBuiltIn"),
            voice("Microphone")
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.displayName(portName: AVAudioSession.Port.headsetMic.rawValue, portType: .headsetMic),
            voice("Microphone")
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.displayName(portName: "iPhone Microphone", portType: .builtInMic),
            "iPhone Microphone"
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.displayName(portName: "AirPods Pro", portType: .bluetoothHFP),
            "AirPods Pro"
        )
        XCTAssertNil(VoiceAudioRouteNames.displayName(portName: "   "))
        XCTAssertEqual(
            VoiceAudioRouteNames.inputChoice(preferredInput: "MicrophoneBuiltIn", micMode: nil),
            voice("Microphone")
        )
        XCTAssertEqual(
            VoiceAudioRouteNames.inputChoice(preferredInput: "MicrophoneBuiltIn", micMode: "Voice Isolation"),
            "\(voice("Microphone")) · Voice Isolation"
        )
    }
}
