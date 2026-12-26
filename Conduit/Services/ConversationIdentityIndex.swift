import Foundation
import OSLog

private let conversationIdentityLog = Logger(
    subsystem: "com.milim.relay",
    category: "ConversationIdentityIndex"
)

/// Profile-scoped index of POSITIVELY confirmed runtime→durable conversation
/// mappings. It answers exactly two questions:
///
///     What durable conversation is runtime-a positively known to belong to?
///     (lookups — consumers such as notification routing)
///
/// and nothing more. It is NOT a second session state machine:
/// `ConversationIdentity` remains the ownership value, and the index only
/// centralizes the alias evidence that used to live exclusively inside
/// per-operation `acceptedSessionIDs` captures, so it survives across
/// operations instead of dying with each capture.
///
/// Evidence policy: mappings are recorded ONLY from positively verified
/// sources (admitted resume results, explicitly labeled catalog rows,
/// `session.active_list` rows, verified create/branch responses, and
/// notification payloads that carry both identities). Catalog ordering,
/// timestamps, title equality, string resemblance, and profile co-membership
/// are NEVER evidence, and no caller may synthesize a mapping from them.
///
/// Authority rules — who may establish, and who may REBIND a mapping that
/// historical evidence already confirmed. Callers pick the API by authority,
/// never by convenience:
///
///     Evidence                          API                   May establish?  May rebind?
///     -------------------------------------------------------------------------------------
///     historical confirmed alias        record(...)           yes             no
///     dual-ID notification payload      record(...)           yes             no
///     admitted session.resume           recordAuthoritative() yes             yes
///     authoritative catalog snapshot    recordCatalogIdentity yes             yes (first claim per snapshot)
///     session.active_list row           recordAuthoritative() yes             yes
///     verified create result            recordAuthoritative() yes             yes (created conversation)
///     verified branch result            recordAuthoritative() yes             yes (branched conversation)
///
/// The rule behind the table: when the app has already ACCEPTED fresh
/// routing evidence into conversation-owned state (an admitted resume, the
/// live registry, a response the catalog now reflects), the index must not
/// disagree with it — the app cannot say one thing while its own shared
/// index says another. Historical observations and unverified payload
/// claims, by contrast, never overwrite a fresher confirmed mapping; they
/// surface a conflict for the caller to log and resolve.
///
/// Scope: every mapping is keyed by the normalized profile. Runtime ids from
/// one profile can never establish or resolve ownership in another, and
/// `removeAll()` (the server-change boundary) drops everything so mappings
/// from one Hermes server are never usable on another.
@MainActor
final class ConversationIdentityIndex {
    /// Where a recorded mapping came from. Mirrors the diagnostics
    /// vocabulary; ids are the only content ever logged with it.
    enum EvidenceSource: String {
        case catalog
        case resume
        case activeList = "active_list"
        case create
        case branch
        case notification
    }

    /// An incoming positive claim disagreed with the confirmed mapping for a
    /// runtime id. Reported to the caller; never silently resolved.
    struct IdentityConflict: Equatable {
        let runtimeID: String
        let confirmedDurableID: String
        let incomingDurableID: String
        let source: EvidenceSource
    }

    private var runtimeToDurable: [String: [String: String]] = [:]
    /// The runtimes whose first durable id came from Hermes itself (its chat
    /// list, its live registry, the answer that made the chat), and that no
    /// other chat has claimed since: the chat a runtime was made for. One
    /// first seen as the answer to opening a chat isn't here, since that
    /// chat may have been given another's old runtime id.
    private var firstNamed: [String: [String: String]] = [:]
    /// Bumped whenever the index's confirmed mappings change so caches
    /// keyed by identity evidence (such as `OpenChatPinnedRepliesKey`)
    /// stay valid on streaming publishes without ignoring rebinds.
    private(set) var revision: UInt64 = 0

    func durableID(
        forRuntime runtimeID: String,
        profile: String
    ) -> String? {
        guard let normalizedProfile = ChatScrollIdentityNormalization.profile(profile),
              let normalizedRuntime = ChatScrollIdentityNormalization.sessionID(runtimeID) else {
            return nil
        }
        return runtimeToDurable[normalizedProfile]?[normalizedRuntime]
    }

    /// The durable id of the chat `runtimeID` was made for (`firstNamed`),
    /// for something kept by the runtime id alone since before its chat had
    /// a durable one, as a floated live card is (issue 5239).
    func firstNamedDurableID(forRuntime runtimeID: String, profile: String) -> String? {
        guard let scope = ChatScrollIdentityNormalization.profile(profile),
              let id = ChatScrollIdentityNormalization.sessionID(runtimeID) else { return nil }
        return firstNamed[scope]?[id]
    }

    /// Keeps `firstNamed` in step with a mapping about to change from
    /// `confirmed` (nil for a runtime's first) to `durable`.
    private func noteNaming(_ runtime: String, _ durable: String, over confirmed: String?, in scope: String, source: EvidenceSource) {
        if confirmed == nil, source != .resume {
            firstNamed[scope, default: [:]][runtime] = durable
        } else {
            firstNamed[scope]?[runtime] = nil
        }
    }

    /// A live copy may still be filed under a runtime id after a notice
    /// has adopted the durable one. Only confirmed routes count as owners.
    func runtimeIDs(forDurable durableID: String, profile: String) -> Set<String> {
        guard let scope = ChatScrollIdentityNormalization.profile(profile),
              let id = ChatScrollIdentityNormalization.sessionID(durableID),
              let routes = runtimeToDurable[scope] else { return [] }
        return Set(routes.compactMap { $0.value == id ? $0.key : nil })
    }

    /// Records positive evidence that `runtimeID` routes to `durableID`.
    /// Returns the existing mapping as a conflict when different positive
    /// evidence is already confirmed; the confirmed mapping stays and the
    /// caller decides what the disagreement means for its own flow.
    ///
    /// This is the LOW-authority API: historical observations and dual-ID
    /// notification payloads (see the authority table in the type docs).
    /// Fresh evidence the app has already adopted into conversation-owned
    /// state must go through `recordAuthoritative` instead.
    @discardableResult
    func record(
        runtimeID: String,
        durableID: String,
        profile: String,
        source: EvidenceSource
    ) -> IdentityConflict? {
        guard let normalizedProfile = ChatScrollIdentityNormalization.profile(profile),
              let normalizedRuntime = ChatScrollIdentityNormalization.sessionID(runtimeID),
              let normalizedDurable = ChatScrollIdentityNormalization.sessionID(durableID) else {
            return nil
        }
        guard normalizedRuntime != normalizedDurable else {
            // Self-mappings carry no routing information.
            return nil
        }
        if let confirmed = runtimeToDurable[normalizedProfile]?[normalizedRuntime] {
            guard confirmed != normalizedDurable else { return nil }
            let conflict = IdentityConflict(
                runtimeID: normalizedRuntime,
                confirmedDurableID: confirmed,
                incomingDurableID: normalizedDurable,
                source: source
            )
            conversationIdentityLog.fault(
                "Identity conflict: runtime \(normalizedRuntime, privacy: .private(mask: .hash)) confirmed for \(confirmed, privacy: .private(mask: .hash)), incoming evidence (\(source.rawValue, privacy: .public)) claims \(normalizedDurable, privacy: .private(mask: .hash)) — keeping confirmed mapping"
            )
            return conflict
        }
        noteNaming(normalizedRuntime, normalizedDurable, over: nil, in: normalizedProfile, source: source)
        runtimeToDurable[normalizedProfile, default: [:]][normalizedRuntime] = normalizedDurable
        revision &+= 1
        conversationIdentityLog.debug(
            "Confirmed alias: runtime \(normalizedRuntime, privacy: .private(mask: .hash)) → durable \(normalizedDurable, privacy: .private(mask: .hash)) (\(source.rawValue, privacy: .public))"
        )
        return nil
    }

    /// Records FRESH authoritative routing evidence the app has already
    /// accepted into conversation-owned state: an admitted `session.resume`
    /// result, a `session.active_list` row, a verified create/branch
    /// response. Where it disagrees with a historical confirmed mapping, the
    /// rebind WINS — the app cannot act on one answer while its shared index
    /// holds another — and the displaced mapping is returned and logged as
    /// the conflict record. Suspended operations are unaffected: they hold
    /// capture-time alias sets and can never gain ownership through the
    /// rebind.
    @discardableResult
    func recordAuthoritative(
        runtimeID: String,
        durableID: String,
        profile: String,
        source: EvidenceSource
    ) -> IdentityConflict? {
        guard let normalizedProfile = ChatScrollIdentityNormalization.profile(profile),
              let normalizedRuntime = ChatScrollIdentityNormalization.sessionID(runtimeID),
              let normalizedDurable = ChatScrollIdentityNormalization.sessionID(durableID),
              normalizedRuntime != normalizedDurable else {
            return nil
        }
        if let confirmed = runtimeToDurable[normalizedProfile]?[normalizedRuntime] {
            guard confirmed != normalizedDurable else { return nil }
            let conflict = IdentityConflict(
                runtimeID: normalizedRuntime,
                confirmedDurableID: confirmed,
                incomingDurableID: normalizedDurable,
                source: source
            )
            conversationIdentityLog.fault(
                "Authoritative rebind: runtime \(normalizedRuntime, privacy: .private(mask: .hash)) \(confirmed, privacy: .private(mask: .hash)) → \(normalizedDurable, privacy: .private(mask: .hash)) (\(source.rawValue, privacy: .public)); suspended work keeps its captured sets"
            )
            noteNaming(normalizedRuntime, normalizedDurable, over: confirmed, in: normalizedProfile, source: source)
            runtimeToDurable[normalizedProfile]?[normalizedRuntime] = normalizedDurable
            revision &+= 1
            return conflict
        }
        noteNaming(normalizedRuntime, normalizedDurable, over: nil, in: normalizedProfile, source: source)
        runtimeToDurable[normalizedProfile, default: [:]][normalizedRuntime] = normalizedDurable
        revision &+= 1
        conversationIdentityLog.debug(
            "Confirmed alias: runtime \(normalizedRuntime, privacy: .private(mask: .hash)) → durable \(normalizedDurable, privacy: .private(mask: .hash)) (\(source.rawValue, privacy: .public))"
        )
        return nil
    }

    /// Records explicitly labeled catalog rows. The live registry is the
    /// freshest authority on what a runtime id currently routes to, so a
    /// disagreement here overwrites the stale confirmed mapping (a routing
    /// identity change, logged by id) instead of keeping it. Within ONE
    /// snapshot the FIRST claim wins — the committed catalog can contain
    /// cached rows merged after fresh ones, and routing (`catalog.first`)
    /// reads that same order, so the index must not pin a later stale row
    /// the resolver would never route to. Catalog rows without a stored id
    /// contribute nothing: their primary id is already the legacy durable
    /// identity, so the self-mapping is information-free. Rows labeled with
    /// a different profile are skipped (nil stays caller-scoped).
    func recordCatalogIdentity(_ catalog: [SessionSummary], profile: String) {
        guard let normalizedProfile = ChatScrollIdentityNormalization.profile(profile) else {
            return
        }
        var claimedInSnapshot = Set<String>()
        for row in catalog {
            if let rowProfile = ChatScrollIdentityNormalization.profile(row.profile ?? ""),
               rowProfile != normalizedProfile {
                continue
            }
            guard let stored = ChatScrollIdentityNormalization.sessionID(row.storedSessionId) else {
                continue
            }
            let runtimeIDs = Set(
                ([row.id] + row.alternateIds)
                    .compactMap(ChatScrollIdentityNormalization.sessionID)
            ).subtracting([stored])
            for runtimeID in runtimeIDs.sorted() {
                if let confirmed = runtimeToDurable[normalizedProfile]?[runtimeID],
                   confirmed != stored {
                    conversationIdentityLog.fault(
                        "Identity conflict: runtime \(runtimeID, privacy: .private(mask: .hash)) confirmed for \(confirmed, privacy: .private(mask: .hash)), catalog row \(stored, privacy: .private(mask: .hash)) claims it — \(claimedInSnapshot.contains(runtimeID) ? "ignored, earlier row in this snapshot won" : "routing identity changed")"
                    )
                }
                guard !claimedInSnapshot.contains(runtimeID) else { continue }
                claimedInSnapshot.insert(runtimeID)
                // default: so a first catalog commit into an empty profile
                // scope actually lands (chained optional assignment into a
                // missing key is a silent no-op).
                if runtimeToDurable[normalizedProfile]?[runtimeID] != stored {
                    noteNaming(
                        runtimeID, stored, over: runtimeToDurable[normalizedProfile]?[runtimeID],
                        in: normalizedProfile, source: .catalog
                    )
                    runtimeToDurable[normalizedProfile, default: [:]][runtimeID] = stored
                    revision &+= 1
                }
            }
        }
    }

    /// Removes every mapping touching any of `sessionIDs` (as runtime or as
    /// durable) inside `profile`. The delete path uses this so a deleted
    /// conversation's aliases cannot route anything to it afterward.
    func removeSessionIDs(_ sessionIDs: Set<String>, profile: String) {
        guard let normalizedProfile = ChatScrollIdentityNormalization.profile(profile) else {
            return
        }
        let ids = Set(sessionIDs.compactMap(ChatScrollIdentityNormalization.sessionID))
        guard !ids.isEmpty, let existing = runtimeToDurable[normalizedProfile] else { return }
        let scoped = existing.filter { runtimeID, durableID in
            !ids.contains(runtimeID) && !ids.contains(durableID)
        }
        guard scoped != existing else { return }
        firstNamed[normalizedProfile] = firstNamed[normalizedProfile]?.filter { scoped[$0.key] == $0.value }
        if scoped.isEmpty {
            runtimeToDurable.removeValue(forKey: normalizedProfile)
        } else {
            runtimeToDurable[normalizedProfile] = scoped
        }
        revision &+= 1
    }

    /// Drops every mapping in every profile. The server-change boundary
    /// calls this: mappings confirmed against one Hermes server must never
    /// answer lookups against another.
    func removeAll() {
        guard !runtimeToDurable.isEmpty else { return }
        runtimeToDurable.removeAll()
        firstNamed.removeAll()
        revision &+= 1
    }

    /// Replaces every mapping with `other`'s snapshot (used when keeping
    /// or restoring a combined dashboard's runtime across a switch).
    func replaceAll(with other: ConversationIdentityIndex) {
        guard runtimeToDurable != other.runtimeToDurable || firstNamed != other.firstNamed else { return }
        runtimeToDurable = other.runtimeToDurable
        firstNamed = other.firstNamed
        revision &+= 1
    }
}
