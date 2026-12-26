//
//  ProfileConfigWriteQueue.swift
//  Conduit
//
//  Every change to a profile's Hermes config runs here, one after another,
//  app-wide (#1004). Most are a GET, a change and a PUT of the whole
//  document, and Settings pages save independently: voice settings, the
//  speech server page, Local Live and the Model page each have their own
//  savers, some in their own service. Two overlapping round trips read the
//  same old document, and the later PUT puts back what the earlier one
//  changed, such as a speech server key saved a moment before.
//

import Foundation

/// What a save sends of a profile's config. Hermes' `PUT /api/config`
/// merges what it's sent over the file (objects key by key, anything else
/// whole), so a save sends only what it changed: the whole document would
/// put back anything another phone, the desktop or a terminal saved since
/// it was read (issue 5282).
enum ProfileConfigChanges {
    /// What `new` has that `old` doesn't, or has another value for. A key
    /// `new` left out isn't in it: the merge keeps such a key either way.
    static func from(_ old: [String: Any], to new: [String: Any]) -> [String: Any] {
        var changes: [String: Any] = [:]
        for (key, value) in new {
            guard let before = old[key] else {
                changes[key] = value
                continue
            }
            if let before = before as? [String: Any], let value = value as? [String: Any] {
                let nested = from(before, to: value)
                // An object emptied here is no change the merge can make.
                if !nested.isEmpty { changes[key] = nested }
            } else if !isSame(before, value) {
                changes[key] = value
            }
        }
        return changes
    }

    /// Foundation calls true equal to 1; the config doesn't.
    private static func isSame(_ old: Any, _ new: Any) -> Bool {
        if let old = old as? NSNumber, let new = new as? NSNumber,
           AnyCodable.isBoolean(old) != AnyCodable.isBoolean(new) { return false }
        return (old as? NSObject)?.isEqual(new) ?? false
    }
}

@MainActor
enum ProfileConfigWriteQueue {
    private static var tail: Task<Void, Never>?

    /// Runs `operation` after every earlier one has finished, failed or
    /// not. Writes are rare, so one queue covers every dashboard and
    /// profile.
    static func run<T>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor () -> Handoff<T> in
            await previous?.value
            return Handoff(value: await operation())
        }
        let done = Task { _ = await task.value }
        tail = done
        let result = await task.value.value
        // Drained: nothing to keep waiting on.
        if tail == done { tail = nil }
        return result
    }

    /// `run`, for an operation that throws.
    static func runThrowing<T>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let result: Result<T, Error> = await run {
            do { return .success(try await operation()) } catch { return .failure(error) }
        }
        return try result.get()
    }

    /// Carries a result (often a JSON dictionary) from the queue's task to
    /// its caller. Both run on the main actor.
    private struct Handoff<T>: @unchecked Sendable {
        let value: T
    }
}
