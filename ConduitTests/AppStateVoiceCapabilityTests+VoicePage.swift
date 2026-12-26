import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// Voice settings' page when the profile or dashboard changes under it.
@MainActor
extension AppStateVoiceCapabilityTests {
    /// The voice picker under the page's own key, as SettingsView draws it:
    /// each owner's page saves through its own closure.
    private struct VoicePage: View {
        let owner: String
        let voice: String
        let save: (_ owner: String, _ voice: String) -> Void

        var body: some View {
            VStack {
                GPTLiveVoicePicker(voice: voice, choices: [(id: "", title: "Default")]) { save(owner, $0) }
            }
            .id(owner)
        }
    }

    /// Issue 5333: a custom voice's ID typed on one dashboard and not yet
    /// saved goes to that dashboard's page as the page ends, never to the
    /// next one's. SettingsView's guard then compares the dashboard that
    /// page opened on with the one in use, and drops it. The page's key
    /// (the snapshot's id) is what ends it with its own closure.
    func testAVoiceTypedWhenThePageChangesOwnerIsSavedByThePageItWasTypedOn() async throws {
        var saves: [String] = []
        let save: (String, String) -> Void = { owner, voice in saves.append("\(owner): \(voice)") }
        let host = UIHostingController(rootView: VoicePage(owner: "first", voice: "voice_old", save: save))
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 400)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func field(in view: UIView) -> UITextField? {
            if let field = view as? UITextField { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        func settle(until condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline {
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        await settle { field(in: host.view)?.text == "voice_old" }
        let typing = try XCTUnwrap(field(in: host.view))
        typing.text = "voice_typed"
        typing.sendActions(for: .editingChanged)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(saves, [], "nothing is saved while it's typed")

        host.rootView = VoicePage(owner: "second", voice: "", save: save)
        await settle { !saves.isEmpty }
        XCTAssertEqual(saves, ["first: voice_typed"])
    }
}
