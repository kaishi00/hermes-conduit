//
//  PageStorageBridge.swift
//  Conduit
//
//  `window.hermes.storage` for a Live Page opened by its id: `get(key)`,
//  `set(key, value)`, `remove(key)` and `keys()`, each a Promise, backed by
//  the page's data on the host (PagesClient's data routes), so a tracker or
//  a checklist remembers what the user did, as a Claude artifact's storage
//  does. A plain `::preview` page or a page written in a reply has none.
//
//  The page talks to the app through one message handler that answers
//  (WKScriptMessageHandlerWithReply): a value goes as JSON text, so what the
//  page gets back is what it saved. The data is read once and kept while the
//  page is open; a change goes to the host first and shows once it took.
//  `window.hermes.send` still answers `undelivered`: a page sends no prompt.
//

import Foundation
import WebKit

enum PageStorageBridge {
    static let messageHandlerName = "conduitPageStorage"
    /// The host's limit on a page's data, which a single value can't pass.
    static let maximumValueBytes = 256 * 1024

    /// What a page with storage is handed before its own scripts run: the
    /// same `window.hermes.send` as every page, and its storage.
    static let script = """
    <script>(function(){var h=window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.\(messageHandlerName);function call(op,key,value){if(!h)return Promise.reject(new Error('unavailable'));var m={op:op};if(key!==undefined)m.key=String(key);if(value!==undefined)m.value=value;return h.postMessage(m).then(function(r){return r==null?null:JSON.parse(r)},function(e){throw new Error(String(e&&e.message||e))})}window.hermes={maxLength:500,send:function(){return Promise.resolve({ok:false,error:'undelivered'})},storage:{get:function(k){return call('get',k)},set:function(k,v){var t;try{t=JSON.stringify(v)}catch(e){return Promise.reject(e)}if(t===undefined)return Promise.reject(new TypeError('not_json'));return call('set',k,t).then(function(){})},remove:function(k){return call('remove',k).then(function(){})},keys:function(){return call('keys')}}};})()</script>
    """
}

/// One open page's storage: its data read from the host once, answered
/// from here, and changed on the host first.
@MainActor
final class PageStorage {
    /// The codes a page's promise rejects with.
    enum Refusal: String, Error {
        case badRequest = "bad_request"
        case badKey = "bad_key"
        case tooLarge = "too_large"
        /// An older version opened read-only.
        case readOnly = "read_only"
        case gone
        case unavailable
    }

    let pageID: String
    let client: PagesClient
    /// An older version reads the page's data but can't change it.
    let readOnly: Bool
    private var data: [String: Any]?

    init(pageID: String, client: PagesClient, readOnly: Bool = false) {
        self.pageID = pageID
        self.client = client
        self.readOnly = readOnly
    }

    /// One call from the page: the JSON text its promise resolves with (nil
    /// for nothing), or the code it rejects with.
    func answer(_ body: Any) async -> (reply: String?, error: String?) {
        do {
            return (try await reply(to: body), nil)
        } catch let refusal as Refusal {
            return (nil, refusal.rawValue)
        } catch PagesClient.Failure.gone {
            return (nil, Refusal.gone.rawValue)
        } catch PagesClient.Failure.tooLarge {
            return (nil, Refusal.tooLarge.rawValue)
        } catch PagesClient.Failure.badKey {
            return (nil, Refusal.badKey.rawValue)
        } catch {
            return (nil, Refusal.unavailable.rawValue)
        }
    }

    private func reply(to body: Any) async throws -> String? {
        guard let message = body as? [String: Any], let op = message["op"] as? String else { throw Refusal.badRequest }
        let key = message["key"] as? String
        switch op {
        case "keys":
            return try Self.json(try await loaded().keys.sorted())
        case "get":
            let key = try Self.checked(key)
            guard let value = try await loaded()[key] else { return nil }
            return try Self.json(value)
        case "set":
            let key = try Self.checked(key)
            guard !readOnly else { throw Refusal.readOnly }
            guard let text = message["value"] as? String else { throw Refusal.badRequest }
            guard text.utf8.count <= PageStorageBridge.maximumValueBytes else { throw Refusal.tooLarge }
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) else {
                throw Refusal.badRequest
            }
            _ = try await loaded()
            try await client.setData(pageID, key: key, value: value)
            // Onto what's known now: another change may have landed meanwhile.
            data?[key] = value
            return nil
        case "remove":
            let key = try Self.checked(key)
            guard !readOnly else { throw Refusal.readOnly }
            _ = try await loaded()
            try await client.removeData(pageID, key: key)
            data?[key] = nil
            return nil
        default:
            throw Refusal.badRequest
        }
    }

    /// The page's data, read from the host the first time it's asked for.
    private func loaded() async throws -> [String: Any] {
        if let data { return data }
        let read = try await client.data(pageID)
        // Two calls that read at once both ask; the one that lands first is kept.
        if let data { return data }
        data = read
        return read
    }

    private static func checked(_ key: String?) throws -> String {
        guard let key, PagesClient.isDataKey(key) else { throw Refusal.badKey }
        return key
    }

    private static func json(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// The page's storage calls, answered by its `PageStorage`.
final class PageStorageHandler: NSObject, WKScriptMessageHandlerWithReply {
    private let storage: PageStorage

    init(_ storage: PageStorage) {
        self.storage = storage
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let body = message.body
        let storage = storage
        Task { @MainActor in
            let answer = await storage.answer(body)
            replyHandler(answer.reply, answer.error)
        }
    }
}
