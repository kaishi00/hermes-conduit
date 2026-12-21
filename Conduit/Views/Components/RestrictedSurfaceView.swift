//
//  RestrictedSurfaceView.swift
//  Conduit
//
//  What a surface the server refused to this account shows instead of its
//  error (issue 5183, AccountRestrictions.swift): one lock, one sentence,
//  no Retry, no Update Hermes.
//

import SwiftUI

enum RestrictedSurfaceText {
    static var title: String {
        AppLocalization.string("Not available on this account")
    }

    static var detail: String {
        AppLocalization.string("The Hermes server you're signed in to doesn't open this to your account. Its owner can change that.")
    }

    static let symbol = "lock.fill"
}

/// A refused surface, full size: in place of a tab's or a page's content.
struct RestrictedSurfaceView: View {
    var body: some View {
        ContentUnavailableView {
            Label(RestrictedSurfaceText.title, systemImage: RestrictedSurfaceText.symbol)
        } description: {
            Text(RestrictedSurfaceText.detail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("restricted.surface")
    }
}
