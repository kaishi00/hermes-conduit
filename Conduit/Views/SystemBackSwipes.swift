//
//  SystemBackSwipes.swift
//  Conduit
//
//  UIKit's own ways off a pushed screen: the navigation stack's edge and
//  content swipes, and iOS 18's zoom dismissals (its leading-edge pan,
//  swipe down and pinch). SwiftUI names none of them, so the views that
//  keep a chat's and a list's navigation bar find them, and the pushed page
//  they belong to, here.
//

import UIKit

enum SystemBackSwipes {
    /// The prefix of the zoom transition's dismissal gestures' names
    /// (`com.apple.UIKit.ZoomInteractiveDismissLeadingEdgePan`, `…SwipeDown`,
    /// `…Pinch`, iOS 26.5 and 27.2).
    static let zoomDismissalPrefix = "com.apple.UIKit.ZoomInteractiveDismiss"

    static func isZoomDismissal(_ name: String?) -> Bool {
        name?.hasPrefix(zoomDismissalPrefix) ?? false
    }

    /// How many times, `retryDelay` apart, a view looks again for a page
    /// the stack doesn't hold yet: about 2 s, past any push.
    static let retries = 40
    static let retryDelay: TimeInterval = 0.05

    /// The controller a view's screen was pushed as: the one whose parent
    /// is the navigation stack.
    @MainActor static func pushedPage(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController, controller.parent is UINavigationController {
                return controller
            }
            responder = next
        }
        return nil
    }

    /// The page's system back swipes: the zoom's dismissals on its view and,
    /// while it's on top, the stack's edge and content swipes.
    @MainActor static func swipes(of page: UIViewController) -> [UIGestureRecognizer] {
        var found = (page.view.gestureRecognizers ?? []).filter { isZoomDismissal($0.name) }
        if let navigation = page.navigationController, navigation.topViewController === page {
            if let edge = navigation.interactivePopGestureRecognizer { found.append(edge) }
            if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer {
                found.append(content)
            }
        }
        return found
    }
}
