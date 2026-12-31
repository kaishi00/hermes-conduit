//
//  PhonePlaceViews.swift
//  Conduit
//
//  The place a reminder's alarm goes off at, on the card that asks about
//  it: what its name matched, and a sheet to pick another. Also the Apple
//  Maps address search, shared with the saved place editor in Settings.
//

import CoreLocation
import MapKit
import SwiftUI

extension PhoneResolvedPlace {
    init(saved place: LocationSavedPlace) {
        self.init(name: place.name, latitude: place.latitude, longitude: place.longitude, radius: place.radius)
    }

    /// An Apple Maps result. In mainland China Apple Maps answers in GCJ-02;
    /// the alarm is set in WGS-84 like the fixes (#1122).
    init(item: MKMapItem) {
        let coordinate = MapDatum.fromMap(item.placemark.coordinate)
        self.init(name: item.name, address: item.placemark.title,
                  latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

/// An address field and what Apple Maps finds for it, to pick one.
struct PlaceSearchList: View {
    /// Searched for as soon as it shows, when there's something to search.
    var initialQuery = ""
    /// Where results are looked for first; anywhere when nil.
    var centre: CLLocationCoordinate2D?
    let choose: (MKMapItem) -> Void

    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var isSearching = false
    @State private var message: String?
    @State private var searching: Task<Void, Never>?

    var body: some View {
        TextField("Search for an address", text: $query)
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.words)
            .submitLabel(.search)
            .onSubmit(search)
            .onAppear {
                guard query.isEmpty, !initialQuery.isEmpty else { return }
                query = initialQuery
                search()
            }
            .onDisappear { searching?.cancel() }
            .accessibilityIdentifier("place.search.field")
        if isSearching { ProgressView() }
        ForEach(results, id: \.self) { item in
            Button {
                // A search still running must not fill the list again.
                searching?.cancel()
                isSearching = false
                results = []
                choose(item)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name ?? "")
                    Text(verbatim: item.placemark.title ?? "")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        if let message {
            Text(message).scaledFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searching?.cancel()
        isSearching = true
        message = nil
        // The last search's addresses aren't this one's.
        results = []
        searching = Task {
            var found: [MKMapItem] = []
            var problem: String?
            do {
                found = Array(try await MapsKit.search(text, near: centre, span: MapsEngine.resolveSpan).prefix(8))
                if found.isEmpty { problem = AppLocalization.string("No matches.", table: .phone) }
            } catch let error as MKError where error.code == .placemarkNotFound {
                // How Apple Maps says nothing matched.
                problem = AppLocalization.string("No matches.", table: .phone)
            } catch {
                problem = AppLocalization.string("Couldn't search Apple Maps. Try again.", table: .phone)
            }
            // A newer search owns the list now.
            guard !Task.isCancelled else { return }
            results = found
            message = problem
            isSearching = false
        }
    }
}

/// What a place alarm's name matched, on the approval card. The card
/// approves only the place shown here.
struct PhonePlaceMatchRow: View {
    let name: String
    @Binding var place: PhoneResolvedPlace?
    let lookUp: @MainActor (String) async throws -> PhoneResolvedPlace

    @State private var problem: String?
    @State private var attempt = 0
    @State private var showsPicker = false
    /// Found while the picker covered the card: shown once it closes, as a
    /// yes is taken from then on.
    @State private var foundBehindPicker: PhoneResolvedPlace?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let place {
                Label {
                    Text(verbatim: place.summary)
                } icon: {
                    Image(systemName: "mappin.and.ellipse").accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("phone.change.place")
            } else if let problem {
                Text(problem).foregroundStyle(.secondary)
                Button(AppLocalization.string("Try again")) { attempt += 1 }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("phone.change.place-retry")
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(AppLocalization.string("Looking up the place…", table: .phone)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Button(place == nil ? AppLocalization.string("Choose a place", table: .phone)
                   : AppLocalization.string("Choose another place", table: .phone)) { showsPicker = true }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.change.choose-place")
        }
        .scaledFont(.caption)
        .task(id: "\(attempt)#\(name)") {
            // Already shown, before the card went away and came back.
            guard place == nil else { return }
            problem = nil
            do {
                let found = try await lookUp(name)
                // Picked by hand while this ran: that one stands.
                guard !Task.isCancelled, place == nil else { return }
                if showsPicker { foundBehindPicker = found } else { place = found }
            } catch {
                guard !Task.isCancelled, place == nil else { return }
                problem = PhoneSyncEngine.describe(error)
            }
        }
        .sheet(isPresented: $showsPicker, onDismiss: {
            if place == nil, let foundBehindPicker { place = foundBehindPicker }
            foundBehindPicker = nil
        }) {
            PhonePlacePicker(name: name) { chosen in
                var chosen = chosen
                chosen.isPicked = true
                place = chosen
                showsPicker = false
            } cancel: {
                showsPicker = false
            }
        }
    }
}

/// Picks the place an alarm goes off at: a saved place, or an address
/// found with Apple Maps.
struct PhonePlacePicker: View {
    let name: String
    let choose: (PhoneResolvedPlace) -> Void
    let cancel: () -> Void
    @State private var centre = CLLocationManager().location?.coordinate

    var body: some View {
        let saved = LocationSharingController.shared.places
        NavigationStack {
            SettingsDetailContainer {
                if !saved.isEmpty {
                    ConduitSettingsSection(title: AppLocalization.string("Saved places", table: .phone), symbol: "mappin.and.ellipse", tint: .red) {
                        ForEach(saved) { place in
                            Button {
                                choose(PhoneResolvedPlace(saved: place))
                            } label: {
                                Label {
                                    // Two places can share a name.
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: place.name)
                                        Text(verbatim: LocationSettingsText.kindTitle(place.kind) + " · " + LocationSettingsText.radius(place.radius))
                                            .scaledFont(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: place.kind.symbol).accessibilityHidden(true)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                ConduitSettingsSection(title: AppLocalization.string("Where", table: .phone), symbol: "map", tint: .blue) {
                    PlaceSearchList(initialQuery: name, centre: centre) { item in
                        choose(PhoneResolvedPlace(item: item))
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Choose a place", table: .phone))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                }
            }
        }
    }
}
