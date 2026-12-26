//
//  DashboardConnectLink.swift
//  Conduit
//
//  A sign-in code for a dashboard:
//  `conduit://connect?url=<address>&username=<user>&password=<password>&name=<name>`,
//  scanned as a QR code or tapped as a link. Hermes makes one when asked
//  (ConnectionSetupPrompt.signInCode). It only fills in a sign-in: Conduit
//  asks first, nothing connects until the user taps Sign in, and nothing is
//  saved until the sign-in works. Only the address is required.
//
//  The name is what to call the dashboard ("Kitchen Mac"), for an address
//  that says nothing (an IP address, a tunnel's host): the sheet asks "Sign
//  in to <name>?" with the address under it, and a dashboard the code saves
//  takes it. It only names: the address alone decides where Conduit goes.
//
//  The password is a secret. The description leaves it out, and the link is
//  never logged or kept past the sheet that shows it.
//

import Foundation

struct DashboardConnectLink: Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    let id = UUID()
    /// The dashboard address as the code gave it, possibly without a scheme.
    let address: String
    let username: String?
    let password: String?
    /// What to call the dashboard, already cleaned up (displayName). Not a
    /// secret, but only a label: the address decides where Conduit goes.
    let name: String?
    /// A Cloudflare Access service token, from a computer that signed this
    /// phone in (ComputerSignIn.swift); a code Hermes made never has one.
    var cloudflare: LoginCloudflareState?
    /// Hermes' session token, from a computer that signed in with it
    /// (ComputerSignIn.swift): it fills the session token's form, which
    /// still asks first. A code Hermes made never has one.
    var sessionToken: String?

    static let host = "connect"

    init(address: String, username: String?, password: String?, name: String? = nil, cloudflare: LoginCloudflareState? = nil, sessionToken: String? = nil) {
        self.address = address
        self.username = username
        self.password = password
        self.name = Self.displayName(name)
        self.cloudflare = cloudflare
        self.sessionToken = sessionToken
    }

    /// Reads a `conduit://connect` link. An address is required; a field
    /// given twice makes the link unreadable rather than picking one.
    init?(url: URL) {
        guard url.scheme?.lowercased() == ConduitAppLink.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == Self.host,
              components.path.isEmpty || components.path == "/" else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String?? {
            let matches = items.filter { $0.name == name }
            guard matches.count <= 1 else { return .none }
            return .some(matches.first?.value)
        }
        guard case .some(let address) = value("url"),
              case .some(let username) = value("username"),
              case .some(let password) = value("password"),
              case .some(let name) = value("name") else { return nil }
        let trimmedAddress = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedAddress.isEmpty else { return nil }
        let trimmedUsername = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.address = trimmedAddress
        self.username = trimmedUsername.isEmpty ? nil : trimmedUsername
        // A password is used exactly as given.
        self.password = (password?.isEmpty ?? true) ? nil : password
        self.name = Self.displayName(name)
    }

    /// A code's name as Conduit shows it: line breaks and other control
    /// characters read as spaces, invisible formatting (a right-to-left
    /// override, say) is dropped, runs of spaces become one, and it is cut
    /// to the longest name Rename keeps, whole characters only. Nothing
    /// left is no name.
    static func displayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                cleaned.append(" ")
            // A zero-width joiner holds an emoji sequence together.
            case .format where scalar.value != 0x200D:
                continue
            default:
                cleaned.append(scalar)
            }
        }
        let words = String(cleaned).split(whereSeparator: \.isWhitespace)
        // A joiner with nothing to join (at either end, or alone) shows nothing.
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200D}"))
        let name = String(words.joined(separator: " ").prefix(SavedDashboardLabel.maxLength))
            .trimmingCharacters(in: edges)
        return name.isEmpty ? nil : name
    }

    var description: String {
        "DashboardConnectLink(address: \(address), username: \(username == nil ? "none" : "set"), password: \(password == nil ? "none" : "set"), name: \(name == nil ? "none" : "set"), cloudflare: \(cloudflare == nil ? "none" : "set"), sessionToken: \(sessionToken == nil ? "none" : "set"))"
    }

    var debugDescription: String { description }

    // MARK: Scans

    /// What a scanned code or tapped address says.
    enum Scan {
        /// A sign-in code: Conduit asks before signing in.
        case link(DashboardConnectLink)
        /// A plain dashboard address.
        case address(String)
        /// Conduit for desktop's code to sign this phone in (ComputerSignIn.swift).
        case computerSignIn(ComputerPairingLink)
        /// Not something Conduit can sign in to.
        case unreadable
    }

    /// Reads a QR code's text, or a URL recognized in text.
    static func scan(_ text: String) -> Scan {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return .unreadable }
        if let url = URL(string: trimmed), url.scheme?.lowercased() == ConduitAppLink.scheme {
            if let signIn = ComputerPairingLink(trimmed, kind: .signIn) { return .computerSignIn(signIn) }
            return DashboardConnectLink(url: url).map(Scan.link) ?? .unreadable
        }
        guard LoginAddress.candidates(trimmed).contains(where: { (try? ConnectionURLPolicy.normalizedBaseURL($0)) != nil }) else {
            return .unreadable
        }
        return .address(trimmed)
    }
}

extension LoginAddress {
    /// Whether an address names the computer it is typed on (localhost,
    /// 127.x, ::1). In a code Hermes made, that is Hermes' own computer,
    /// which the phone can't reach that way.
    static func isOnlyOnHermesComputer(_ typed: String) -> Bool {
        guard let host = URLComponents(string: bestGuess(typed))?.host?.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0"
            || host.hasPrefix("127.")
    }
}

extension AppState {
    /// A `conduit://connect` link opened Conduit or was tapped in a chat:
    /// the sign-in code sheet asks about it. Returns false for other links.
    func routeConnectLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == ConduitAppLink.scheme,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased() == DashboardConnectLink.host else {
            return false
        }
        // An unreadable code is still a connect link: it opens nothing else.
        if let link = DashboardConnectLink(url: url) {
            pendingConnectLink = link
        }
        return true
    }
}
