//
//  WindowInUse.swift
//  Conduit
//
//  Which Conduit window someone is using. With two side by side on an iPad
//  both are foreground active, so a file, a share sheet or a notice opens
//  over the one touched last (issue 5366). What belongs to the main window
//  (its sheets, the keyboard's commands) asks that one, never a chat's.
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

    /// The main window's scene (RootView), not a chat's own window's.
    private static weak var main: UIWindowScene?

    /// The first one keeps it while it's connected, as RootView's claim does:
    /// a second main window closes itself.
    static func noteMain(_ window: UIWindow) {
        guard main == nil || main?.activationState == .unattached else { return }
        main = window.windowScene
    }

    static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        return keyWindow(of: choose(from: scenes, touched: touched) { $0.activationState == .foregroundActive })
    }

    /// The main window, or the one in use before there is one.
    static var mainWindow: UIWindow? { keyWindow(of: main) ?? window }

    /// The topmost controller of the window in use, for UIKit's own
    /// presentations.
    static var topViewController: UIViewController? { top(of: window) }

    /// The main window's topmost controller.
    static var mainTopViewController: UIViewController? { top(of: mainWindow) }

    private static func keyWindow(of scene: UIWindowScene?) -> UIWindow? {
        scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
    }

    private static func top(of window: UIWindow?) -> UIViewController? {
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
