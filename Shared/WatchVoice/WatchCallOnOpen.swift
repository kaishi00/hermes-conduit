import Foundation

/// Whether opening Conduit on the Watch starts a call (Settings' Call on
/// open). A tap on a notification the Watch mirrors from the iPhone opens
/// the Watch app too, since watchOS handles it where it was tapped, and it
/// isn't an ask to talk: a confirmation tapped there started a call
/// (issue 5409). Only a call from Hermes tapped there still does.
/// The Watch has no test target, so its rule is here.
struct WatchCallOnOpen {
    /// What a tapped notification asks of the Watch.
    enum Tap: Equatable {
        /// A call from Hermes, or a missed one: the open starts a call, as
        /// Call on open says.
        case call
        /// Anything else is answered or read on the iPhone.
        case onPhone
        /// A reply's Reply, whose words the Watch can't send.
        case reply
    }

    /// The categories of a call's notifications, and the action that opens
    /// a missed call's chat with no call (HermesCallNotifications).
    static let callCategories: Set<String> = ["HERMES_CALL", "HERMES_CALL_MISSED"]
    static let openChatAction = "HERMES_CALL_OPEN_CHAT"
    /// The notice of a missed call Conduit couldn't read, which has no category.
    static let unreadableMissedCall = "hermes-call-missed"
    /// A reply's Reply (ChatReplyNotifications).
    static let replyAction = "CHAT_REPLY_SEND"

    static func tap(identifier: String, category: String, action: String) -> Tap {
        if action == replyAction { return .reply }
        if identifier == unreadableMissedCall { return .call }
        return callCategories.contains(category) && action != openChatAction ? .call : .onPhone
    }

    /// How long a tap heard before the app came to the front still counts
    /// for that open, and how long after a call started on open a tap
    /// heard late still takes it back.
    static let tapLifetime: TimeInterval = 60
    static let lateTap: TimeInterval = 5

    /// The app has been in front since launch.
    private var hasBeenActive = false
    /// The app went to the background since it was last in front.
    private var wasBackgrounded = false
    private var isActive = false
    private var tappedAt: Date?
    private var startedAt: Date?

    mutating func resignedActive(toBackground: Bool) {
        isActive = false
        guard toBackground else { return }
        wasBackgrounded = true
        startedAt = nil
    }

    /// The app came to the front. True when that's an open that may start a
    /// call: the first since launch, or since the app went to the
    /// background. A wrist raise never left inactive and starts nothing.
    mutating func becameActive(at now: Date = Date()) -> Bool {
        let opened = !hasBeenActive || wasBackgrounded
        let tapped = tappedAt.map { now.timeIntervalSince($0) < Self.tapLifetime } ?? false
        isActive = true
        hasBeenActive = true
        wasBackgrounded = false
        tappedAt = nil
        // A call still on from an earlier open isn't this open's.
        startedAt = nil
        return opened && !tapped
    }

    /// The open started a call.
    mutating func startedCall(at now: Date = Date()) { startedAt = now }

    /// A call started any other way, or ended: a late tap leaves it alone.
    mutating func forgetStartedCall() { startedAt = nil }

    /// A notification that isn't a call was tapped. watchOS can say so
    /// before the app is in front or just after. True when the call this
    /// open already started is to end.
    mutating func notificationTapped(at now: Date = Date()) -> Bool {
        guard isActive else {
            tappedAt = now
            return false
        }
        defer { startedAt = nil }
        return startedAt.map { now.timeIntervalSince($0) < Self.lateTap } ?? false
    }
}

/// Calls asked for before the Watch knows whether the wearer has a Hermes to call (WatchGuests.whenModeKnown):
/// which of them still count once it does.
struct WatchDeferredStarts {
    struct Ask: Equatable {
        fileprivate let starts: Int
        fileprivate let taps: Int
    }

    private var starts = 0
    private var taps = 0
    private var openWaiting: Ask?

    /// Taken when a call is asked for.
    var ask: Ask { Ask(starts: starts, taps: taps) }

    /// A call started, or was asked for by a tap in the app: whatever was asked before it is over, also once it ends.
    mutating func started() { starts += 1 }
    /// A notification that isn't a call was tapped: opening the app no longer starts one. A shortcut still does.
    mutating func notificationTapped() { taps += 1 }

    func counts(_ ask: Ask) -> Bool { ask.starts == starts }
    func openCounts(_ ask: Ask) -> Bool { ask == self.ask }

    /// The wrist went down while the open waited: it starts when the wrist comes up, unless the app was left.
    mutating func openWaitsForTheWrist(_ ask: Ask) { openWaiting = ask }
    mutating func leftTheApp() { openWaiting = nil }
    /// The app is in front. True once, when an open still waits.
    mutating func cameToTheFront() -> Bool {
        defer { openWaiting = nil }
        return openWaiting == ask
    }
}
