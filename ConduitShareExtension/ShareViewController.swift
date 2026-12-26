//
//  ShareViewController.swift
//  ConduitShareExtension
//
//  Conduit's entry in the share sheet (#812). It reads what was shared,
//  lets the user pick what Hermes should do and a recent chat or a new one,
//  and leaves a draft in the App Group for Conduit to show in that chat's
//  composer, or, for Sort it out and Remember it, to send in a new chat. A
//  bot someone shares with this device can be picked instead. It
//  never talks to Hermes itself and holds no credentials.
//
//  A share extension can't open its app: NSExtensionContext.open(_:) is
//  only honoured for Today and iMessage extensions, and UIApplication isn't
//  available here. So the draft waits for Conduit's next time on screen,
//  the sheet says so, and, when Conduit may notify, a notification takes
//  the user there in one tap.
//

import SwiftUI
import UIKit
import UserNotifications

final class ShareViewController: UIViewController {
    private var model: ShareDraftModel?
    private var collectTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareDraftModel(
            snapshot: WidgetSnapshotStore.production?.read(),
            inbox: ShareDraftInbox.production,
            composerLimitMegabytes: ShareDraftSettings.composerLimit(),
            guests: GuestShareTargets.read(),
            hasDashboard: ShareDraftSettings.hasDashboard(),
            appLanguage: ShareDraftSettings.appLanguage()
        )
        model.onFinish = { [weak self] outcome in self?.finish(outcome) }
        self.model = model
        let host = UIHostingController(rootView: ShareDraftSheet(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        collectTask = Task { [weak model] in
            await model?.collect(items)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            collectTask?.cancel()
            collectTask = nil
            model?.discardStaging()
        }
    }

    private func finish(_ outcome: ShareDraftModel.Outcome) {
        collectTask?.cancel()
        collectTask = nil
        switch outcome {
        case .saved:
            extensionContext?.completeRequest(returningItems: nil)
        case .cancelled:
            model?.discardStaging()
            extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        }
    }
}
