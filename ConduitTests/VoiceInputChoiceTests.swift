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
}
