#if DEBUG
import ObjectiveC
import UIKit

/// A stored window background picture for driving Settings > Appearance >
/// Window background in the full app on a simulator (issue 4071), without
/// picking through the system photo picker: that needs photos in the
/// simulator's library, which a fresh hosted simulator doesn't promise. DEBUG
/// only, and only with `CONDUIT_UITEST=1` and
/// `-CONDUIT_UI_TEST_WINDOW_BACKGROUND_PICTURE`.
///
/// The picture is tall and large on purpose: a photo laid out at its own
/// size is what spilled out of the card's preview and took its taps (#4058).
/// It goes through the store's real `keepPicture`, as a picked photo does.
@MainActor
enum WindowBackgroundUITestFixture {
    static let argument = "-CONDUIT_UI_TEST_WINDOW_BACKGROUND_PICTURE"
    static let pictureName = "Tall test photo"
    static let pictureSize = CGSize(width: 1200, height: 2600)

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["CONDUIT_UITEST"] == "1"
            && ProcessInfo.processInfo.arguments.contains(argument)
    }

    /// Sets the Everywhere background to the tall picture; a bot's own picks are dropped so the Everywhere pick is the one shown and edited.
    static func seedIfEnabled(store: ConduitBackgroundStore = .shared) {
        guard isEnabled else { return }
        W115Probe.install()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: pictureSize, format: format).image { context in
            UIColor(red: 0.18, green: 0.32, blue: 0.52, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: pictureSize))
            UIColor(red: 0.85, green: 0.62, blue: 0.30, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: pictureSize.height / 2, width: pictureSize.width, height: pictureSize.height / 2))
        }
        var picture: ConduitBackground.PicturePick
        do {
            guard let data = photo.jpegData(compressionQuality: 0.8) else { throw ConduitBackgroundStore.PictureRefusal.decode }
            picture = try store.keepPicture(data, name: pictureName)
        } catch {
            // Said here, so a test that finds no picture shows the seed failed, not the taps.
            assertionFailure("WindowBackgroundUITestFixture: the test picture wasn't kept (\(error))")
            return
        }
        for dashboard in store.bots.keys {
            guard let id = UUID(uuidString: dashboard) else { continue }
            store.forgetDashboard(id)
        }
        let replaced = store.everywhere.picture.v
        var background = ConduitBackground.glow
        picture.dim = background.picture.dim
        picture.blur = background.picture.blur
        background.picture = picture
        background.kind = .picture
        store.saveEverywhere(background)
        if replaced > 0 { store.removePicture(replaced) }
    }
}

/// check/ branch only: what the app gets of each touch. It only writes down;
/// it changes no touch and no view.
@MainActor
enum W115Probe {
    static let path = "/private/tmp/w115-probe.log"
    private static var installed = false
    private static var isOn: Bool { ProcessInfo.processInfo.environment["W115_PROBE"] == "1" }

    static func note(_ line: String) {
        guard isOn else { return }
        let text = String(format: "%.3f ", Date().timeIntervalSince1970) + line + "\n"
        guard let data = text.data(using: .utf8) else { return }
        if let file = FileHandle(forWritingAtPath: path) {
            file.seekToEndOfFile()
            file.write(data)
            file.closeFile()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    static func install() {
        guard isOn, !installed else { return }
        installed = true
        guard let old = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let new = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.w115_sendEvent(_:))) else { return }
        method_exchangeImplementations(old, new)
        note("installed")
    }

    private static func presented(by window: UIWindow) -> String {
        guard let shown = window.rootViewController?.presentedViewController else { return "none" }
        let name = String(String(describing: type(of: shown)).prefix(50))
        return shown.isBeingDismissed ? name + "(leaving)" : name
    }

    static func describe(_ touch: UITouch) -> String {
        let window = touch.window
        let at = touch.location(in: window)
        var chain: [String] = []
        var view = touch.view
        while let one = view, chain.count < 5 { chain.append(String(describing: type(of: one)).prefix(48) + (one.isUserInteractionEnabled ? "" : "(off)")); view = one.superview }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).map { one in
            "\(type(of: one)) key \(one.isKeyWindow) hidden \(one.isHidden) on \(one.isUserInteractionEnabled) root \(one.rootViewController?.view.isUserInteractionEnabled ?? false) presents \(presented(by: one))"
        }
        var control = ""
        if let segments = touch.view as? UISegmentedControl {
            control = " segments selected \(segments.selectedSegmentIndex) enabled \(segments.isEnabled) frame \(segments.convert(segments.bounds, to: nil).integral)"
        }
        let recognizers = (touch.gestureRecognizers ?? []).map { "\(type(of: $0)):\($0.state.rawValue)" }.prefix(12)
        return "touch \(touch.phase.rawValue) at \(Int(at.x)),\(Int(at.y)) view \(chain)\(control) recognizers \(Array(recognizers)) windows \(windows)"
    }
}

extension UIApplication {
    @objc func w115_sendEvent(_ event: UIEvent) {
        let touches = (event.type == .touches ? event.allTouches : nil)?.filter { $0.phase == .began || $0.phase == .ended || $0.phase == .cancelled } ?? []
        for touch in touches { W115Probe.note("before " + W115Probe.describe(touch)) }
        w115_sendEvent(event)
        for touch in touches where touch.phase != .began { W115Probe.note("after " + W115Probe.describe(touch)) }
    }
}
#endif
