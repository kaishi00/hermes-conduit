#if DEBUG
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
#endif
