import UserNotifications
import WidgetKit

/// Decrypts end-to-end encrypted Conduit notifications on the iPhone (#431).
///
/// The relay sends encrypted pushes with the generic copy for their type and
/// `mutable-content`, so iOS hands them here first. Every encrypted push is
/// rewritten in the App Language (#1144): a push that verifies gets its real
/// title, profile and body with Show in notifications on Full previews
/// (NotificationCopy), its chat's title and profile over the generic body
/// with Chat names (#1415), and the generic copy for its type otherwise. Anything that doesn't
/// verify, is a replay, or is plaintext for a pairing that has a key shows
/// only the generic copy and loses its routing data, so tapping it routes
/// nowhere. A group room's replies replace each other (one notification per
/// room, issue 2064). A verified push from a bot with a picture shows that
/// picture instead of Conduit's icon (NotificationSenderPicture), and every
/// push that makes a sound plays the one picked in Settings (NotificationSound). Conduit itself re-verifies the envelope on tap; nothing this
/// extension writes into the notification is trusted on its own.
final class NotificationService: UNNotificationServiceExtension {
    // didReceive and serviceExtensionTimeWillExpire may run on different
    // threads; the lock makes sure the handler is called exactly once.
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var fallback: UNMutableNotificationContent?
    private static let senderPictureTimeout: TimeInterval = 4

    private var isPending: Bool {
        lock.withLock { contentHandler != nil }
    }

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { self.contentHandler = contentHandler }
        AppLocalization.adopt(appLanguage: NotificationSharedSettings.appLanguage)
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            // Never seen: with no copy to strip, only generic text goes out.
            deliver(Self.generic(UNMutableNotificationContent(), type: nil))
            return
        }
        // Only this extension writes the chat note, on a push it verified
        // (or a keyless pairing's room push): one the push arrived with is
        // dropped on every path.
        content.userInfo.removeValue(forKey: ReadChatHint.userInfoKey)
        let userInfo = content.userInfo
        let type = (NotificationE2E.routingStub(userInfo)?["type"] as? String)
        // Prepared up front so a timeout delivers generic text. It takes the
        // chat note once the push verifies; a keyless room push replaces it.
        let prepared = Self.generic(content.mutableCopy() as? UNMutableNotificationContent ?? content, type: type)
        lock.withLock { fallback = prepared }

        switch NotificationE2E.evaluate(
            userInfo,
            records: KeychainE2EKeyStore().records(),
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        ) {
        case .legacy:
            let routing = NotificationE2E.plaintextRouting(userInfo)
            // Reject and Review on an approval: a plaintext push never
            // carries the command Approve would need (issue 3548).
            if let category = ApprovalNotifications.category(
                type: type, decision: routing["decision"] as? [String: Any], verified: false, showsPreviews: false
            ) {
                content.categoryIdentifier = category
            }
            // A keyless pairing's room push keeps one per room too (issue
            // 2064), noted like a verified one: the note only clears, and
            // replaces only another keyless push of the room. A question's
            // clarify request travels into the note for waiting clears.
            let legacyDecision = routing["decision"] as? [String: Any]
            let legacyRequestID = (legacyDecision?["request_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let note = ReadChatHint.note(routing, plaintext: true, decisionRequestID: legacyRequestID)
            if let thread = ReadChatHint.roomThread(note) {
                content.userInfo[ReadChatHint.userInfoKey] = note
                // A lookup that stalls still delivers it as a keyless push
                // always went out: routable, and replaced by the room's next.
                lock.withLock { fallback = content }
                deliverInRoom(content, note: note, thread: thread, request: request)
                return
            }
            deliver(content)
        case .untrusted(let type):
            deliver(Self.generic(content, type: type))
        case .verified(let verified):
            // A question's clarify request id, for waiting clears that name it.
            let decision = verified.content["decision"] as? [String: Any]
            let decisionRequestID = (decision?["request_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Which chat this is, for Conduit to clear it once that chat is read.
            let isPulse = PulseNotifications.isPulse(titleLabel: verified.content["title_label"] as? String)
            let note = ReadChatHint.note(verified.routingPayload, decisionRequestID: decisionRequestID, pulse: isPulse)
            lock.withLock {
                if let noted = fallback?.mutableCopy() as? UNMutableNotificationContent {
                    noted.userInfo[ReadChatHint.userInfoKey] = note
                    fallback = noted
                }
            }
            guard E2ESeenStore.shared.insert(verified.envelope.replayKey, namespace: "delivered") else {
                // A second copy: generic and routing nowhere, but it clears with its chat.
                // Not counted: nothing new arrived in the chat.
                let copy = Self.generic(content, type: verified.type)
                copy.userInfo[ReadChatHint.userInfoKey] = note
                deliver(copy, counting: false)
                return
            }
            // How many of Pulse's cards are urgent or due with this one, for
            // the app icon's number (notifier issue 2086).
            if isPulse, let due = verified.content["pulse_due"] as? Int {
                AppIconBadge.notePulseDue(due, dashboardID: verified.record.dashboardID)
            }
            // The main bot by the name Conduit gives it on the push's dashboard.
            let named = NotificationCopy.named(verified.content, mainName: NotificationCopy.mainName(
                dashboardID: verified.record.dashboardID,
                activeDashboardID: NotificationSharedSettings.activeDashboardID,
                names: NotificationSharedSettings.mainProfileNames
            ))
            // The generic copy names the bot, which the relay can't read (issue 2540).
            let generic = NotificationCopy.generic(for: verified.type, name: NotificationCopy.botName(named))
            content.title = generic.title
            content.subtitle = ""
            content.body = generic.body
            if NotificationSharedSettings.showPreviews {
                let preview = NotificationCopy.preview(named)
                if let title = preview.title { content.title = title }
                if let subtitle = preview.subtitle { content.subtitle = subtitle }
                if let body = preview.body { content.body = body }
            } else if NotificationSharedSettings.showChatNames {
                let names = NotificationCopy.chatNames(named)
                if let title = names.title { content.title = title }
                if let subtitle = names.subtitle { content.subtitle = subtitle }
            }
            content.userInfo[ReadChatHint.userInfoKey] = note
            // Approve (with the command under the text) or Reject on an
            // approval, where its plugin takes the answer (issue 3548):
            // Approve only for a command Full previews shows.
            if let category = ApprovalNotifications.category(
                type: verified.type, decision: decision, verified: true,
                showsPreviews: NotificationSharedSettings.showPreviews
            ) {
                content.categoryIdentifier = category
                if category == ApprovalNotifications.categoryIdentifier,
                   let shown = ApprovalNotifications.shownCommand(decision) {
                    content.body = ApprovalNotifications.body(description: content.body, command: shown.command)
                }
            }
            // The same on a confirmation (issue 5409), which shows its own
            // title and whole preview: all Approve covers.
            if let confirm = ApprovalNotifications.confirm(type: verified.type, content: verified.content) {
                content.categoryIdentifier = ApprovalNotifications.category(
                    confirm: confirm, showsPreviews: NotificationSharedSettings.showPreviews)
                if NotificationSharedSettings.showPreviews, let shown = confirm.shown {
                    content.title = shown.title
                    content.body = shown.text
                }
            }
            // Quiet for today on a Pulse push, where its plugin takes it.
            if PulseNotifications.offersQuietToday(
                titleLabel: verified.content["title_label"] as? String,
                gatewayID: verified.record.gatewayID,
                quietGateways: NotificationSharedSettings.pulseQuietGateways
            ) {
                content.categoryIdentifier = PulseNotifications.categoryIdentifier
            }
            // A chat's reply offers Reply (issue 3607); a Pulse push keeps its own.
            if content.categoryIdentifier.isEmpty, ChatReplyNotifications.offersReply(
                type: verified.type,
                sessionID: verified.routingPayload["session_id"] as? String,
                roomID: ReadChatHint.roomThread(note)
            ) {
                content.categoryIdentifier = ChatReplyNotifications.categoryIdentifier
            }
            // A guest's push (guest access stage 3) is answered in the guest chat a tap opens: no
            // Approve, Reject or Reply button, which would act on a dashboard this device doesn't have.
            if verified.content["guest"] is String {
                content.categoryIdentifier = ""
                // Its reminder that calls is the exception: it rings, with Answer and Decline.
                if let ring = GuestRingNotifications.ring(verified.content) { GuestRingNotifications.apply(ring, to: content) }
            }
            // Pulse brought something up: the Pulse widget reads its cards
            // again, without Conduit running (issue 2190).
            if isPulse {
                WidgetCenter.shared.reloadTimelines(ofKind: PulseNotifications.widgetKind)
            }
            // A feed's new report: the Inbox widget reads the unread ones again.
            if verified.type == "feed.report" {
                WidgetCenter.shared.reloadTimelines(ofKind: PulseNotifications.inboxWidgetKind)
            }
            // The bot's face instead of Conduit's icon, from the picture
            // Conduit left in the app group; none there keeps the icon.
            let thread = ReadChatHint.roomThread(note)
            let profile = (named["profile"] as? String) ?? verified.record.profile
            let sender = NotificationAvatars.sender(
                profile: profile,
                dashboardID: verified.record.dashboardID,
                botName: NotificationCopy.botName(named),
                title: content.title,
                conversation: thread ?? verified.routingPayload["session_id"] as? String
            )
            NotificationSenderPicture.apply(
                to: content,
                sender: sender,
                picture: NotificationAvatars.picture(profile: profile, dashboardID: verified.record.dashboardID),
                timeout: Self.senderPictureTimeout
            ) { [weak self] content in
                guard let self else { return }
                if let thread {
                    self.deliverInRoom(content, note: note, thread: thread, request: request)
                    return
                }
                self.deliver(content)
            }
        }
    }

    /// A group room keeps one notification: this one replaces the room's
    /// last, whichever bot sent it (issue 2064), and waits for one handed
    /// over just before it to show first.
    private func deliverInRoom(
        _ content: UNMutableNotificationContent, note: [String: String], thread: String, request: UNNotificationRequest
    ) {
        content.threadIdentifier = thread
        let (pending, now) = RoomHandoffs.record(request.identifier, thread: thread, defaults: NotificationSharedSettings.defaults)
        Self.replaceEarlier(
            in: note, thread: thread, own: request.identifier, recordedAt: now, pending: Set(pending),
            until: now.addingTimeInterval(RoomHandoffs.wait),
            isActive: { [weak self] in self?.isPending == true }
        ) { [weak self] in self?.deliver(content) }
    }

    /// Removes the room's notifications already shown, and those `pending`
    /// once they show (two bots finishing together), until `deadline`, as
    /// `RoomHandoffs.replacing` picks them. A newer one's showing time keeps
    /// it once its handoff has aged out of the list, on a lookup stalled
    /// past the window. Aborts once `isActive()` is false (the extension
    /// already delivered or expired).
    private static func replaceEarlier(
        in note: [String: String], thread: String, own: String, recordedAt: Date, pending: Set<String>,
        until deadline: Date, isActive: @escaping () -> Bool, then: @escaping () -> Void
    ) {
        guard isActive() else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            guard isActive() else { return }
            let newer = RoomHandoffs.handedOver(
                in: thread, after: recordedAt, except: own, defaults: NotificationSharedSettings.defaults
            )
            let shown = delivered.map {
                RoomHandoffs.Shown(
                    id: $0.request.identifier, date: $0.date,
                    sameRoom: ReadChatHint.replaces(note, delivered: $0.request.content.userInfo)
                )
            }
            let (gone, waiting) = RoomHandoffs.replacing(
                shown, own: own, newer: newer, recordedAt: recordedAt, pending: pending
            )
            if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: Array(gone)) }
            guard !waiting.isEmpty, Date() < deadline else { return then() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                guard isActive() else { return }
                Self.replaceEarlier(
                    in: note, thread: thread, own: own, recordedAt: recordedAt, pending: waiting,
                    until: deadline, isActive: isActive, then: then
                )
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let fallback = lock.withLock({ fallback }) { deliver(fallback, counting: false) }
    }

    /// Hands the notification to iOS with the app icon's number counting
    /// its chat in (issue 3458): the chats Conduit last counted and those
    /// still in Notification Center, each once. A push that names no chat,
    /// or doesn't count, leaves the number as it is, but a Pulse push moves
    /// it under Urgent and due only, by the count it brought (notifier issue 2086).
    private func deliver(_ content: UNNotificationContent, counting: Bool = true) {
        let content = Self.withPickedSound(content)
        let mode = AppIconBadge.mode
        guard counting, let counted = content as? UNMutableNotificationContent else { return hand(content) }
        let arriving = AppIconBadge.chat(userInfo: counted.userInfo, mode: mode)
        guard arriving != nil || (mode == .urgent && AppIconBadge.isPulse(userInfo: counted.userInfo)) else {
            return hand(content)
        }
        UNUserNotificationCenter.current().getDeliveredNotifications { [weak self] delivered in
            guard let self, self.isPending else { return }
            let ledger = AppIconBadge.updateLedger { ledger in
                arriving.map { AppIconBadge.arrived($0, in: ledger) } ?? ledger
            }
            counted.badge = NSNumber(value: AppIconBadge.count(
                known: ledger.known,
                delivered: delivered.compactMap { AppIconBadge.chat(userInfo: $0.request.content.userInfo, mode: mode) },
                cleared: ledger.cleared,
                arriving: arriving,
                pulseDue: AppIconBadge.pulseDue().values.reduce(0, +),
                mode: mode
            ))
            self.hand(counted)
        }
    }

    private func hand(_ content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = lock.withLock {
            defer { contentHandler = nil }
            return contentHandler
        }
        handler?(content)
    }

    /// The sound picked in Settings > Notifications (NotificationSound), on
    /// a push that makes one, whichever sound its relay named. A guest's reminder that calls keeps its ring.
    private static func withPickedSound(_ content: UNNotificationContent) -> UNNotificationContent {
        if content.categoryIdentifier == GuestRingNotifications.categoryIdentifier { return content }
        return NotificationSound.picked.applied(to: content)
    }

    /// Generic copy, and no routing data or envelope left to act on.
    private static func generic(_ content: UNMutableNotificationContent, type: String?) -> UNMutableNotificationContent {
        let copy = NotificationCopy.generic(for: type)
        // Keep only which key it was sealed for, so a guest push whose key was removed or has
        // expired still opens the guest home on a tap instead of a dashboard pick.
        let kid = NotificationE2E.envelopeKid(content.userInfo)
        content.title = copy.title
        content.subtitle = ""
        content.body = copy.body
        content.userInfo = [:]
        if let kid { content.userInfo[NotificationE2E.guestHomeOnlyKey] = kid }
        // A call's Talk button would have nothing to open.
        content.categoryIdentifier = ""
        return content
    }
}
