//
//  BotPetViews.swift
//  Conduit
//
//  Hermes' pets (BotPets) as the phone draws them: small, in a chat's
//  working line and on Bots Home's faces, moving only while the bot works;
//  and the picker in Settings > Appearance and Edit Bot.
//

import SwiftUI

/// One pose of a pet's sheet, playing while `moving`, else its first frame.
struct PetSpriteView: View {
    let sheet: PetSheet
    let pose: PetPose
    let height: CGFloat
    var moving = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let (row, frames) = sheet.row(for: pose)
        let plays = moving && !reduceMotion && frames > 1
        let step = sheet.loopSeconds / Double(frames)
        let width = height * sheet.frameWidth / max(1, sheet.frameHeight)
        TimelineView(.animation(minimumInterval: step, paused: !plays)) { context in
            let column = plays ? Int(context.date.timeIntervalSinceReferenceDate / step) % frames : 0
            if let cell = sheet.cell(row: row, column: column) {
                Image(decorative: cell, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: width, height: height)
            } else {
                Color.clear.frame(width: width, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A bot's small pet, when it has one and this phone shows pets: nothing
/// otherwise, so the place it sits in keeps its own look.
struct BotPetMark: View {
    let profile: String
    var pose: PetPose = .idle
    var height: CGFloat = 22
    var moving = true
    /// Off where the view around it already follows the pet (the working line).
    var follows = true
    /// On beside a bot's face: the mark steps aside while the pet is the
    /// face itself (BotPets.picturesKey).
    var besideFace = false
    @ObservedObject private var pets = BotPets.shared
    @AppStorage(BotPets.shownKey) private var shown = true
    @AppStorage(BotPets.picturesKey) private var pictures = false

    var body: some View {
        Group {
            if shown, !(besideFace && pictures), let sheet = pets.pet(for: profile) {
                PetSpriteView(sheet: sheet, pose: pose, height: height, moving: moving && pose != .idle)
            }
        }
        .task(id: "\(profile)\u{1F}\(shown)\u{1F}\(follows)") {
            guard shown, follows else { return }
            await pets.follow(profile)
        }
    }
}

/// A bot's face as its pet, on its color, when this phone uses pets as
/// pictures and the bot has one; the face it'd have otherwise until then.
/// Still but where the face moves (Bots Home's portraits), as a moving
/// picture plays.
struct BotPetPicture<Face: View>: View {
    let profile: String
    let size: CGFloat
    let moving: Bool
    let background: Color
    @ViewBuilder let face: () -> Face
    @ObservedObject private var pets = BotPets.shared
    @AppStorage(BotPets.shownKey) private var shown = true
    @AppStorage(BotPets.picturesKey) private var pictures = false

    var body: some View {
        Group {
            if shown, pictures, let sheet = pets.pet(for: profile) {
                ZStack {
                    background.opacity(0.35)
                    PetSpriteView(sheet: sheet, pose: .idle, height: size * 0.92, moving: moving)
                }
            } else {
                face()
            }
        }
        .task(id: "\(pets.current().dashboard)\u{1F}\(profile)\u{1F}\(shown && pictures)") {
            guard shown, pictures else { return }
            await pets.follow(profile)
        }
    }
}

/// Settings > Appearance's Pets card: whether this phone shows pets, and
/// the Settings bot's pet.
struct BotPetsSettingsSection: View {
    let profile: String
    let botTitle: String
    @AppStorage(BotPets.shownKey) private var shown = true
    @AppStorage(BotPets.picturesKey) private var pictures = false

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Pets", table: .bots), symbol: "pawprint", tint: .orange) {
            Text("Hermes’ pets (petdex) show beside each bot while it works: in a chat’s working line and on Bots Home. Each bot keeps its own pet on its Hermes; the switch is for this device only.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Show Pets", isOn: $shown)
                .tint(.conduitAccent)
            Toggle(isOn: $pictures) {
                Text("Use Pets as Bots’ Pictures")
                Text("A bot with a pet shows it in place of its picture, moving on Bots Home.")
            }
            .tint(.conduitAccent)
            .disabled(!shown)
            Text(AppLocalization.string("\(botTitle)’s pet", table: .bots))
                .scaledFont(.subheadline.weight(.semibold))
            BotPetPicker(profile: profile)
        }
    }
}

/// A bot's pet: which it has, and the gallery to pick another or none.
struct BotPetPicker: View {
    let profile: String
    @ObservedObject private var pets = BotPets.shared
    @State private var choosing = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        let sheet = pets.pet(for: profile)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let sheet {
                    PetSpriteView(sheet: sheet, pose: .idle, height: 44, moving: false)
                    Text(verbatim: sheet.displayName)
                        .scaledFont(.body)
                } else if !pets.served {
                    Text(AppLocalization.string("This Hermes has no pets. They come with a newer Hermes.", table: .bots))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                } else if pets.isRead(profile) {
                    Text(AppLocalization.string("No pet", table: .bots))
                        .foregroundStyle(.secondary)
                } else if pets.isSettled(profile) {
                    Text(AppLocalization.string("Couldn’t read this bot’s pet. It’s read again shortly.", table: .bots))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
                Spacer(minLength: 8)
                if working { ProgressView() }
            }
            if pets.served {
                HStack(spacing: 10) {
                    Button(sheet == nil ? AppLocalization.string("Choose a Pet…", table: .bots)
                                                                : AppLocalization.string("Change Pet…", table: .bots)) {
                        Haptics.light()
                        choosing = true
                    }
                    .buttonStyle(.bordered)
                    if sheet != nil {
                        Button(AppLocalization.string("Remove Pet", table: .bots), role: .destructive) {
                            Haptics.light()
                            Task { await run { try await pets.turnOff(for: profile) } }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .disabled(working || !pets.isSettled(profile))
            }
            if let error {
                Text(error)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .task(id: profile) { await pets.follow(profile) }
        .sheet(isPresented: $choosing) {
            PetGallerySheet(profile: profile) { slug in
                choosing = false
                Task { await run { try await pets.choose(slug, for: profile) } }
            }
        }
    }

    private func run(_ action: () async throws -> Void) async {
        working = true
        error = nil
        do {
            try await action()
            Haptics.success()
        } catch {
            self.error = error.localizedDescription
            Haptics.error()
        }
        working = false
    }
}

/// Hermes' gallery, searchable: a tap gives the bot that pet.
private struct PetGallerySheet: View {
    let profile: String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var gallery: PetGallery?
    @State private var error: String?
    @State private var attempt = 0
    @State private var query = ""

    var body: some View {
        NavigationStack {
            Group {
                if let gallery {
                    let shown = gallery.ranked(query)
                    if gallery.pets.isEmpty {
                        ContentUnavailableView(
                            AppLocalization.string("No Pets Yet", table: .bots),
                            systemImage: "pawprint",
                            description: Text(AppLocalization.string("This Hermes has no pets to pick from.", table: .bots))
                        )
                    } else {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 12)], spacing: 12) {
                                ForEach(shown) { pet in
                                    PetGalleryCell(profile: profile, pet: pet, isActive: pet.slug == gallery.active && gallery.enabled) {
                                        Haptics.light()
                                        onPick(pet.slug)
                                    }
                                }
                            }
                            .padding(16)
                        }
                    }
                } else if let error {
                    ContentUnavailableView {
                        Label(AppLocalization.string("Couldn’t Load Pets", table: .bots), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: error)
                    } actions: {
                        Button(AppLocalization.string("Try Again")) {
                            self.error = nil
                            attempt += 1
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(AppLocalization.string("Pets", table: .bots))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: AppLocalization.string("Search pets", table: .bots))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
            .task(id: attempt) {
                do {
                    gallery = try await BotPets.shared.gallery(profile)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

/// One pet in the gallery, its picture read through Hermes once.
private struct PetGalleryCell: View {
    let profile: String
    let pet: PetGalleryEntry
    let isActive: Bool
    let action: () -> Void
    @State private var picture: UIImage?

    /// Read once per pet while the app runs, by dashboard, bot and pet:
    /// a profile's own pets (a hatched one) can share a slug with another's.
    @MainActor private static var pictures: [String: UIImage] = [:]
    private var pictureKey: String { "\(BotPets.key(dashboard: BotPets.shared.current().dashboard, profile: profile))\n\(pet.slug)" }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    if let picture {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "pawprint")
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 64, height: 70)
                Text(verbatim: pet.displayName)
                    .scaledFont(.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 110)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemBackground)))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.conduitAccent, lineWidth: isActive ? 2 : 0)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: pet.displayName))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .task(id: pictureKey) {
            let key = pictureKey
            if let kept = Self.pictures[key] {
                picture = kept
                return
            }
            if let read = await BotPets.shared.thumb(profile, pet: pet) {
                Self.pictures[key] = read
                picture = read
            }
        }
    }
}
