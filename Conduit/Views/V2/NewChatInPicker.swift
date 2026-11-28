//
//  NewChatInPicker.swift
//  Conduit
//
//  New chat in, as a sheet that searches, once All has more bots than a
//  menu shows comfortably (desktop#610: a long column of bots to scroll and
//  read). A menu can't hold a search field, so past `menuLimit` the New
//  Chat button opens this list instead, with the same order (the one in
//  use first) and the same names. Bots match as on Bots Home (BotSearch).
//

import SwiftUI

struct NewChatInPicker: View {
    /// Up to this many bots, New chat in stays a menu.
    static let menuLimit = 8

    /// Whether New chat in, with these bots, is this sheet.
    static func searches(_ profiles: [String]) -> Bool {
        profiles.count > menuLimit
    }

    let profiles: [String]
    let name: (String) -> String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let shown = profiles.filter { BotSearch.matches([$0, name($0)], query: query) }
        NavigationStack {
            List {
                if shown.isEmpty {
                    Text(AppLocalization.string("No bots match"))
                        .foregroundStyle(.secondary)
                }
                ForEach(shown, id: \.self) { profile in
                    Button {
                        Haptics.medium()
                        dismiss()
                        onPick(profile)
                    } label: {
                        Text(name(profile))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
            }
            // A sheet: no tabs float over it, so iOS's own place.
            .searchable(text: $query, prompt: AppLocalization.string("Search bots"))
            .navigationTitle(AppLocalization.string("New chat in", table: .chat))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
