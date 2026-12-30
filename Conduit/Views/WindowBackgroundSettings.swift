//
//  WindowBackgroundSettings.swift
//  Conduit
//
//  Settings > Appearance > Window background (issue 3792, desktop#1265):
//  Glow, Picture, Solid or Gradient behind Conduit's screens, with a live
//  readability check. Applies to picks what's edited: the bot picked at the
//  top of Settings (the profile in use), which can keep its own or show the
//  Everywhere one, or Everywhere. The same page as Conduit for desktop's
//  (desktop/src/renderer/src/components/BackgroundSetting.tsx).
//

import PhotosUI
import SwiftUI
import UIKit

struct WindowBackgroundSettingsSection: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = ConduitBackgroundStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var scope: Scope = .everywhere
    @State private var editing: ConduitBackground.Mode = .dark
    @State private var pickedPicture: PhotosPickerItem?
    @State private var choosingPicture = false
    @State private var problem: String?
    /// The newest photo pick: an older one that finishes later is dropped.
    @State private var pictureRequest = 0

    enum Scope: Hashable { case bot, everywhere }

    private var windowMode: ConduitBackground.Mode { colorScheme == .dark ? .dark : .light }
    private var bot: ConduitBackgroundOwner? { ConduitBackgroundOwner(dashboard: appState.activeDashboardID, profile: appState.activeProfile) }
    private var botName: String { appState.profileDisplayName(appState.activeProfile) }
    private var editingBot: ConduitBackgroundOwner? { scope == .bot ? bot : nil }
    /// The pick being edited; nil while the bot shows the Everywhere one.
    private var background: ConduitBackground? {
        guard let editingBot else { return store.everywhere }
        return store.own(editingBot)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Window background", table: .settings), symbol: "photo.on.rectangle", tint: .conduitAccent) {
            Text("This device only")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            if bot != nil {
                Picker("Applies to", selection: $scope) {
                    Text(verbatim: botName).tag(Scope.bot)
                    Text("Everywhere").tag(Scope.everywhere)
                }
                .pickerStyle(.segmented)
            }
            scopeNote
            if let background {
                editor(background)
            } else if let editingBot {
                usesEverywhere(editingBot)
            }
            if let problem {
                Text(problem)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            editing = windowMode
            store.dropMissingPictures()
        }
        .onChange(of: appState.activeProfile) { _, _ in problem = nil }
        // On the card, not on the Choose button: the button is rebuilt when
        // the picture lands, and a picker attached there was dismissed into
        // a card that no longer took a tap.
        .photosPicker(isPresented: $choosingPicture, selection: $pickedPicture, matching: .images)
        .onChange(of: pickedPicture) { _, item in
            guard let item else { return }
            // Leave the selection set until Choose is tapped again. Clearing
            // it here, while the picker is still dismissing, rebuilt the card
            // under that dismissal and left it unable to take a tap: the
            // picture stayed, and it couldn't be changed or removed.
            pictureRequest += 1
            let request = pictureRequest
            Task { await keepPicture(item, request: request) }
        }
    }

    // MARK: Whose

    @ViewBuilder private var scopeNote: some View {
        if let editingBot {
            if store.own(editingBot) != nil {
                HStack(spacing: 6) {
                    Text("\(botName) has its own background.")
                    Button(AppLocalization.string("Reset")) {
                        Haptics.selection()
                        pictureRequest += 1
                        store.forget(editingBot)
                    }
                }
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            }
        } else {
            let owners = store.owners(on: appState.activeDashboardID)
            let names = appState.profiles.filter(owners.contains).map(appState.profileDisplayName)
            if !names.isEmpty {
                Text(names.count == 1
                     ? AppLocalization.string("\(names[0]) uses its own background.", table: .settings)
                     : AppLocalization.string("\(ListFormatter.localizedString(byJoining: names)) use their own background.", table: .settings))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func usesEverywhere(_ owner: ConduitBackgroundOwner) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(botName) uses the Everywhere background.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    Haptics.selection()
                    do {
                        pictureRequest += 1
                        try store.giveOwn(owner)
                        problem = nil
                    } catch {
                        problem = AppLocalization.string("Conduit couldn’t copy the picture.", table: .settings)
                    }
                } label: {
                    Text("Give \(botName) Its Own Background")
                }
                .buttonStyle(.bordered)
            }
            Spacer(minLength: 0)
            // What the bot really shows: an Everywhere pick that's only previewed leaves the glow.
            WindowBackgroundPreview(background: store.everywhere.isApplied(windowMode) ? store.everywhere : .glow, mode: windowMode, image: store.everywhere.isApplied(windowMode) ? store.image(store.everywhere.picture.v) : nil, small: true)
        }
    }

    private func save(_ next: ConduitBackground) {
        // A photo still loading loses to any edit made since it was picked.
        pictureRequest += 1
        if let editingBot { store.save(next, for: editingBot) } else { store.saveEverywhere(next) }
    }

    private func update(_ change: (inout ConduitBackground) -> Void) {
        guard let current = background else { return }
        var next = current
        change(&next)
        #if DEBUG
        W115Probe.note("update from \(current.kind) to \(next.kind)")
        #endif
        // A control reporting the value it already shows isn't a change.
        // Publishing it rebuilt the card, and the control reported it again.
        guard next != current else { return }
        save(next)
    }

    // MARK: The pick

    private func editor(_ background: ConduitBackground) -> some View {
        let mode = background.kind == .picture ? windowMode : editing
        return VStack(alignment: .leading, spacing: 12) {
            Picker(AppLocalization.string("Window background", table: .settings), selection: Binding(get: { background.kind }, set: { kind in
                Haptics.selection()
                update { $0.kind = kind }
            })) {
                Text("Glow").tag(ConduitBackground.Kind.glow)
                Text(AppLocalization.string("Picture")).tag(ConduitBackground.Kind.picture)
                Text("Solid").tag(ConduitBackground.Kind.solid)
                Text("Gradient").tag(ConduitBackground.Kind.gradient)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("windowBackground.kind")
            controls(background)
            WindowBackgroundPreview(background: background, mode: mode, image: store.image(background.picture.v), small: false)
            if let read = background.readability(mode) {
                check(background, read: read, mode: mode)
            }
            Text(background.kind == .glow
                 ? LocalizedStringKey("The soft light behind your chats follows the profile you’re in. Change a profile’s color in its Profiles sheet.")
                 : LocalizedStringKey("Cards, bars and the composer keep their look; the background shows behind and between them."))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func controls(_ background: ConduitBackground) -> some View {
        switch background.kind {
        case .glow:
            EmptyView()
        case .picture:
            pictureControls(background)
        case .solid:
            modeChoice
            ColorPicker(selection: colorBinding(background.solidPick(editing).color) { hex in update { $0.setSolid(editing, hex) } }, supportsOpacity: false) {
                Text(AppLocalization.string("Color"))
            }
            Text("Shades that read well")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                ForEach(ConduitBackgroundReadability.safeShades[editing] ?? [], id: \.self) { shade in
                    let picked = background.solidPick(editing).color == shade
                    Button {
                        Haptics.selection()
                        update { $0.setSolid(editing, shade) }
                    } label: {
                        Circle()
                            .fill(Color(rgb: ConduitBackgroundReadability.rgb(shade)))
                            .frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(picked ? Color.conduitAccent : Color.secondary.opacity(0.4), lineWidth: picked ? 2.5 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: shade))
                    .accessibilityAddTraits(picked ? .isSelected : [])
                }
            }
        case .gradient:
            let pick = background.gradientPick(editing)
            modeChoice
            ColorPicker(selection: colorBinding(pick.from) { hex in update { $0.setGradient(editing, from: hex) } }, supportsOpacity: false) {
                Text("Start color")
            }
            ColorPicker(selection: colorBinding(pick.to) { hex in update { $0.setGradient(editing, to: hex) } }, supportsOpacity: false) {
                Text("End color")
            }
            Button {
                Haptics.selection()
                update { $0.swapGradient(editing) }
            } label: {
                Label("Swap", systemImage: "arrow.left.arrow.right")
            }
            .buttonStyle(.borderless)
            slider(title: "Angle", value: pick.angle, range: 0...360, unit: "°") { angle in update { $0.setGradient(editing, angle: angle) } }
            Text("Presets")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ConduitBackgroundReadability.presets) { preset in
                        let colors = editing == .dark ? preset.dark : preset.light
                        let picked = pick.from == colors.0 && pick.to == colors.1
                        Button {
                            Haptics.selection()
                            update { $0.setGradient(editing, from: colors.0, to: colors.1) }
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(LinearGradient(colors: [Color(rgb: ConduitBackgroundReadability.rgb(colors.0)), Color(rgb: ConduitBackgroundReadability.rgb(colors.1))], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 54, height: 36)
                                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(picked ? Color.conduitAccent : Color.secondary.opacity(0.3), lineWidth: picked ? 2.5 : 1))
                                Text(preset.title)
                                    .scaledFont(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked ? .isSelected : [])
                    }
                }
            }
        }
    }

    private var modeChoice: some View {
        Picker("Colors for", selection: $editing) {
            Text("Dark mode").tag(ConduitBackground.Mode.dark)
            Text("Light mode").tag(ConduitBackground.Mode.light)
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder private func pictureControls(_ background: ConduitBackground) -> some View {
        let picture = background.picture
        if picture.v > 0 {
            Text(verbatim: "\(picture.name) · \(picture.width) × \(picture.height)")
                .scaledFont(.footnote)
                .lineLimit(1)
                .accessibilityIdentifier("windowBackground.pictureName")
        } else {
            Text("No picture chosen yet.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        HStack(spacing: 16) {
            Button {
                // A cleared selection is what makes picking the same photo
                // again report a change. Done as Choose opens, not while the
                // picker dismisses.
                pickedPicture = nil
                choosingPicture = true
            } label: {
                Text("Choose Picture…")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("windowBackground.choose")
            if picture.v > 0 {
                Button("Remove", role: .destructive) {
                    Haptics.selection()
                    // The pick lets go of the copy first, so a quit in between leaves only a copy the sweep removes.
                    update { $0.picture = ConduitBackground.PicturePick() }
                    store.removePicture(picture.v)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("windowBackground.remove")
            }
        }
        slider(title: "Dim", value: picture.dim, range: ConduitBackground.dimRange, unit: "%") { dim in update { $0.picture.dim = dim } }
        slider(title: "Blur", value: picture.blur, range: ConduitBackground.blurRange, unit: " pt") { blur in update { $0.picture.blur = blur } }
        Text("Kept in Conduit’s own storage on this device.")
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
    }

    private func slider(title: LocalizedStringKey, value: Double, range: ClosedRange<Double>, unit: String, set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .frame(minWidth: 52, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { set($0.rounded()) }), in: range, step: 1)
                .tint(.conduitAccent)
            Text(verbatim: "\(Int(value))\(unit)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 48, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    /// A hex pick as the system color picker's color, and its picks (Display P3 included) back as sRGB hex.
    private func colorBinding(_ hex: String, set: @escaping (String) -> Void) -> Binding<Color> {
        Binding(
            get: { Color(rgb: ConduitBackgroundReadability.rgb(hex)) },
            set: { color in
                guard let picked = ProfileGlowRGB(UIColor(color)) else { return }
                set(picked.hex.uppercased())
            }
        )
    }

    private func keepPicture(_ item: PhotosPickerItem, request: Int) async {
        let target = editingBot
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw ConduitBackgroundStore.PictureRefusal.decode }
            guard request == pictureRequest else { return }
            let kept = try store.keepPicture(data, name: AppLocalization.string("Photo", table: .settings))
            // A newer pick, or another bot or scope on screen now: this copy goes, and what's shown stays.
            guard request == pictureRequest, target == editingBot, let current = background else { store.removePicture(kept.v); return }
            let replaced = current.picture.v
            var next = current
            var picture = kept
            picture.dim = current.picture.dim
            picture.blur = current.picture.blur
            next.picture = picture
            next.kind = .picture
            save(next)
            // Every pick has a copy of its own (Give … Its Own Background copies it), so the one it replaced goes, once the new one is saved.
            store.removePicture(replaced)
            problem = nil
        } catch ConduitBackgroundStore.PictureRefusal.size {
            guard request == pictureRequest else { return }
            problem = AppLocalization.string("That picture is over 20 MB.", table: .settings)
        } catch {
            guard request == pictureRequest else { return }
            problem = AppLocalization.string("Conduit couldn’t use that picture.", table: .settings)
        }
    }

    // MARK: Readability

    private func check(_ background: ConduitBackground, read: ConduitBackgroundReadability, mode: ConduitBackground.Mode) -> some View {
        let title: LocalizedStringKey = read.level == .ok ? "Easy to read" : (read.level == .amber ? "Harder to read" : "Too hard to read")
        let tint: Color = read.level == .ok ? .green : (read.level == .amber ? .orange : .red)
        let accepted = background.kind == .solid ? background.solidPick(mode).acceptedLowContrast
            : background.kind == .gradient ? background.gradientPick(mode).acceptedLowContrast : false
        let safer = background.saferPick(mode)
        let saferDim = background.kind == .picture && !read.reads ? ConduitBackgroundReadability.dimToRead(background.picture, mode, from: background.picture.dim) : nil
        let dimPercent = saferDim.map { "\(Int($0))%" } ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: read.level == .ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(mode == .dark ? LocalizedStringKey("Checked for dark mode.") : LocalizedStringKey("Checked for light mode."))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Text("Text \(ConduitBackgroundReadability.show(read.text)) : 1")
                Text("Secondary text \(ConduitBackgroundReadability.show(read.secondary)) : 1")
            }
            .scaledFont(.footnote.monospacedDigit())
            if read.level == .red {
                Text("Text may be hard or impossible to read.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !read.reads, let safer {
                HStack(spacing: 12) {
                    Button {
                        Haptics.selection()
                        update { $0.applySaferShade(mode) }
                    } label: {
                        HStack(spacing: 6) {
                            ForEach(Array(safer.colors.enumerated()), id: \.offset) { _, color in
                                Circle().fill(Color(rgb: ConduitBackgroundReadability.rgb(color))).frame(width: 14, height: 14)
                            }
                            Text("Use a safer shade")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    if !accepted {
                        Button("Apply anyway") {
                            Haptics.selection()
                            update { $0.applyAnyway(mode) }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Text(accepted ? LocalizedStringKey("Applied as you picked it.") : LocalizedStringKey("Shown in the preview only until you choose."))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let saferDim {
                Button {
                    Haptics.selection()
                    update { $0.picture.dim = saferDim }
                } label: {
                    Text("Dim to \(dimPercent)")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

/// The screen in miniature, on the background as it'd be drawn, with text on it.
struct WindowBackgroundPreview: View {
    let background: ConduitBackground
    let mode: ConduitBackground.Mode
    let image: UIImage?
    let small: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if background.kind == .glow {
                Color(rgb: ConduitBackgroundReadability.ground(mode))
                    .overlay(RadialGradient(colors: [Color.conduitAccent.opacity(0.35), .clear], center: .top, startRadius: 4, endRadius: small ? 70 : 140))
            } else {
                ConduitBackgroundFill(background: background, mode: mode, image: image)
            }
            if !small {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Appearance").scaledFont(.subheadline.weight(.semibold))
                    Text("This device only").scaledFont(.caption).foregroundStyle(.secondary)
                    RoundedRectangle(cornerRadius: 6).fill(.thinMaterial).frame(height: 18)
                    RoundedRectangle(cornerRadius: 6).fill(.thinMaterial).frame(width: 110, height: 18)
                }
                .padding(12)
                .environment(\.colorScheme, mode == .dark ? .dark : .light)
            }
        }
        .frame(width: small ? 110 : nil, height: small ? 70 : 130)
        .frame(maxWidth: small ? nil : .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1))
        // A picture scaled to fill, then blurred, draws past this clip. The
        // clip only hides that: the spill stayed tappable and covered the
        // card, so with a picture set the kind, Remove and the sliders
        // couldn't be used. The miniature isn't a control.
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
