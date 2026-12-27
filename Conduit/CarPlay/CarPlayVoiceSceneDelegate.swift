//
//  CarPlayVoiceSceneDelegate.swift
//  Conduit
//
//  The scene delegate declared in Info.plist for
//  `CPTemplateApplicationSceneSessionRoleApplication`. Thin by design: every
//  decision lives in CarPlaySceneRouter (the driver's own Hermes or a
//  guest's shared bots), CarPlayVoiceCoordinator and AppState. The non-window
//  `didConnect` variant is used — Conduit is a voice-conversation CarPlay
//  app, not a navigation app.
//

import CarPlay
import UIKit

final class CarPlayVoiceSceneDelegate: NSObject, CPTemplateApplicationSceneDelegate, CPInterfaceControllerDelegate {
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        // UISceneDelegate callbacks run on the main thread.
        MainActor.assumeIsolated {
            interfaceController.delegate = self
            CarPlayMapsHandoff.scene = templateApplicationScene
            // Nobody picks a dashboard on the phone while driving.
            AppStateRuntimeRegistry.shared.appState.releaseLaunchDashboardChoice(for: "CarPlay")
            CarPlaySceneRouter.shared.connect(interfaceController)
        }
    }

    /// Conduit's screen in the car comes back to the front (from Maps, a
    /// podcast app, the car's home screen). The connection may have died
    /// while another app was up (#1060).
    func sceneWillEnterForeground(_ scene: UIScene) {
        MainActor.assumeIsolated {
            CarPlaySceneRouter.shared.sceneWillEnterForeground()
        }
    }

    /// The voice screen coming back from the home refreshes its title.
    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        MainActor.assumeIsolated {
            CarPlaySceneRouter.shared.templateDidAppear(aTemplate)
        }
    }

    /// Forwards template disappearance so the coordinator can end a running
    /// voice session if CarPlay removes the voice template from the stack.
    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        MainActor.assumeIsolated {
            CarPlaySceneRouter.shared.templateDidDisappear(aTemplate)
        }
    }

    /// The phone left the car. The protocol's name is
    /// `didDisconnectInterfaceController:`: a method named like
    /// `didConnect`'s (`didDisconnect:`) is never called, and the call
    /// would keep its audio session after the car is gone.
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        MainActor.assumeIsolated {
            CarPlayMapsHandoff.scene = nil
            CarPlaySceneRouter.shared.disconnect()
        }
    }
}
