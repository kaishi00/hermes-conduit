import Foundation

/// A brief notice over the V2 lists: a pin change Hermes didn't take, kept
/// on the phone, or a widget action that couldn't finish. Each failure is a
/// new notice, so a repeat shows again.
struct PinSyncNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let systemImage: String

    /// Any other brief notice over the V2 lists (a widget action that
    /// couldn't finish).
    init(message: String, systemImage: String) {
        self.message = message
        self.systemImage = systemImage
    }

    /// Where the change stayed, then what Hermes said.
    init(error: Error, pinned: Bool) {
        let reason = UserFacingError.message(for: error)
        systemImage = "pin.fill"
        message = pinned
            ? AppLocalization.string("Pinned on this iPhone only. \(reason)", table: .chat)
            : AppLocalization.string("Unpinned on this iPhone only. \(reason)", table: .chat)
    }
}

/// Pins shared with Hermes (#555).
///
/// Hermes keeps a durable `pinned` flag per conversation (`sessions.pinned`,
/// lineage-wide), reports it on dashboard session rows and takes it through
/// `PATCH /api/sessions/{id}`. Hermes Desktop pins with the same flag. Hosts
/// older than the flag report nothing, and Conduit's pins stay on the phone
/// there, as before.
///
/// Conduit's own pin list stays the one the chat list reads, and keeps its
/// order: a listing that carries the flag reconciles it. The first time a host
/// reports the flag for a profile, pins that live only on this phone are sent
/// up rather than dropped; once every one of them is on the host, the host's
/// flag decides ("adopted"), so a pin or unpin on Desktop shows here too.
struct SessionPinSync: Equatable {
    /// A pin value Conduit just wrote. A listing fetched before the write
    /// landed would otherwise repaint the old value.
    struct PendingWrite: Equatable {
        var pinned: Bool
        var writtenAt: Date
        /// Orders writes for one conversation: only the latest one's failure
        /// may change state.
        var generation: UInt64
    }

    /// A phone-only pin to send to the host.
    struct Upload: Equatable {
        /// The id the pin is stored under.
        var pinID: String
        /// The id to write to: the listed row's own id, like read-state
        /// writes; an unlisted pin has only its stored id.
        var hostID: String
    }

    struct Reconciliation: Equatable {
        /// The profile's pin list after the listing.
        var pins: [String]
        /// Phone-only pins to send to the host before it is adopted, listed
        /// or not.
        var uploads: [Upload]
    }

    /// How long a written value outranks listings that disagree with it. An
    /// upload that fails without a definite answer keeps its value until then
    /// too, so it isn't re-sent on every listing.
    static let pendingWriteLifetime: TimeInterval = 30

    /// The dashboard host the runtime state below describes.
    private(set) var host: String?
    /// Profiles whose listing from `host` carried the flag.
    private(set) var supportedProfiles: Set<String> = []
    /// "host\u{1F}profile" pairs whose pins the host owns (persisted).
    private(set) var adopted: Set<String>
    /// "profile\u{1F}pin id" → value Conduit wrote to the host.
    private(set) var pendingWrites: [String: PendingWrite] = [:]
    /// profile → pin ids the host took from this phone's uploads. Covers
    /// pins the listing doesn't show (an old chat past the first page).
    private(set) var uploaded: [String: Set<String>] = [:]
    /// "host\u{1F}profile\u{1F}pin id" for chats Hermes won't let this phone
    /// change (old local history only the computer running Hermes may
    /// claim). Their pins live on the phone alone, and listings leave them
    /// be (persisted).
    private(set) var phoneOnly: Set<String>
    /// "host\u{1F}profile\u{1F}pin id" for every chat this phone has written
    /// a pin for. A cached row's flag can't decide those, even after a
    /// relaunch, when the in-memory writes below are gone (persisted,
    /// issue 4110).
    private(set) var writeLedger: Set<String>
    /// "host\u{1F}profile\u{1F}pin id" for chats this phone unpinned and
    /// Hermes answered as gone (404/410). Their ledger key is pruned so a
    /// reused id starts trusted, but a cached row may still carry the old
    /// `pinned` flag; it can't put the unpin back until a listing shows the
    /// pin again (issue 4161). Not persisted: a relaunch starts from
    /// listings, and the gone chat's answer is over.
    private(set) var goneUnpins: Set<String> = []
    private var writeGeneration: UInt64 = 0
    /// "profile\u{1F}pin id" → the latest write's generation this host
    /// session. Outlives the pending entry, so a refusal that arrives after
    /// it lapsed still counts. `writeLedger` outlives the launch.
    private var latestWrite: [String: UInt64] = [:]

    init(adopted: Set<String> = [], phoneOnly: Set<String> = [], writeLedger: Set<String> = []) {
        self.adopted = adopted
        self.phoneOnly = phoneOnly
        self.writeLedger = writeLedger
    }

    /// The id a pin is stored under: the compression lineage root, so
    /// compression's id rotation keeps the pin.
    static func pinID(for session: SessionSummary) -> String {
        if let root = session.lineageRootId?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty {
            return root
        }
        return session.id
    }

    /// Every id a pin for this conversation may be stored under.
    static func pinIDs(for session: SessionSummary) -> Set<String> {
        Set([pinID(for: session), session.id] + session.alternateIds)
    }

    private static func key(_ first: String, _ second: String) -> String {
        "\(first)\u{1F}\(second)"
    }

    /// Another host's flags and writes never apply to this one's chats. The
    /// persisted write ledger stays: its keys name the host, so only that
    /// host's entries speak for it when it comes back (issue 4110).
    mutating func setHost(_ host: String?) {
        guard host != self.host else { return }
        self.host = host
        supportedProfiles = []
        pendingWrites = [:]
        latestWrite = [:]
        uploaded = [:]
        goneUnpins = []
    }

    /// Whether a pin change for `profile` should be written to the host.
    func supportsPins(profile: String, host: String?) -> Bool {
        host != nil && host == self.host && supportedProfiles.contains(profile)
    }

    /// Whether this chat's pin stays on the phone because Hermes refused it.
    func isPhoneOnly(pinID: String, profile: String, host explicitHost: String? = nil) -> Bool {
        guard let host = explicitHost ?? self.host else { return false }
        return phoneOnly.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
    }

    /// Whether an unpin of this chat was answered as gone (404/410) and no
    /// listing has shown it pinned since.
    func isGoneUnpin(pinID: String, profile: String, host explicitHost: String? = nil) -> Bool {
        guard let host = explicitHost ?? self.host else { return false }
        return goneUnpins.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
    }

    /// The value a recent write sent for this chat while it is still within
    /// `pendingWriteLifetime`, so an All poll fetched before it landed can't
    /// repaint the old flag.
    func pendingPinValue(pinID: String, profile: String, host: String?, now: Date = Date()) -> Bool? {
        guard let host, host == self.host,
              let pending = pendingWrites[Self.key(profile, pinID)],
              now.timeIntervalSince(pending.writtenAt) < Self.pendingWriteLifetime else { return nil }
        return pending.pinned
    }

    /// Records that `host` reports the `pinned` flag for `profile`, as when
    /// a row in All carries a non-nil `isPinned` before that profile has
    /// been opened and reconciled (issue 4186).
    mutating func markSupported(profile: String) {
        guard host != nil else { return }
        supportedProfiles.insert(profile)
    }

    /// Notes that a fresh listing from `host` carried Hermes' `pinned` flag
    /// for `profile`, without reconciling its pins (as All's combined read
    /// does for other profiles, issue 4186). Retires any matching pending
    /// write and clears gone-unpin marks only when the listing shows the pin
    /// again, matching `reconcile`.
    mutating func noteSupported(profile: String, listed: [SessionSummary], now: Date = Date()) {
        pendingWrites = pendingWrites.filter {
            now.timeIntervalSince($0.value.writtenAt) < Self.pendingWriteLifetime
        }
        let reported = listed.filter { $0.isPinned != nil }
        guard let host, !reported.isEmpty else { return }
        supportedProfiles.insert(profile)
        for session in reported {
            let hostPinned = session.isPinned == true
            if hostPinned {
                for id in Self.pinIDs(for: session) {
                    goneUnpins.remove(Self.hostProfilePinKey(host: host, profile: profile, pinID: id))
                }
            }
            let writeKey = Self.key(profile, Self.pinID(for: session))
            if let pending = pendingWrites[writeKey], pending.pinned == hostPinned {
                pendingWrites[writeKey] = nil
            }
        }
    }

    /// Whether this row's `pinned` flag from Hermes can stand in for the
    /// phone's pin list (issue 4081). Only a conversation this phone has
    /// never written can be decided by a row's flag: once we have set a pin
    /// ourselves, a row fetched before that write can outlive the pending
    /// entry and repaint the old value, so reconciliation alone decides it.
    /// A chat Hermes refused keeps only the phone's pin.
    func canTrustHostPinnedFlag(for session: SessionSummary, profile: String, host: String?) -> Bool {
        let pinID = Self.pinID(for: session)
        guard let host,
              supportsPins(profile: profile, host: host),
              session.isPinned != nil,
              !isPhoneOnly(pinID: pinID, profile: profile),
              !goneUnpins.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID)) else { return false }
        return !writeLedger.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
    }

    /// Hermes refused a pin write for this chat: keep its pin on the phone,
    /// as the person set it, and stop sending or adopting it. Only the
    /// latest write may decide; returns false when a newer one replaced it.
    @discardableResult
    mutating func keepOnPhone(pinID: String, profile: String, generation: UInt64) -> Bool {
        let writeKey = Self.key(profile, pinID)
        guard let host, latestWrite[writeKey] == generation else { return false }
        phoneOnly.insert(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
        pendingWrites[writeKey] = nil
        return true
    }

    /// An unpin Hermes answered as a gone chat: no ledger key or pending
    /// write is left to hold the cached row's old flag off, so the mark
    /// keeps it from repainting the unpin until a listing shows the pin
    /// again (issue 4161). Returns false when there is no host to name. The
    /// mark is this host session's, like the writes.
    @discardableResult
    mutating func noteGoneUnpin(pinID: String, profile: String) -> Bool {
        guard let host else { return false }
        return goneUnpins.insert(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID)).inserted
    }

    /// A deliberate re-pin asks Hermes again, and a deleted chat needs no
    /// mark, so its mark goes. Returns whether it was phone-only.
    @discardableResult
    mutating func clearPhoneOnly(pinID: String, profile: String, host explicitHost: String? = nil) -> Bool {
        guard let host = explicitHost ?? self.host else { return false }
        return phoneOnly.remove(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID)) != nil
    }

    /// Forgets that this phone wrote this chat's pin, as when Hermes says the
    /// chat is gone or the person deletes it (issue 4133). Any in-flight
    /// write for it is retired too, so a late refusal can't put the pin and
    /// its phone-only mark back, and a gone unpin's mark goes with it.
    /// `host` is the deleting dashboard's, for a
    /// launch whose first listing hasn't set `sessionPinSync.host` yet. A
    /// session id the host reuses then starts trusted again; the ledger
    /// entry would otherwise be dead weight nobody can ever confirm.
    @discardableResult
    mutating func forgetWrite(pinID: String, profile: String, host explicitHost: String? = nil) -> Bool {
        guard let host = explicitHost ?? self.host else { return false }
        let writeKey = Self.key(profile, pinID)
        // Pending and latest writes are this host's, not a named one's.
        if host == self.host {
            pendingWrites[writeKey] = nil
            latestWrite[writeKey] = nil
        }
        goneUnpins.remove(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
        return writeLedger.remove(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID)) != nil
    }

    private static func hostProfilePinKey(host: String, profile: String, pinID: String) -> String {
        key(key(host, profile), pinID)
    }

    func isAdopted(profile: String) -> Bool {
        guard let host else { return false }
        return adopted.contains(Self.key(host, profile))
    }

    /// Folds a fresh listing from `host` into the profile's pins. Only rows
    /// fetched just now belong here: a cached row's flag may predate a change
    /// made since.
    mutating func reconcile(
        pins: [String],
        listed: [SessionSummary],
        profile: String,
        now: Date = Date()
    ) -> Reconciliation {
        pendingWrites = pendingWrites.filter {
            now.timeIntervalSince($0.value.writtenAt) < Self.pendingWriteLifetime
        }
        let reported = listed.filter { $0.isPinned != nil }
        guard let host, !reported.isEmpty else { return Reconciliation(pins: pins, uploads: []) }
        supportedProfiles.insert(profile)
        // An old row can outlive the listing that settled the id (a running
        // turn's retained row), so only a listing that shows the pin again
        // retires the gone unpin's mark. That listing also puts the pin back
        // in the phone's list, so the mark has nothing left to hold off; a
        // listing that shows the unpin leaves it to keep the retained row's
        // old flag from repainting the pin (issue 4161).
        for session in reported where session.isPinned == true {
            for id in Self.pinIDs(for: session) {
                goneUnpins.remove(Self.hostProfilePinKey(host: host, profile: profile, pinID: id))
            }
        }
        let wasAdopted = adopted.contains(Self.key(host, profile))
        let sent = uploaded[profile] ?? []

        var pins = pins
        var uploads: [Upload] = []
        var handled = Set<String>()
        var listedIDs = Set<String>()
        for session in reported {
            let id = Self.pinID(for: session)
            let ids = Self.pinIDs(for: session)
            listedIDs.formUnion(ids)
            guard handled.insert(id).inserted,
                  !phoneOnly.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: id)) else { continue }
            let local = pins.contains { ids.contains($0) }
            let hostPinned = session.isPinned == true
            let writeKey = Self.key(profile, id)
            if let pending = pendingWrites[writeKey] {
                // Until the host shows the written value, the phone's
                // value stands.
                guard pending.pinned == hostPinned else { continue }
                pendingWrites[writeKey] = nil
            }
            if local == hostPinned { continue }
            if hostPinned {
                pins.append(id)
            } else if wasAdopted {
                pins.removeAll { ids.contains($0) }
            } else {
                // Sent before, yet the host still says unpinned once the
                // write has lapsed: it didn't keep it, so send it again.
                uploads.append(Upload(pinID: id, hostID: session.id))
            }
        }

        if !wasAdopted {
            // Pins on chats this listing doesn't show go up too, so adopting
            // the host can't drop them when they show up later.
            for id in pins where !listedIDs.contains(id) && !sent.contains(id)
                && !phoneOnly.contains(Self.hostProfilePinKey(host: host, profile: profile, pinID: id))
                && pendingWrites[Self.key(profile, id)] == nil && !uploads.contains(where: { $0.pinID == id }) {
                uploads.append(Upload(pinID: id, hostID: id))
            }
            let profilePrefix = Self.key(profile, "")
            let writesInFlight = pendingWrites.keys.contains { $0.hasPrefix(profilePrefix) }
            if uploads.isEmpty && !writesInFlight {
                adopted.insert(Self.key(host, profile))
                uploaded[profile] = nil
            }
        }
        return Reconciliation(pins: pins, uploads: uploads)
    }

    /// Records a write about to be sent and returns its generation.
    @discardableResult
    mutating func recordWrite(pinID: String, profile: String, pinned: Bool, at date: Date = Date()) -> UInt64 {
        writeGeneration &+= 1
        latestWrite[Self.key(profile, pinID)] = writeGeneration
        if let host {
            writeLedger.insert(Self.hostProfilePinKey(host: host, profile: profile, pinID: pinID))
        }
        pendingWrites[Self.key(profile, pinID)] = PendingWrite(
            pinned: pinned,
            writtenAt: date,
            generation: writeGeneration
        )
        return writeGeneration
    }

    /// The host took an upload. Its pending value stays until a listing
    /// shows it or it lapses, so a listing fetched before it landed can't
    /// let the host's old value win.
    mutating func uploadSucceeded(pinID: String, profile: String) {
        uploaded[profile, default: []].insert(pinID)
    }

    /// A write that failed no longer speaks for the row. The latest write's
    /// answer counts even when a listing already retired its pending value;
    /// returns false when a newer write replaced it since, which then
    /// decides.
    @discardableResult
    mutating func discardWrite(pinID: String, profile: String, generation: UInt64) -> Bool {
        let writeKey = Self.key(profile, pinID)
        guard latestWrite[writeKey] == generation else { return false }
        pendingWrites[writeKey] = nil
        return true
    }

    /// Forgets a deleted profile, so one re-created under its name starts
    /// over on every host.
    mutating func forget(profile: String) {
        supportedProfiles.remove(profile)
        adopted = adopted.filter { !$0.hasSuffix(Self.key("", profile)) }
        phoneOnly = phoneOnly.filter { entry in
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            return parts.count < 2 || parts[1] != profile
        }
        writeLedger = writeLedger.filter { entry in
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            return parts.count < 2 || parts[1] != profile
        }
        uploaded[profile] = nil
        let profilePrefix = Self.key(profile, "")
        pendingWrites = pendingWrites.filter { !$0.key.hasPrefix(profilePrefix) }
        latestWrite = latestWrite.filter { !$0.key.hasPrefix(profilePrefix) }
        goneUnpins = goneUnpins.filter { entry in
            let parts = entry.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            return parts.count < 2 || parts[1] != profile
        }
    }

    /// Forgets which hosts own pins, as when the phone's pins are cleared.
    /// A dashboard switch keeps `writeLedger`: its keys name their host, so
    /// a switch back keeps the protection (issue 4110).
    mutating func reset(keepingWriteLedger: Bool = false) {
        host = nil
        supportedProfiles = []
        adopted = []
        phoneOnly = []
        if !keepingWriteLedger { writeLedger = [] }
        pendingWrites = [:]
        latestWrite = [:]
        uploaded = [:]
        goneUnpins = []
    }
}
