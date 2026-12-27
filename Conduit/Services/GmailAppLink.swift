//
//  GmailAppLink.swift
//  Conduit
//
//  Gmail on iOS registers no Universal Link for mail.google.com, so a web
//  link to a Gmail thread always opens Safari. Keeping the https URL in the
//  reply preserves Copy Link and macOS browser behavior; at tap time on iOS
//  we rewrite hex thread links that name an account into Gmail's custom
//  scheme when the Gmail app is installed, and fall back to https otherwise.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum GmailAppLink {
    /// Custom URL scheme registered by the Gmail iOS app (also declared in
    /// Info.plist under LSApplicationQueriesSchemes).
    static let scheme = "googlegmail"

    private static let gmailHost = "mail.google.com"

    /// Single-segment Gmail web views whose fragment is `#<view>/<hex-id>`.
    private static let singleLevelViews: Set<String> = [
        "all", "inbox", "sent", "drafts", "starred", "snoozed",
        "imp", "scheduled", "spam", "trash", "chats"
    ]

    /// Multi-segment Gmail web views whose fragment is `#<view>/<name...>/<hex-id>`.
    private static let multiLevelViews: Set<String> = [
        "label", "search", "category"
    ]

    /// Query keys on mail.google.com that indicate a non-conversation view
    /// (print view, compose) which should remain on the web client.
    private static let excludedQueryKeys: Set<String> = [
        "compose", "view"
    ]

    /// Converts a Gmail web conversation URL with a hex thread id and account
    /// email into a `googlegmail://conversation/` deep link. Returns `nil` for
    /// non-Gmail links, opaque `FMfcg...` web aliases, links without an
    /// account address, or non-conversation views.
    static func appURL(for url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let urlScheme = components.scheme?.lowercased(),
              urlScheme == "https" || urlScheme == "http",
              components.host?.lowercased() == gmailHost else {
            return nil
        }

        let queryItems = components.queryItems ?? []
        for item in queryItems {
            if excludedQueryKeys.contains(item.name.lowercased()) {
                return nil
            }
        }

        guard let pathAccount = validatedMailPathAccount(components.path) else {
            return nil
        }

        guard let account = resolvedAccount(queryItems: queryItems, pathAccount: pathAccount) else {
            return nil
        }

        guard let rawFragment = components.fragment,
              !rawFragment.isEmpty,
              !rawFragment.contains("?"),
              let hexToken = threadToken(fromFragment: rawFragment),
              let decimalID = decimalThreadID(fromHex: hexToken) else {
            return nil
        }

        var out = URLComponents()
        out.scheme = scheme
        out.host = "conversation"
        out.path = "/"
        out.queryItems = [
            URLQueryItem(name: "conversationID", value: "thread-f:\(decimalID)"),
            URLQueryItem(name: "account", value: account)
        ]
        return out.url
    }

    /// Returns the Gmail app URL when running on iOS (never on macOS /
    /// `isiOSAppOnMac`) and the device reports it can open `googlegmail://`.
    static func resolvedAppURL(
        for url: URL,
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
        canOpen: (URL) -> Bool
    ) -> URL? {
        guard !onMac, let candidate = appURL(for: url), canOpen(candidate) else {
            return nil
        }
        return candidate
    }

#if canImport(UIKit)
    @MainActor
    static func resolvedAppURL(
        for url: URL,
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac
    ) -> URL? {
        resolvedAppURL(for: url, onMac: onMac) { UIApplication.shared.canOpenURL($0) }
    }

    /// Attempts to open a Gmail thread link in the Gmail app on iOS, falling
    /// back to the original https URL if the hand-off fails. Returns `false`
    /// without opening anything when the URL does not qualify or Gmail is not
    /// installed, so callers can return `.systemAction` unchanged.
    @MainActor
    static func openIfApplicable(_ url: URL) -> Bool {
        guard let candidate = resolvedAppURL(for: url) else {
            return false
        }
        UIApplication.shared.open(candidate) { opened in
            guard !opened else { return }
            UIApplication.shared.open(url)
        }
        return true
    }

    /// Opens `url`, routing qualifying Gmail conversation links through the
    /// Gmail app on iOS with automatic fallback to `url`.
    @MainActor
    static func open(_ url: URL) {
        if !openIfApplicable(url) {
            UIApplication.shared.open(url)
        }
    }
#endif

    // MARK: - Parsing helpers

    /// Validates the `/mail[/ca][/u/<index-or-email>][/]` path shape.
    /// Returns `.some(nil)` when valid with no email in the path,
    /// `.some(email)` when `/u/<email>` carries a valid email, or `nil` when
    /// the path is not a Gmail web mailbox path.
    private static func validatedMailPathAccount(_ path: String) -> String?? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = segments.first, first.lowercased() == "mail" else {
            return nil
        }

        var index = 1
        if index < segments.count, segments[index].lowercased() == "ca" {
            index += 1
        }

        if index == segments.count {
            return .some(nil)
        }

        guard segments[index].lowercased() == "u", index + 2 == segments.count else {
            return nil
        }

        let userSegment = segments[index + 1]
        if !userSegment.isEmpty, userSegment.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return .some(nil)
        }
        if isValidEmail(userSegment) {
            return .some(userSegment)
        }
        return nil
    }

    private static func resolvedAccount(queryItems: [URLQueryItem], pathAccount: String?) -> String? {
        for item in queryItems where item.name.lowercased() == "authuser" {
            if let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               isValidEmail(value) {
                return value
            }
        }
        return pathAccount
    }

    private static func threadToken(fromFragment fragment: String) -> String? {
        let segments = fragment.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let view = segments.first?.lowercased() else { return nil }

        if singleLevelViews.contains(view) {
            return segments.count == 2 ? segments[1] : nil
        }
        if multiLevelViews.contains(view) {
            return segments.count >= 3 ? segments.last : nil
        }
        return nil
    }

    /// Gmail hex thread/message ids are 64-bit unsigned integers (12...16 hex
    /// digits in practice). Requiring at least 12 hex digits rejects opaque
    /// `FMfcg...` aliases and short hex words.
    private static func decimalThreadID(fromHex token: String) -> UInt64? {
        guard (12...16).contains(token.count),
              token.unicodeScalars.allSatisfy({ isASCIIHex($0) }),
              let value = UInt64(token, radix: 16),
              value > 0 else {
            return nil
        }
        return value
    }

    private static func isASCIIHex(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x46, 0x61...0x66: return true
        default: return false
        }
    }

    private static func isValidEmail(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else {
            return false
        }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              parts[1].contains("."),
              !parts[1].hasPrefix("."),
              !parts[1].hasSuffix(".") else {
            return false
        }
        return true
    }
}
