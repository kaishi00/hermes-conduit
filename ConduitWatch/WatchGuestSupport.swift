//
//  WatchGuestSupport.swift
//  Conduit Watch
//
//  What the guest code shared with the iPhone (Conduit/Services/Guests and
//  GuestChatModel) calls from the iPhone app, in the Watch's own form: its
//  Keychain item, and the pieces only a phone's composer has.
//

import Foundation
import Security

extension Data {
    init?(base64URL text: String) {
        guard let data = WatchToolSeal.data(base64URL: text) else { return nil }
        self = data
    }

    func base64URLEncoded() -> String { WatchToolSeal.base64URL(self) }
}

/// This Watch's guest records: its own keys, readable after the first unlock
/// (a Watch off the wrist is locked), never synced and never the iPhone's.
enum KeychainHelper {
    enum GuestAccessRead: Equatable {
        case empty
        case data(Data)
        case unreadable
    }

    struct GuestStorage {
        func readAccess() -> GuestAccessRead { KeychainHelper.read("guest-access.v1") }
        func saveAccess(_ data: Data) -> Bool { KeychainHelper.save(data, "guest-access.v1") }
        func clearAccess() -> Bool { KeychainHelper.clear("guest-access.v1") }
        func readNotices() -> GuestAccessRead { KeychainHelper.read("guest-notices.v1") }
        @discardableResult func saveNotices(_ data: Data) -> Bool { KeychainHelper.save(data, "guest-notices.v1") }
        @discardableResult func clearNotices() -> Bool { KeychainHelper.clear("guest-notices.v1") }
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.milim.conduit.watch-guest",
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> GuestAccessRead {
        var wanted = query(account)
        wanted[kSecReturnData as String] = true
        wanted[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(wanted as CFDictionary, &item) {
        case errSecSuccess: return (item as? Data).map(GuestAccessRead.data) ?? .unreadable
        case errSecItemNotFound: return .empty
        default: return .unreadable
        }
    }

    private static func save(_ data: Data, _ account: String) -> Bool {
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var added = query(account)
        added[kSecValueData as String] = data
        added[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
    }

    private static func clear(_ account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// The built-in end phrases in the Watch's language, as VoiceTypes.swift reads the iPhone's.
enum VoiceSpokenCommandDefaults {
    static var endConversationPhrases: [String] {
        let key = "Built-in end conversation phrases"
        let value = String(localized: "Built-in end conversation phrases")
        let phrases = value == key ? [] : VoiceSpokenCommands.canonicalizedPhraseList(value.components(separatedBy: "|"))
        return phrases.isEmpty ? VoiceSpokenCommands.previousDefaultEndConversationPhrases : phrases
    }
}

// The Watch pastes, shares and converts nothing: GuestChatModel's phone-only paths end here.

enum LongPasteOutcome {
    case attached
    case refused
}

enum PastedText {
    static let noFilesMessage = ""
    static func filename(now: Date) -> String { "pasted.txt" }
}

enum AttachmentStaging {
    static func writeJPEG(from source: URL, to destination: URL) -> Bool { false }
}
