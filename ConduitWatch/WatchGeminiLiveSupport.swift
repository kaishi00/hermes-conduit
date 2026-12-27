//
//  WatchGeminiLiveSupport.swift
//  Conduit Watch
//
//  What the Gemini Live code shared with the iPhone (Shared/GeminiLive)
//  calls from the iPhone app, in the Watch's plain form: its text from the
//  Watch's own String Catalog, and errors as they describe themselves.
//

import Foundation

enum AppLocalization {
    static func string(_ keyAndValue: String.LocalizationValue, table: LocalizationTable? = nil, language: AppLanguage? = nil) -> String {
        String(localized: keyAndValue, table: table?.rawValue)
    }

    static var formattingLocale: Locale { .autoupdatingCurrent }
}

/// The one iPhone table this app carries, for the guest code they share.
enum LocalizationTable: String {
    case rooms = "Rooms"
}

/// The iPhone's App Language: the Watch always follows its own.
enum AppLanguage {}

enum UserFacingError {
    static func message(for error: Error) -> String {
        error.localizedDescription
    }
}
