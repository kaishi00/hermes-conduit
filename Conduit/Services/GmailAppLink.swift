//
//  GmailAppLink.swift
//  Conduit
//
//  Gmail on iOS registers no Universal Link for mail.google.com, so a web
//  link to a Gmail thread always opens the browser. With Settings > Chat >
//  Gmail on (off until chosen), a tap on a hex thread link that names one
//  account opens it in the Gmail app when that is installed. The link itself
//  stays https, so Copy Link, previews and a long press keep the web address,
//  and anything unsure or refused opens as it always did.
//
//  Google doesn't document the conversation address. iOS says only whether an
//  app took it, so a conversation Gmail itself can't find gets no fallback.
//

import UIKit

enum GmailAppLink {
    /// Custom URL scheme registered by the Gmail iOS app (also declared in
    /// Info.plist under LSApplicationQueriesSchemes).
    static let scheme = "googlegmail"

    /// Settings > Chat > Gmail: kept on this device, as the app is, and off
    /// until the person turns it on.
    static let preferenceKey = "conduit.chat.opensGmailApp"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: preferenceKey)
    }

    /// A Mac runs no Gmail app, so the setting isn't offered there.
    static func isAvailable(onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        !onMac
    }

    private static let gmailHost = "mail.google.com"

    /// Single-segment Gmail web views whose fragment is `#<view>/<hex-id>`.
    private static let singleLevelViews: Set<String> = [
        "all", "inbox", "sent", "drafts", "starred", "snoozed",
        "imp", "scheduled", "spam", "trash"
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
    /// non-Gmail links, opaque `FMfcg...` web aliases, links that name no
    /// account address or more than one, or non-conversation views.
    static func appURL(for url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == gmailHost,
              components.user == nil, components.password == nil, components.port == nil else {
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

        // Split while still encoded: a label's own "/" or "?" (`Work%2FSub`)
        // isn't a separator.
        guard let rawFragment = components.percentEncodedFragment,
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
        // A plain "+" in a query can be read as a space (me+work@…).
        out.percentEncodedQuery = out.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return out.url
    }

    /// The Gmail app's address for a tap on `url`: only with the setting on,
    /// never on a Mac, and only when this device can open it.
    static func resolvedAppURL(
        for url: URL,
        enabled: Bool,
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
        canOpen: (URL) -> Bool
    ) -> URL? {
        guard enabled, isAvailable(onMac: onMac), let candidate = appURL(for: url), canOpen(candidate) else {
            return nil
        }
        return candidate
    }

    /// Opens a tapped Gmail conversation in the Gmail app, or `url` itself
    /// if the app doesn't take it. Returns `false` without opening anything
    /// for every other link, so callers open those as before.
    @MainActor
    static func openIfApplicable(
        _ url: URL,
        enabled: Bool = isEnabled(),
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
        canOpen: @MainActor (URL) -> Bool = { UIApplication.shared.canOpenURL($0) },
        open: @escaping @MainActor (URL, @escaping @MainActor (Bool) -> Void) -> Void = { url, done in
            UIApplication.shared.open(url) { done($0) }
        }
    ) -> Bool {
        guard let candidate = resolvedAppURL(for: url, enabled: enabled, onMac: onMac, canOpen: canOpen) else {
            return false
        }
        open(candidate) { opened in
            guard !opened else { return }
            open(url) { _ in }
        }
        return true
    }

    /// Opens a tapped link where no view's `openURL` does it.
    @MainActor
    static func open(_ url: URL) {
        if !openIfApplicable(url) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Parsing helpers

    /// Validates the `/mail[/ca][/u[/<index-or-email>]][/]` path shape.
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

        guard segments[index].lowercased() == "u" else { return nil }
        if index + 1 == segments.count {
            return .some(nil)
        }
        guard index + 2 == segments.count else { return nil }

        let userSegment = segments[index + 1]
        if !userSegment.isEmpty, userSegment.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return .some(nil)
        }
        if isValidEmail(userSegment) {
            return .some(userSegment)
        }
        return nil
    }

    /// The one account the link names. An `authuser` that isn't an address
    /// (`authuser=1`), or addresses that differ, leave it unsure: nil.
    private static func resolvedAccount(queryItems: [URLQueryItem], pathAccount: String?) -> String? {
        var named = queryItems.filter { $0.name.lowercased() == "authuser" }.map { $0.value ?? "" }
        if let pathAccount { named.append(pathAccount) }
        guard let account = named.first, named.allSatisfy({ isValidEmail($0) && $0.lowercased() == account.lowercased() }) else {
            return nil
        }
        return account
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
        value.range(
            of: #"\A[A-Za-z0-9._+'-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z"#,
            options: .regularExpression
        ) != nil
    }
}
