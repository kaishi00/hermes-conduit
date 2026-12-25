//
//  WindowInUse.swift
//  Conduit
//
//  Which Conduit window someone is using. With two side by side on an iPad
//  both are foreground active, so a file, a share sheet or a notice opens
//  over the one touched last (issue 5366).
//

import UIKit

@MainActor
enum WindowInUse {
    /// The window touched last (`InteractionIdleTouchRecognizer`).
    private static weak var touched: UIWindowScene?

    static func noteTouch(in window: UIWindow?) {
        guard let scene = window?.windowScene, scene !== touched else { return }
        touched = scene
    }

    static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = choose(from: scenes, touched: touched) { $0.activationState == .foregroundActive }
        return scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
    }

    /// The topmost controller there, for UIKit's own presentations.
    static var topViewController: UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// The one touched last while it's active, else the first active one,
    /// else any.
    static func choose<Scene: AnyObject>(from scenes: [Scene], touched: Scene?, isActive: (Scene) -> Bool) -> Scene? {
        let active = scenes.filter(isActive)
        return active.first { $0 === touched } ?? active.first ?? scenes.first
    }
}
