import CoreLocation
import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// Unit tests covering PR B UX & accessibility polish:
/// `SheetAboveAll` environment propagation and UIKit dismissal gating,
/// `StreamingText` timer gating, `AnyTransition.conduitSlide`, and
/// `Color.conduitAttention` contrast.
final class UXAccessibilityPolishTests: XCTestCase {

    // MARK: - SheetAboveAll

    @MainActor
    func testSheetAboveAllHostingControllerIgnoresDisappearWhileStillPresented() {
        var dismissCount = 0
        let controller = SheetAboveAllHostingController(rootView: Text(verbatim: "Test")) {
            dismissCount += 1
        }
        // Simulates a child NavigationLink push or nested modal covering the
        // sheet: not being dismissed and still has a presenter.
        controller.handleDismissalIfGone(isBeingDismissed: false, hasPresenter: true)
        XCTAssertEqual(dismissCount, 0)
    }

    @MainActor
    func testSheetAboveAllHostingControllerFiresDismissOnceWhenBeingDismissed() {
        var dismissCount = 0
        let controller = SheetAboveAllHostingController(rootView: Text(verbatim: "Test")) {
            dismissCount += 1
        }
        controller.handleDismissalIfGone(isBeingDismissed: true, hasPresenter: true)
        // A second lifecycle callback (e.g. viewDidDisappear after
        // presentationControllerDidDismiss) must not double-notify.
        controller.handleDismissalIfGone(isBeingDismissed: false, hasPresenter: false)
        XCTAssertEqual(dismissCount, 1)
    }

    @MainActor
    func testSheetAboveAllHostingControllerFiresDismissWhenPresenterCleared() {
        var dismissCount = 0
        let controller = SheetAboveAllHostingController(rootView: Text(verbatim: "Test")) {
            dismissCount += 1
        }
        controller.handleDismissalIfGone(isBeingDismissed: false, hasPresenter: false)
        XCTAssertEqual(dismissCount, 1)
    }

    @MainActor
    func testSheetAboveAllEnvironmentPropagatesToBoxAndUpdates() {
        let initialOwner = ConduitBackgroundOwner(dashboard: UUID(), profile: "hermes")
        let systemEnv = SheetAboveAllEnvironment(
            locale: Locale(identifier: "fr_FR"),
            preferredColorScheme: nil,
            conduitAccent: .preset(.blue),
            conduitBackgroundOwner: initialOwner
        )
        XCTAssertEqual(systemEnv.userInterfaceStyle, .unspecified)
        let box = SheetAboveAllEnvironmentBox(systemEnv)
        XCTAssertEqual(box.environment, systemEnv)

        let darkEnv = SheetAboveAllEnvironment(
            locale: Locale(identifier: "en_US"),
            preferredColorScheme: .dark,
            conduitAccent: .preset(.teal),
            conduitBackgroundOwner: nil
        )
        XCTAssertEqual(darkEnv.userInterfaceStyle, .dark)
        box.environment = darkEnv
        XCTAssertEqual(box.environment, darkEnv)
        XCTAssertNotEqual(systemEnv, darkEnv)

        let lightEnv = SheetAboveAllEnvironment(
            locale: Locale(identifier: "en_US"),
            preferredColorScheme: .light,
            conduitAccent: .preset(.amber),
            conduitBackgroundOwner: nil
        )
        XCTAssertEqual(lightEnv.userInterfaceStyle, .light)
    }

    @MainActor
    func testSheetAboveAllHostCloseClearsRouteDecision() {
        let host = SheetAboveAllHost()
        _ = host.route(for: AnyHashable("invite-1"))
        XCTAssertNotNil(host.decided)
        host.close()
        XCTAssertNil(host.decided)
        XCTAssertNil(host.shownID)
    }

    @MainActor
    func testSheetAboveAllHostKeepsRetainedSheetsConnectedToEnvironmentUpdatesUntilDismissed() async {
        let host = SheetAboveAllHost()
        let initial = SheetAboveAllEnvironment(
            locale: Locale(identifier: "en_US"),
            preferredColorScheme: nil,
            conduitAccent: .preset(.amber),
            conduitBackgroundOwner: nil
        )
        let updated = SheetAboveAllEnvironment(
            locale: Locale(identifier: "fr_FR"),
            preferredColorScheme: .dark,
            conduitAccent: .preset(.blue),
            conduitBackgroundOwner: ConduitBackgroundOwner(dashboard: UUID(), profile: "hermes")
        )
        let box = SheetAboveAllEnvironmentBox(initial)
        let token = UUID()

        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        }
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
        }

        let retained = SheetAboveAllHostingController(rootView: Text(verbatim: "Retained")) {
            host.unregisterLiveSheet(token: token)
        }
        let upperModal = UIViewController()
        await withCheckedContinuation { continuation in
            root.present(retained, animated: false) { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            retained.present(upperModal, animated: false) { continuation.resume() }
        }

        host.registerLiveSheet(
            token: token,
            controller: retained,
            environmentBox: box,
            asCurrentFor: AnyHashable("retained-invite")
        )
        XCTAssertEqual(host.trackedSheetCount, 1)
        XCTAssertNotNil(retained.presentingViewController)
        XCTAssertTrue(retained.presentedViewController === upperModal)

        // Closing the host's route must leave the lower controller presented
        // while a second modal sits above it, and keep it connected to
        // environment updates until it actually dismisses.
        host.close()
        XCTAssertNil(host.shownID)
        XCTAssertNotNil(retained.presentingViewController, "Controller beneath another modal must stay presented on close()")
        XCTAssertEqual(host.trackedSheetCount, 1)

        host.updateEnvironment(updated)
        XCTAssertEqual(box.environment, updated)
        XCTAssertEqual(retained.overrideUserInterfaceStyle, .dark)

        // Actual dismissal removes the live sheet from tracking.
        retained.handleDismissalIfGone(isBeingDismissed: true, hasPresenter: false)
        XCTAssertEqual(host.trackedSheetCount, 0)
    }

    // MARK: - StreamingText

    func testStreamingTextTimerDoesNotTickUnderReduceMotionOrIdle() {
        XCTAssertFalse(StreamingText.shouldTickTimer(reduceMotion: true, isAnimating: true))
        XCTAssertFalse(StreamingText.shouldTickTimer(reduceMotion: true, isAnimating: false))
        XCTAssertFalse(StreamingText.shouldTickTimer(reduceMotion: false, isAnimating: false))
        XCTAssertTrue(StreamingText.shouldTickTimer(reduceMotion: false, isAnimating: true))
    }

    func testStreamingTextRevealTaskIDChangesOnStreamCompletionWhileDraining() {
        let streaming = StreamingText.revealTaskID(reduceMotion: false, isAnimating: true, active: true)
        let draining = StreamingText.revealTaskID(reduceMotion: false, isAnimating: true, active: false)
        let idle = StreamingText.revealTaskID(reduceMotion: false, isAnimating: false, active: false)

        XCTAssertTrue(streaming.shouldTick)
        XCTAssertTrue(draining.shouldTick)
        XCTAssertNotEqual(streaming, draining, "Flipping active true->false must restart the reveal task for fast drain")
        XCTAssertFalse(idle.shouldTick)
        XCTAssertNotEqual(draining, idle)
    }

    // MARK: - Reduce Motion Transition

    func testConduitSlideBuildsTransitionsForBothMotionModes() {
        _ = AnyTransition.conduitSlide(edge: .bottom, reduceMotion: false)
        _ = AnyTransition.conduitSlide(edge: .bottom, reduceMotion: true)
        _ = AnyTransition.conduitSlide(edge: .top, reduceMotion: true)
        _ = AnyTransition.conduitSlide(edge: .trailing, reduceMotion: false)
    }

    // MARK: - RichMapSnapshot Cache Key

    @MainActor
    func testRichMapSnapshotCacheKeySeparatesAccents() {
        let coords = [CLLocationCoordinate2D(latitude: 45.5017, longitude: -73.5673)]
        let size = CGSize(width: 320, height: 180)
        let amberKey = RichMapSnapshot.cacheKey(
            coordinates: coords, route: nil, size: size, dark: false, accentKey: ConduitAccent.preset(.amber).rawValue
        )
        let blueKey = RichMapSnapshot.cacheKey(
            coordinates: coords, route: nil, size: size, dark: false, accentKey: ConduitAccent.preset(.blue).rawValue
        )
        XCTAssertNotEqual(amberKey, blueKey)
        XCTAssertTrue(amberKey.hasSuffix("|amber"))
        XCTAssertTrue(blueKey.hasSuffix("|blue"))
    }

    // MARK: - Light Mode Contrast

    func testConduitAttentionContrastExceedsRawOrangeInLightModeAndStaysHighInDarkMode() {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

        let attentionLight = UIColor(Color.conduitAttention).resolvedColor(with: lightTraits)
        let attentionDark = UIColor(Color.conduitAttention).resolvedColor(with: darkTraits)
        let rawOrangeLight = UIColor.systemOrange.resolvedColor(with: lightTraits)

        let white = UIColor.white
        let groupedLightBg = UIColor.systemGroupedBackground.resolvedColor(with: lightTraits)
        let darkBg = UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1)

        let attentionLightRatio = Self.contrastRatio(attentionLight, against: white)
        let attentionGroupedLightRatio = Self.contrastRatio(attentionLight, against: groupedLightBg)
        let rawOrangeLightRatio = Self.contrastRatio(rawOrangeLight, against: white)
        let attentionDarkRatio = Self.contrastRatio(attentionDark, against: darkBg)

        XCTAssertGreaterThan(attentionLightRatio, rawOrangeLightRatio)
        XCTAssertGreaterThanOrEqual(attentionLightRatio, 4.5)
        XCTAssertGreaterThanOrEqual(attentionGroupedLightRatio, 4.5)
        XCTAssertGreaterThanOrEqual(attentionDarkRatio, 8.0)
    }

    func testNeedsYouCountBadgeForegroundContrastMeetsWCAGAAInBothColorSchemes() {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

        let lightFill = UIColor(Color.conduitAttention).resolvedColor(with: lightTraits)
        let darkFill = UIColor(Color.conduitAttention).resolvedColor(with: darkTraits)
        let lightText = UIColor(NeedsYouCountBadge.foregroundColor(for: .light)).resolvedColor(with: lightTraits)
        let darkText = UIColor(NeedsYouCountBadge.foregroundColor(for: .dark)).resolvedColor(with: darkTraits)

        let lightRatio = Self.contrastRatio(lightText, against: lightFill)
        let darkRatio = Self.contrastRatio(darkText, against: darkFill)

        XCTAssertGreaterThanOrEqual(lightRatio, 4.5, "Light-mode NeedsYouCountBadge contrast must meet WCAG AA (4.5:1)")
        XCTAssertGreaterThanOrEqual(darkRatio, 4.5, "Dark-mode NeedsYouCountBadge contrast must meet WCAG AA (4.5:1)")
    }

    private static func relativeLuminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func linearize(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    private static func contrastRatio(_ fg: UIColor, against bg: UIColor) -> Double {
        let l1 = relativeLuminance(fg)
        let l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
