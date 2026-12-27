//
//  ArtifactRemoval.swift
//  Conduit
//
//  The two ways an artifact goes, never one for the other. Remove from
//  Artifacts takes it out of the lists and leaves its file, its saved copy
//  and its chat alone. Delete from Host deletes the file itself: the host
//  first says which files those are, the user agrees to that list, and only
//  a file that is still the one listed goes. The desktop's
//  artifactRemoval.ts keeps the same rules.
//

import Foundation

final class ArtifactRemovalClient {
    static let removeCapability = "artifact-remove"
    static let deleteCapability = "artifact-delete"
    /// The host's limits on one request.
    static let removedAtOnce = 200
    static let filesAtOnce = 100

    /// `readsOnly`: a request that changes nothing on the host.
    typealias Request = @MainActor (_ path: String, _ body: [String: Any], _ readsOnly: Bool) async throws -> [String: Any]

    enum Failure: Error {
        /// Another dashboard is on screen by now: nothing was sent.
        case movedOn
        case malformed
        /// The dashboard asked to sign in once the request was out: whether
        /// the host took it isn't known.
        case unanswered
    }

    enum Action: String {
        case remove, restore
    }

    /// Why a file stays, or how its delete went; the host's own words, but
    /// for `link`.
    enum FileStatus: String {
        case deleted, gone, changed, protected, outside, failed, unknown
        case notFile = "not_file"
        case savedCopy = "saved_copy"
        case noAccess = "no_access"
        /// A web link: there's no file to delete.
        case link

        var isGone: Bool { self == .deleted || self == .gone }

        var text: String {
            switch self {
            case .gone: return AppLocalization.string("No longer on the host", table: .chat)
            case .changed: return AppLocalization.string("Changed since you looked", table: .chat)
            case .protected: return AppLocalization.string("Protected, because it can hold keys or passwords", table: .chat)
            case .outside: return AppLocalization.string("Outside the folder this Hermes keeps files in", table: .chat)
            case .notFile: return AppLocalization.string("Not a file", table: .chat)
            case .savedCopy: return AppLocalization.string("The copy Saved keeps", table: .chat)
            case .noAccess: return AppLocalization.string("Hermes isn’t allowed to delete it", table: .chat)
            case .link: return AppLocalization.string("A web link, with no file on the host", table: .chat)
            case .unknown: return AppLocalization.string("No answer from the host, so it may be gone", table: .chat)
            case .deleted, .failed: return AppLocalization.string("Couldn’t be deleted", table: .chat)
            }
        }
    }

    /// One artifact the user asked to delete, as the host's check answered.
    struct CheckedFile: Identifiable, Equatable {
        let item: ArtifactItem
        /// The profile its path is read in.
        let profile: String
        /// Where the file really is, its size and which version it is; none
        /// of them when it stays.
        var path: String?
        var size: Int64?
        var version: String?
        /// A link on the host's disk: it goes itself, and what it points to
        /// stays.
        var isLink = false
        var stays: FileStatus?

        var id: String { "\(profile)\u{0}\(item.id)" }
    }

    struct Outcome: Identifiable, Equatable {
        let file: CheckedFile
        let status: FileStatus

        var id: String { file.id }
    }

    /// What one profile took: the ids sent, and when each one that was out
    /// already had been taken out, by the host's clock.
    struct Taken: Equatable {
        let profile: String
        let ids: [String]
        var was: [String: Double] = [:]
    }

    /// One for each profile, its batches together, for the lists it keeps.
    static func byProfile(_ taken: [Taken]) -> [Taken] {
        unique(taken.map(\.profile)).map { profile in
            let its = taken.filter { $0.profile == profile }
            return Taken(profile: profile, ids: its.flatMap(\.ids), was: its.reduce(into: [:]) { $0.merge($1.was) { was, _ in was } })
        }
    }

    /// `rest`: what wasn't taken, to ask again; `failure`: the first reason.
    struct Change {
        var taken: [Taken] = []
        var rest: [Taken] = []
        var failure: Error?
    }

    private let request: Request

    init(request: @escaping Request) {
        self.request = request
    }

    /// Takes `items` out of every list `profiles` feed, or puts them back:
    /// one path or address is one artifact in all of them, so one left in
    /// another profile would still show. Every profile is tried.
    @MainActor
    func change(_ action: Action, _ items: [ArtifactItem], profiles: [String]) async -> Change {
        let ids = Self.unique(items.map(\.hostID))
        return await change(action, Self.unique(profiles).flatMap { profile in
            Self.chunks(ids, of: Self.removedAtOnce).map { Taken(profile: profile, ids: $0) }
        })
    }

    /// Undoes a removal where it was taken, and only that one: what an
    /// earlier removal had taken out stays out. Also asks again for what an
    /// Undo or a Put Back left.
    @MainActor
    func undo(_ taken: [Taken]) async -> Change {
        await change(.restore, taken)
    }

    @MainActor
    private func change(_ action: Action, _ wanted: [Taken]) async -> Change {
        var change = Change()
        for one in wanted {
            var body: [String: Any] = [action.rawValue: one.ids]
            if !one.was.isEmpty { body["was"] = one.was }
            do {
                let answer = try await request(Self.path("removed", profile: one.profile), body, false)
                guard answer["ok"] as? Bool == true else { throw Failure.malformed }
                let was = (answer["was"] as? [String: Any] ?? [:])
                    .compactMapValues { ($0 as? Double) ?? ($0 as? NSNumber)?.doubleValue }
                change.taken.append(Taken(profile: one.profile, ids: one.ids, was: action == .restore ? one.was : was))
            } catch DashboardTicketBridgeError.answeredAfterSwitch {
                // Its dashboard took it; only what the phone keeps for that
                // one follows, as another is on screen by now.
                change.taken.append(one)
            } catch {
                change.rest.append(one)
                change.failure = change.failure ?? error
            }
        }
        return change
    }

    /// Which of `paths` the host no longer has where `profile` works.
    /// Changes nothing; one it can't say, or didn't answer for, is left out.
    @MainActor
    func gone(_ paths: [String], profile: String) async -> Set<String> {
        var gone: Set<String> = []
        for some in Self.chunks(paths, of: Self.filesAtOnce) {
            guard let answer = try? await request(Self.path("files/check", profile: profile), ["ids": some], true),
                  answer["ok"] as? Bool == true else { continue }
            let rows = Self.rows(answer, "files")
            gone.formUnion(some.filter { rows[$0]?["refused"] as? String == FileStatus.gone.rawValue })
        }
        return gone
    }

    /// Asks the host which files a delete would remove. Changes nothing, and
    /// throws when the host can't be asked.
    @MainActor
    func check(_ items: [ArtifactItem], profile profileOf: (ArtifactItem) -> String) async throws -> [CheckedFile] {
        var files = items.map { CheckedFile(item: $0, profile: profileOf($0), stays: $0.path == nil ? .link : nil) }
        for (profile, indices) in Self.byProfile(files, where: { $0.stays == nil }) {
            for some in Self.chunks(indices, of: Self.filesAtOnce) {
                let ids = some.compactMap { files[$0].item.path }
                let answer = try await request(Self.path("files/check", profile: profile), ["ids": ids], true)
                guard answer["ok"] as? Bool == true else { throw Failure.malformed }
                let rows = Self.rows(answer, "files")
                for index in some {
                    let row = files[index].item.path.flatMap { rows[$0] } ?? [:]
                    if let path = row["path"] as? String, let version = row["version"] as? String {
                        files[index].path = path
                        files[index].version = version
                        files[index].isLink = row["link"] as? Bool ?? false
                        files[index].size = (row["size"] as? NSNumber)?.int64Value
                    } else {
                        files[index].stays = (row["refused"] as? String).flatMap(FileStatus.init(rawValue:)) ?? .failed
                    }
                }
            }
        }
        return files
    }

    /// Deletes the files the user agreed to, and says how each went. Never
    /// sent twice: after no answer a file may be gone.
    @MainActor
    func delete(_ files: [CheckedFile]) async -> [Outcome] {
        var done: [Outcome] = []
        for (profile, indices) in Self.byProfile(files, where: { $0.stays == nil && $0.version != nil }) {
            for some in Self.chunks(indices, of: Self.filesAtOnce) {
                let batch = some.map { files[$0] }
                let wanted: [[String: Any]] = batch.map { ["id": $0.item.path ?? "", "version": $0.version ?? ""] }
                var rows: [String: [String: Any]] = [:]
                var otherwise = FileStatus.unknown
                do {
                    let answer = try await request(Self.path("files/delete", profile: profile), ["files": wanted], false)
                    rows = Self.rows(answer, "results")
                } catch {
                    if Self.wasRefused(error) { otherwise = .failed }
                }
                for file in batch {
                    let status = file.item.path.flatMap { rows[$0]?["status"] as? String }
                    done.append(Outcome(file: file, status: status.flatMap(FileStatus.init(rawValue:)) ?? otherwise))
                }
            }
        }
        return done
    }

    /// Everything that stays on the host after a delete, as the sheet names
    /// it: what didn't go, and what the check had already kept back.
    static func left(_ outcomes: [Outcome], of files: [CheckedFile]) -> [Outcome] {
        outcomes.filter { !$0.status.isGone }
            + files.compactMap { file in file.stays.map { Outcome(file: file, status: $0) } }
    }

    /// Of what was sent, nothing is known to have stayed: the host never
    /// said how it went.
    static func isUnconfirmed(_ left: [Outcome]) -> Bool {
        let sent = left.filter { $0.file.stays == nil }
        return !sent.isEmpty && sent.allSatisfy { $0.status == .unknown }
    }

    /// The host said it did nothing, or was never asked. A timeout or a
    /// lost connection says no such thing, nor does a sign-in that came up
    /// once the request was out (`unanswered`).
    static func wasRefused(_ error: Error) -> Bool {
        switch error {
        case Failure.movedOn, DashboardTicketBridgeError.signInRequired, DashboardTicketBridgeError.requestFailed:
            return true
        case DashboardTicketBridgeError.http(let status, _):
            return (400..<500).contains(status) && status != 408
        default:
            return false
        }
    }

    private static func path(_ route: String, profile: String) -> String {
        DashboardPath.withExplicitProfile("\(ArtifactsClient.path)/\(route)", profile: profile)
    }

    private static func rows(_ answer: [String: Any], _ key: String) -> [String: [String: Any]] {
        var rows: [String: [String: Any]] = [:]
        for row in answer[key] as? [[String: Any]] ?? [] {
            if let id = row["id"] as? String { rows[id] = row }
        }
        return rows
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func chunks<Element>(_ all: [Element], of size: Int) -> [[Element]] {
        stride(from: 0, to: all.count, by: size).map { Array(all[$0..<min($0 + size, all.count)]) }
    }

    /// The files wanted, by the profile they're read in, in order.
    private static func byProfile(_ files: [CheckedFile], where wanted: (CheckedFile) -> Bool) -> [(String, [Int])] {
        let indices = files.indices.filter { wanted(files[$0]) }
        return unique(indices.map { files[$0].profile }).map { profile in
            (profile, indices.filter { files[$0].profile == profile })
        }
    }
}
