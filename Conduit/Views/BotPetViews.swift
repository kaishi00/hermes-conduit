//
//  BotPetViews.swift
//  Conduit
//
//  Hermes' pets (BotPets) as the phone draws them: small, in a chat's
//  working line and on Bots Home's faces, moving only while the bot works;
//  and the picker in Settings > Appearance and Edit Bot.
//

import PhotosUI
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

extension PetPose {
    /// A call's moment as the bot's pet acts it: listening waits on you,
    /// speaking waves, connecting runs, a failed call droops; muted, idle
    /// and ending rest.
    init(call phase: LiveVoiceCallPhase) {
        switch phase {
        case .connecting: self = .run
        case .listening: self = .waiting
        case .speaking: self = .wave
        case .failed: self = .failed
        case .idle, .muted, .ending: self = .idle
        }
    }
}

/// A bot's small pet, when it has one and this phone shows pets: nothing
/// otherwise, so the place it sits in keeps its own look.
struct BotPetMark: View {
    let profile: String
    /// A far combined dashboard's bot: its pet is read from that dashboard.
    var dashboard: UUID? = nil
    var pose: PetPose = .idle
    var height: CGFloat = 22
    var moving = true
    /// Off where the view around it already follows the pet (the working line).
    var follows = true
    /// On beside a bot's face: the mark steps aside while the pet is the
    /// face itself (BotPets.picturesKey).
    var besideFace = false
    /// Inside a tab that holds its updates back (Bots Home), the Pets
    /// settings are read through them, which list the keys
    /// (`BotRosterHost.defaultsKeys`); elsewhere (a chat's working line)
    /// through `@AppStorage`, which redraws on every write to the defaults.
    @Environment(\.v2ShownUpdates) private var held

    var body: some View {
        if let held {
            BotPetMarkHeld(mark: self, updates: held)
        } else {
            BotPetMarkLive(mark: self)
        }
    }

    fileprivate func drawn(shown: Bool, pictures: Bool, pets: BotPets) -> some View {
        Group {
            if shown, !(besideFace && pictures), let sheet = pets.pet(for: profile, on: dashboard) {
                PetSpriteView(sheet: sheet, pose: pose, height: height, moving: moving && pose != .idle)
            }
        }
        .task(id: "\(dashboard?.uuidString ?? "")\u{1F}\(pets.place(dashboard).dashboard)\u{1F}\(profile)\u{1F}\(shown)\u{1F}\(follows)") {
            guard shown, follows else { return }
            await pets.follow(profile, on: dashboard)
        }
    }
}

/// BotPetMark following a tab's held updates.
private struct BotPetMarkHeld: View {
    let mark: BotPetMark
    @ObservedObject var updates: V2ShownUpdates
    @ObservedObject private var pets = BotPets.shared

    var body: some View {
        mark.drawn(
            shown: updates.defaults.object(forKey: BotPets.shownKey) as? Bool ?? true,
            pictures: updates.defaults.bool(forKey: BotPets.picturesKey),
            pets: pets
        )
    }
}

/// BotPetMark outside a held tab.
private struct BotPetMarkLive: View {
    let mark: BotPetMark
    @ObservedObject private var pets = BotPets.shared
    @AppStorage(BotPets.shownKey) private var shown = true
    @AppStorage(BotPets.picturesKey) private var pictures = false

    var body: some View {
        mark.drawn(shown: shown, pictures: pictures, pets: pets)
    }
}

/// A bot's face as its pet, on its color, when this phone uses pets as
/// pictures and the bot has one; the face it'd have otherwise until then.
/// Still but where the face moves (Bots Home's portraits), as a moving
/// picture plays.
struct BotPetPicture<Face: View>: View {
    let profile: String
    /// A far combined dashboard's bot: its pet is read from that dashboard.
    var dashboard: UUID? = nil
    let size: CGFloat
    let moving: Bool
    let background: Color
    @ViewBuilder let face: () -> Face
    /// Inside a tab that holds its updates back (Bots Home's portraits),
    /// the Pets settings are read through them, as `BotPetMark` does.
    @Environment(\.v2ShownUpdates) private var held

    var body: some View {
        if let held {
            BotPetPictureHeld(picture: self, updates: held)
        } else {
            BotPetPictureLive(picture: self)
        }
    }

    fileprivate func drawn(shown: Bool, pictures: Bool, pets: BotPets) -> some View {
        Group {
            if shown, pictures, let sheet = pets.pet(for: profile, on: dashboard) {
                ZStack {
                    background.opacity(0.35)
                    PetSpriteView(sheet: sheet, pose: .idle, height: size * 0.92, moving: moving)
                }
            } else {
                face()
            }
        }
        .task(id: "\(pets.place(dashboard).dashboard)\u{1F}\(profile)\u{1F}\(shown && pictures)") {
            guard shown, pictures else { return }
            await pets.follow(profile, on: dashboard)
        }
    }
}

/// BotPetPicture following a tab's held updates.
private struct BotPetPictureHeld<Face: View>: View {
    let picture: BotPetPicture<Face>
    @ObservedObject var updates: V2ShownUpdates
    @ObservedObject private var pets = BotPets.shared

    var body: some View {
        picture.drawn(
            shown: updates.defaults.object(forKey: BotPets.shownKey) as? Bool ?? true,
            pictures: updates.defaults.bool(forKey: BotPets.picturesKey),
            pets: pets
        )
    }
}

/// BotPetPicture outside a held tab.
private struct BotPetPictureLive<Face: View>: View {
    let picture: BotPetPicture<Face>
    @ObservedObject private var pets = BotPets.shared
    @AppStorage(BotPets.shownKey) private var shown = true
    @AppStorage(BotPets.picturesKey) private var pictures = false

    var body: some View {
        picture.drawn(shown: shown, pictures: pictures, pets: pets)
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
            SettingsScopeLine(.profile)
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
    @State private var canHatch = false
    @State private var hatching = false
    @State private var naming: PetGalleryEntry?
    @State private var newName = ""
    @State private var deleting: PetGalleryEntry?
    @State private var shared: SharedPetFile?
    @State private var busy: String?
    @State private var actionError: String?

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
                                    PetGalleryCell(profile: profile, pet: pet, isActive: pet.slug == gallery.active && gallery.enabled,
                                                   isBusy: busy == pet.slug) {
                                        Haptics.light()
                                        onPick(pet.slug)
                                    }
                                    .contextMenu { manageMenu(pet) }
                                }
                            }
                            .padding(16)
                            if let actionError {
                                Text(verbatim: actionError)
                                    .scaledFont(.footnote)
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 16)
                            }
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
                if canHatch {
                    ToolbarItem(placement: .primaryAction) {
                        Button(AppLocalization.string("Hatch…", table: .bots)) {
                            Haptics.light()
                            hatching = true
                        }
                    }
                }
            }
            .task(id: "\(profile)\u{1F}\(attempt)") {
                do {
                    gallery = try await BotPets.shared.gallery(profile)
                } catch {
                    self.error = error.localizedDescription
                }
                // Asked again with each Try Again, so a sheet opened before the connection still offers Hatch….
                canHatch = await BotPets.shared.canHatch(profile)
            }
            .sheet(isPresented: $hatching) {
                PetHatchSheet(profile: profile) {
                    hatching = false
                    attempt += 1
                }
            }
            .sheet(item: $shared) { file in
                PetShareSheet(url: file.url)
            }
            .alert(AppLocalization.string("Rename Pet", table: .bots), isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
                TextField(AppLocalization.string("Name"), text: $newName)
                Button(AppLocalization.string("Cancel"), role: .cancel) { naming = nil }
                Button(AppLocalization.string("Rename")) {
                    if let pet = naming { manage(pet) { try await rename(pet) } }
                    naming = nil
                }
            }
            .confirmationDialog(
                AppLocalization.string("Delete this pet for good? Hermes hatched it, so it can’t be installed again.", table: .bots),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Delete Pet", table: .bots), role: .destructive) {
                    if let pet = deleting { manage(pet) { try await remove(pet) } }
                    deleting = nil
                }
            }
        }
    }

    /// A pet's long-press menu: uninstall an installed petdex pet; rename,
    /// export or delete one Hermes hatched (Hermes renames and exports only those).
    @ViewBuilder
    private func manageMenu(_ pet: PetGalleryEntry) -> some View {
        if pet.installed {
            if pet.generated {
                Button {
                    newName = pet.displayName
                    naming = pet
                } label: { Label(AppLocalization.string("Rename…"), systemImage: "pencil") }
                Button {
                    manage(pet) { shared = SharedPetFile(url: try await BotPets.shared.export(pet.slug, for: profile)) }
                } label: { Label(AppLocalization.string("Export…", table: .bots), systemImage: "square.and.arrow.up") }
                Button(role: .destructive) { deleting = pet } label: {
                    Label(AppLocalization.string("Delete Pet", table: .bots), systemImage: "trash")
                }
            } else {
                Button(role: .destructive) { manage(pet) { try await remove(pet) } } label: {
                    Label(AppLocalization.string("Uninstall", table: .bots), systemImage: "trash")
                }
            }
        }
    }

    private func manage(_ pet: PetGalleryEntry, _ action: @escaping () async throws -> Void) {
        // One action at a time, so one's end doesn't clear another's busy mark.
        guard busy == nil else { return }
        Task {
            busy = pet.slug
            actionError = nil
            do {
                try await action()
                Haptics.success()
            } catch {
                actionError = error.localizedDescription
                Haptics.error()
            }
            busy = nil
        }
    }

    private func remove(_ pet: PetGalleryEntry) async throws {
        try await BotPets.shared.remove(pet.slug, for: profile)
        gallery = gallery?.without(pet.slug)
    }

    private func rename(_ pet: PetGalleryEntry) async throws {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != pet.displayName else { return }
        let renamed = try await BotPets.shared.rename(pet.slug, to: name, for: profile)
        guard var held = gallery else { return }
        if held.active == pet.slug { held.active = renamed.slug }
        held.pets = held.pets.map { entry in
            guard entry.slug == pet.slug else { return entry }
            return PetGalleryEntry(slug: renamed.slug, displayName: renamed.displayName, installed: entry.installed,
                                   spritesheetURL: entry.spritesheetURL, curated: entry.curated, generated: entry.generated)
        }
        gallery = held
    }
}

/// An exported pet's zip, for the share sheet.
private struct SharedPetFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct PetShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Hatching a new pet with Hermes' image model, as Hermes Desktop does: a
/// description or a picture, four first looks, one picked and named, hatched
/// (a few minutes), then kept as the bot's pet or let go.
struct PetHatchSheet: View {
    let profile: String
    let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var picked: PhotosPickerItem?
    @State private var reference: String?
    @State private var referenceImage: UIImage?
    @State private var token: String?
    @State private var looks: [PetDraftLook] = []
    @State private var chosen: Int?
    @State private var name = ""
    @State private var hatched: (slug: String, sheet: PetSheet?)?
    @State private var step: Step = .describe
    @State private var cancelToken: String?
    @State private var error: String?
    @State private var work: Task<Void, Never>?
    /// A picked photo still loading: Draw Looks waits for it.
    @State private var loadingPicture = false
    /// Let It Go deleting the hatched pet: Keep waits.
    @State private var lettingGo = false

    enum Step { case describe, drawing, picking, hatching, hatched, keeping }

    var body: some View {
        NavigationStack {
            Form {
                switch step {
                case .describe:
                    Section {
                        TextField(AppLocalization.string("A sleepy red panda in a scarf", table: .bots), text: $prompt, axis: .vertical)
                            .lineLimit(1...4)
                        PhotosPicker(selection: $picked, matching: .images) {
                            Label(referenceImage == nil ? AppLocalization.string("Add a Picture…", table: .bots)
                                                        : AppLocalization.string("Change Picture…", table: .bots), systemImage: "photo")
                        }
                        if let referenceImage {
                            HStack {
                                Image(uiImage: referenceImage).resizable().scaledToFit().frame(height: 60)
                                Spacer()
                                Button(AppLocalization.string("Remove Picture", table: .bots), role: .destructive) {
                                    picked = nil
                                    reference = nil
                                    self.referenceImage = nil
                                }
                            }
                        }
                    } footer: {
                        Text(AppLocalization.string("Describe the pet, or give a picture for it to look like. Hermes’ image model draws four looks to pick from; hatching one takes a few minutes.", table: .bots))
                    }
                case .drawing, .picking, .hatching:
                    Section {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
                            ForEach(0..<4, id: \.self) { slot in
                                if slot < looks.count {
                                    let look = looks[slot]
                                    Button {
                                        Haptics.light()
                                        chosen = look.index
                                    } label: {
                                        Image(uiImage: look.image).resizable().scaledToFit()
                                            .frame(maxWidth: .infinity, minHeight: 110)
                                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemBackground)))
                                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(Color.conduitAccent, lineWidth: chosen == look.index ? 2 : 0))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(step != .picking)
                                    .accessibilityLabel(Text(AppLocalization.string("Look \(String(slot + 1))", table: .bots)))
                                    .accessibilityAddTraits(chosen == look.index ? .isSelected : [])
                                } else {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color(.secondarySystemBackground))
                                        .frame(minHeight: 110)
                                        .overlay(ProgressView())
                                }
                            }
                        }
                        if step == .picking {
                            TextField(AppLocalization.string("Name"), text: $name)
                        }
                    } footer: {
                        Text(step == .drawing ? AppLocalization.string("Drawing four looks…", table: .bots)
                             : step == .hatching ? AppLocalization.string("Hatching… This takes a few minutes; you can leave this open.", table: .bots)
                             : AppLocalization.string("Pick a look and name it.", table: .bots))
                    }
                case .hatched, .keeping:
                    Section {
                        HStack(alignment: .bottom, spacing: 14) {
                            if let sheet = hatched?.sheet {
                                PetSpriteView(sheet: sheet, pose: .wave, height: 96)
                            }
                            Text(verbatim: hatched?.sheet?.displayName ?? name)
                                .scaledFont(.headline)
                        }
                    }
                }
                if let error {
                    Text(verbatim: error).scaledFont(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle(AppLocalization.string("Hatch a New Pet", table: .bots))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cancelTitle) { Task { if await letGo() { dismiss() } } }
                        .disabled(step == .keeping || lettingGo)
                }
                ToolbarItem(placement: .confirmationAction) { primaryButton }
            }
            .onChange(of: picked) { _, item in
                loadingPicture = item != nil
                guard let item else { return }
                Task { await loadReference(item) }
            }
        }
        .interactiveDismissDisabled(step != .describe)
    }

    private var cancelTitle: String {
        switch step {
        case .hatched: return AppLocalization.string("Let It Go", table: .bots)
        case .drawing, .hatching: return AppLocalization.string("Stop")
        default: return AppLocalization.string("Cancel")
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch step {
        case .describe:
            Button(AppLocalization.string("Draw Looks", table: .bots)) { draw() }
                .disabled(loadingPicture || (prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reference == nil))
        case .picking:
            Button(AppLocalization.string("Hatch", table: .bots)) { hatch() }
                .disabled(chosen == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        case .hatched:
            Button(AppLocalization.string("Keep", table: .bots)) { keep() }
                .disabled(lettingGo)
        case .drawing, .hatching, .keeping:
            ProgressView()
        }
    }

    private func loadReference(_ item: PhotosPickerItem) async {
        error = nil
        let data = try? await item.loadTransferable(type: Data.self)
        // A newer pick, or Remove Picture, came while this one loaded.
        guard picked == item else { return }
        loadingPicture = false
        guard let data, let image = UIImage(data: data),
              let jpeg = image.preparingThumbnail(of: CGSize(width: 1024, height: 1024))?.jpegData(compressionQuality: 0.85)
                ?? image.jpegData(compressionQuality: 0.85) else {
            error = AppLocalization.string("That picture couldn’t be read.", table: .bots)
            // Let go, so the same picture can be picked again.
            picked = nil
            return
        }
        referenceImage = image
        reference = "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    private func draw() {
        let words = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        error = nil
        step = .drawing
        looks = []
        work = Task {
            do {
                let drawn = try await BotPets.shared.draftLooks(profile, prompt: words, reference: reference)
                guard !Task.isCancelled else { return }
                token = drawn.token
                looks = drawn.looks
                chosen = drawn.looks.first?.index
                name = PetHatchName.from(words)
                step = .picking
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                step = .describe
            }
        }
    }

    private func hatch() {
        guard let token, let chosen else { return }
        let cancel = UUID().uuidString
        cancelToken = cancel
        error = nil
        step = .hatching
        let words = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The hatch itself isn't cancelled by Stop: Hermes may finish before
        // pet.cancel reaches it, and what it made must come back to be let go.
        let request = Task { try await BotPets.shared.hatch(profile, token: token, index: chosen, name: given, prompt: words, cancel: cancel) }
        work = Task {
            do {
                let made = try await request.value
                if Task.isCancelled {
                    // Stopped while Hermes went on: what it made is let go, from a
                    // task of its own, since this cancelled one can't send.
                    Task { try? await BotPets.shared.remove(made.slug, for: profile) }
                    return
                }
                hatched = made
                step = .hatched
                Haptics.success()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                step = .picking
            }
        }
    }

    private func keep() {
        guard let slug = hatched?.slug else { return }
        step = .keeping
        Task {
            do {
                try await BotPets.shared.choose(slug, for: profile)
                Haptics.success()
                onDone()
            } catch {
                self.error = error.localizedDescription
                step = .hatched
            }
        }
    }

    /// Stops what's on its way, or deletes a hatched pet not kept. False
    /// when the delete failed: the sheet stays, showing why, to try again.
    private func letGo() async -> Bool {
        work?.cancel()
        switch step {
        // Drawing can't be stopped from here: Hermes names its token only in pet.generate.progress, which the
        // phone doesn't hear, and sweeps the drafts itself.
        case .hatching:
            if let cancelToken { await BotPets.shared.cancelHatch(profile, token: cancelToken) }
        case .hatched:
            guard let slug = hatched?.slug else { return true }
            lettingGo = true
            defer { lettingGo = false }
            do {
                try await BotPets.shared.remove(slug, for: profile)
            } catch {
                self.error = error.localizedDescription
                return false
            }
        default:
            break
        }
        return true
    }
}

/// One pet in the gallery, its picture read through Hermes once.
private struct PetGalleryCell: View {
    let profile: String
    let pet: PetGalleryEntry
    let isActive: Bool
    var isBusy = false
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
                    if isBusy { ProgressView() }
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
        // Not picked while it's being deleted or renamed.
        .disabled(isBusy)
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
