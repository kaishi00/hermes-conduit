//
//  ShareDraftModel.swift
//  ConduitShareExtension
//
//  What the share sheet shows and does: read the share into a staging
//  folder, pick where it goes, then write the draft for Conduit.
//

import Foundation
import UserNotifications

@MainActor
final class ShareDraftModel: ObservableObject {
    enum Outcome { case saved, cancelled }

    enum Phase: Equatable {
        case collecting
        case ready
        case saving
        case saved
        case failed(String)
    }

    @Published private(set) var phase: Phase = .collecting
    @Published private(set) var collection = ShareDraftCollection(text: "", attachments: [], problems: [])
    @Published private(set) var workspaceID: WidgetWorkspaceID?
    @Published var target: ShareDraftTarget = .newChat
    /// What Hermes should do with it: chat about it (the draft waits in
    /// the composer), or sort it out or remember it (sent in a new chat
    /// once Conduit opens).
    @Published var action: ShareDraftAction = .chat
    /// The shared bot it goes to (guest access) instead of one's own Hermes.
    @Published private(set) var guest: ShareDraftGuest?
    /// Whether a notification will take the user back to Conduit.
    @Published private(set) var notifiesWhenSaved = false
    var onFinish: ((Outcome) -> Void)?

    let snapshot: WidgetSnapshot?
    /// The bots other people share with this device.
    let guests: [SharedBotListing]
    /// Whether to offer one's own Hermes: not on a device that only uses shared bots.
    let offersHermes: Bool
    let fileByteLimit: Int64
    let composerLimitMegabytes: Int?
    private let inbox: ShareDraftInbox?
    private var staging: ShareDraftStagingFolder?

    init(snapshot: WidgetSnapshot?, inbox: ShareDraftInbox?, composerLimitMegabytes: Int?,
         guests: [SharedBotListing] = [], hasDashboard: Bool = true, appLanguage: String? = nil) {
        self.snapshot = snapshot
        self.guests = guests
        offersHermes = hasDashboard || guests.isEmpty
        self.inbox = inbox
        self.composerLimitMegabytes = composerLimitMegabytes
        fileByteLimit = ShareDraftLimits.fileByteLimit(composerMegabytes: composerLimitMegabytes)
        AppLocalization.adopt(appLanguage: snapshot?.appLanguage ?? appLanguage)
        if !offersHermes { guest = guests.first?.guest }
        let workspaces = snapshot?.workspaces ?? []
        if let current = snapshot?.currentWorkspaceID, workspaces.contains(where: { $0.id == current }) {
            workspaceID = current
        } else {
            workspaceID = workspaces.first?.id
        }
    }

    var workspaces: [WidgetWorkspaceSnapshot] { snapshot?.workspaces ?? [] }
    var workspace: WidgetWorkspaceSnapshot? { workspaces.first { $0.id == workspaceID } }
    var chats: [WidgetConversationChoice] { workspace?.choices ?? [] }

    func selectWorkspace(_ id: WidgetWorkspaceID) {
        guard id != workspaceID else { return }
        workspaceID = id
        guest = nil
        // A chat from the other workspace can't come along.
        target = .newChat
    }

    /// One's own Hermes: a new chat or a recent one.
    func select(_ target: ShareDraftTarget) {
        guest = nil
        self.target = target
    }

    /// A shared bot, which gets a draft in a new chat: Sort it out and
    /// Remember it are for one's own Hermes.
    func select(_ guest: ShareDraftGuest) {
        self.guest = guest
        action = .chat
    }

    var owners: [GuestShareOwner] { GuestShareOwner.groups(guests) }

    deinit {
        if let staging { inbox?.discard(staging) }
    }

    func collect(_ items: [NSExtensionItem]) async {
        guard !Task.isCancelled else { return }
        guard let inbox else {
            phase = .failed(AppLocalization.string("Conduit can't keep shared drafts on this device."))
            return
        }
        let staging: ShareDraftStagingFolder
        do {
            staging = try inbox.beginStaging()
        } catch {
            phase = .failed(AppLocalization.string("Conduit couldn't save the draft. Share it again."))
            return
        }
        self.staging = staging
        let collected = await ShareDraftCollector(staging: staging, fileByteLimit: fileByteLimit).collect(items)
        if Task.isCancelled {
            discardStaging()
            return
        }
        // Known before Add can be tapped. Quiet (provisional) notifications
        // show no banner to tap, so they aren't promised.
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if Task.isCancelled {
            discardStaging()
            return
        }
        notifiesWhenSaved = settings.authorizationStatus == .authorized
        collection = collected
        if collected.isEmpty {
            discardStaging()
            phase = .failed(AppLocalization.string("There's nothing here Conduit can add to a chat."))
        } else {
            phase = .ready
        }
    }

    func save() {
        guard phase == .ready, let inbox, let staging else { return }
        phase = .saving
        let envelope = ShareDraftEnvelope(
            createdAt: Date(),
            workspace: guest == nil ? workspace?.id : nil,
            target: guest != nil || workspace == nil || action.sendsOnPickup ? .newChat : target,
            text: collection.text,
            attachments: collection.attachments,
            action: action,
            guest: guest
        )
        do {
            try inbox.commit(envelope, from: staging)
        } catch {
            discardStaging()
            phase = .failed(AppLocalization.string("Conduit couldn't save the draft. Share it again."))
            return
        }
        self.staging = nil
        // A Conduit already on screen (side by side on iPad) picks it up now.
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(ShareDraftInbox.stagedNotificationName as CFString),
            nil, nil, true
        )
        if notifiesWhenSaved {
            Task { [weak self] in
                await self?.postReadyNotification(for: envelope)
                self?.phase = .saved
            }
        } else {
            phase = .saved
        }
    }

    func done() {
        onFinish?(.saved)
    }

    func discardStaging() {
        if let staging { inbox?.discard(staging) }
        staging = nil
    }

    func cancel() {
        discardStaging()
        onFinish?(.cancelled)
    }

    /// Tapping it brings Conduit to the front, which picks up the draft:
    /// the notification itself carries nothing but its id.
    private func postReadyNotification(for envelope: ShareDraftEnvelope) async {
        let content = UNMutableNotificationContent()
        if envelope.action.sendsOnPickup {
            content.title = AppLocalization.string("Ready to send in Conduit")
            content.body = AppLocalization.string("Tap to open Conduit, which sends it to Hermes.")
        } else {
            content.title = AppLocalization.string("Draft ready in Conduit")
            content.body = AppLocalization.string("Tap to review it before you send it.")
        }
        content.threadIdentifier = "conduit.share-draft"
        let request = UNNotificationRequest(
            identifier: ShareDraftInbox.notificationIdentifierPrefix + envelope.id.uuidString,
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }
}

extension ShareDraftProblem {
    /// What the share sheet says about it. A file over the share's own
    /// maximum may still fit the composer's higher limit; one over the
    /// composer's limit needs that limit raised.
    func message(composerLimitMegabytes: Int?) -> String {
        switch self {
        case .fileTooLarge(let name, let limitBytes):
            let limit = ByteCountFormatter.string(fromByteCount: limitBytes, countStyle: .binary)
            let tooLarge = AppLocalization.string("\(name) is larger than the \(limit) a shared file can be.")
            let composerTakesMore = (composerLimitMegabytes ?? ShareDraftLimits.defaultFileMegabytes) > ShareDraftLimits.maximumFileMegabytes
            return tooLarge + " " + (composerTakesMore
                ? AppLocalization.string("Attach it from Conduit instead.")
                : AppLocalization.string("You can raise the limit in Conduit's Settings › Chat."))
        case .totalTooLarge(let name, let limitBytes):
            let limit = ByteCountFormatter.string(fromByteCount: limitBytes, countStyle: .binary)
            return AppLocalization.string("\(name) was left out: one share can carry \(limit) in all.")
        case .tooManyFiles(let droppedCount, let limitCount):
            return AppLocalization.string("\(droppedCount) more files were left out.") + " "
                + AppLocalization.string("One share can carry \(limitCount) files.")
        case .textTruncated(let limitCount):
            return AppLocalization.string("The text was cut to its first \(limitCount) characters.")
        case .unreadable(let name, let reason):
            // The system's own words, already in the phone's language, so
            // one try on a device shows which step failed (issue 1747).
            let line = AppLocalization.string("\(name) couldn't be read.")
            guard let reason, !reason.isEmpty else { return line }
            return line + "\n" + reason
        }
    }
}
