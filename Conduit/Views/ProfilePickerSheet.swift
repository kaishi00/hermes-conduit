//
//  ProfilePickerSheet.swift
//  Conduit
//

import PhotosUI
import SwiftUI

struct ProfilePickerSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The V2 bar's sheet carries the way into All while Current only leaves
    /// it one chip. The classic sidebar presents this same sheet, so it passes
    /// false: its chips are always drawn, the All view doesn't exist there, and
    /// a synced Current only from another device shouldn't offer a row that
    /// would change nothing this list shows.
    var offersAllChatsRow = false
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var isReordering = false
    /// Saved dashboards, read on task and on registry/connection changes
    /// (Keychain reads stay off the render path).
    @State private var dashboardRows: [SavedDashboardRowModel] = []
    @State private var switchingToDashboard: UUID?
    /// The sheet closed for a switch once its dashboard connected; the
    /// switch's end doesn't close it again.
    @State private var closedForConnectedSwitch = false
    /// A pick made during a call, waiting on the user's answer (issue 2390).
    @State private var pendingCallEndingSwitch: CallEndingSwitch?
    /// The bar's Profiles preference: Current only leaves one chip, so the All
    /// chip is out of the bar whenever All chats is off, and this sheet is
    /// where the bar sends a tap.
    @AppStorage(V2SessionsBarPreferences.Profiles.key) private var profilesPreference = V2SessionsBarPreferences.Profiles.defaultValue

    private var visibleProfiles: [String] {
        appState.profiles.isEmpty ? [appState.activeProfile] : appState.profiles
    }

    private var photosFootnote: String {
        appState.profilePhotosLiveOnHermes
            ? AppLocalization.string("Sessions and settings follow the active profile. Photos are saved to Hermes, so bots and Hermes Desktop show them too.", table: .settings)
            : AppLocalization.string("Sessions and settings follow the active profile. Photos stay only on this device.", table: .settings)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Shows the active profile's glow, so a picked color is seen
                // as it is picked.
                ConduitBackdrop(glowTint: appState.profileGlowTint(appState.activeProfile))
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // With two or more saved dashboards, they lead the
                        // sheet: one tap moves to another Hermes (#288 in
                        // the notifier repo), where it was a trip through
                        // Settings > Saved Dashboards.
                        if dashboardRows.count > 1 && !isReordering {
                            dashboardsSection
                        }
                        HStack(alignment: .top, spacing: 12) {
                            Text(isReordering
                                 ? AppLocalization.string("Use the arrows to choose the order profiles appear throughout Conduit.", table: .settings)
                                 : photosFootnote)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button(isReordering ? AppLocalization.string("Done") : AppLocalization.string("Reorder", table: .settings)) {
                                Haptics.selection()
                                withAnimation(ConduitMotion.response) { isReordering.toggle() }
                            }
                            .scaledFont(.footnote.weight(.semibold))
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .conduitGlassControl(cornerRadius: 12, tint: .conduitAccent.opacity(0.08))
                        }
                        .padding(.horizontal, 4)

                        if showsAllChatsRow {
                            allChatsRow
                        }

                        ForEach(Array(visibleProfiles.enumerated()), id: \.element) { index, profile in
                            ProfilePickerRow(
                                profile: profile,
                                isReordering: isReordering,
                                isDashboardSwitching: switchingToDashboard != nil,
                                canMoveEarlier: index > 0,
                                canMoveLater: index < visibleProfiles.count - 1,
                                moveEarlier: {
                                    Haptics.selection()
                                    appState.moveProfile(from: index, to: index - 1)
                                },
                                moveLater: {
                                    Haptics.selection()
                                    appState.moveProfile(from: index, to: index + 1)
                                }
                            ) {
                                Haptics.medium()
                                appState.switchEndingCall(to: appState.profileDisplayName(profile), profileOnly: true, pending: &pendingCallEndingSwitch) {
                                    Task { await appState.switchProfile(to: profile); dismiss() }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            // Photos are Hermes pictures: re-read them once they're a while
            // old, since Desktop or another device may have changed one.
            .task { await appState.refreshBotRosterAndStalePictures() }
            .task { dashboardRows = SavedDashboardRowModel.rows(appState) }
            .onChange(of: appState.savedDashboardRegistry) { _, _ in dashboardRows = SavedDashboardRowModel.rows(appState) }
            // A switch closes the sheet once the dashboard is connected: its
            // chat list, and the chat it was in, keep coming in behind it
            // (a 600-chat list takes seconds), which the sheet held up.
            .onChange(of: appState.isConnected) { _, connected in closeOnSwitchedDashboardConnected(connected) }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                ConduitSheetHeader(title: AppLocalization.string("Profiles"), close: { dismiss() })
            }
            .callEndingSwitchConfirmation($pendingCallEndingSwitch)
        }
    }

    /// Current only and All chats off: the bar draws no All chip, and the one
    /// chip it does draw opens this sheet, so All is reachable from here or
    /// from Settings alone. The All-profiles sheet carries the way out in the
    /// other direction.
    private var showsAllChatsRow: Bool {
        offersAllChatsRow && V2SessionsBarControls.showsAllChatsRow(
            profiles: profilesPreference,
            allProfilesChatsOn: appState.isAllProfilesChatsOn,
            allProfilesAvailable: appState.allProfilesChatsAvailable
        )
    }

    private var allChatsRow: some View {
        Button {
            Haptics.selection()
            appState.setAllProfilesChatsOn(true)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.2")
                    .font(.system(size: 22))
                    .conduitFixedGlyph()
                    .foregroundStyle(Color.conduitAccent)
                    .frame(width: 30, height: 30)
                Text(AppLocalization.string("All profiles"))
                    .scaledFont(.body)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        // The profile rows are disabled during a switch, a dashboard's row
        // while another dashboard is coming in, and every row while the order
        // is being changed. This row writes the same preference, so it waits
        // for the same switch to end rather than applying it to a dashboard
        // already on its way out, and sits out a reorder rather than closing
        // the sheet mid-drag.
        .disabled(isReordering || appState.isProfileSwitching || switchingToDashboard != nil)
        .accessibilityHint(AppLocalization.string("Shows the chats of several profiles in one list"))
        .settingsCard()
    }
}

extension ProfilePickerSheet {
    private var dashboardsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved Dashboards")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(dashboardRows) { row in
                    Button {
                        switchDashboard(to: row)
                    } label: {
                        SavedDashboardRowLabel(row: row, isSwitching: switchingToDashboard == row.id)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(row.isActive || switchingToDashboard != nil)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(row.isActive ? .isSelected : [])
                    .accessibilityIdentifier("profiles.dashboard.row")
                }
            }
            .conduitGlassSurface(cornerRadius: 20, tint: .clear)
        }
    }

    private func switchDashboard(to row: SavedDashboardRowModel) {
        guard !row.isActive, switchingToDashboard == nil else { return }
        Haptics.medium()
        appState.switchEndingCall(to: row.dashboard.label, dashboard: row.dashboard.id, pending: &pendingCallEndingSwitch) {
            startDashboardSwitch(to: row)
        }
    }

    private func startDashboardSwitch(to row: SavedDashboardRowModel) {
        guard !row.isActive, switchingToDashboard == nil else { return }
        switchingToDashboard = row.id
        Task {
            await appState.switchDashboard(to: row.id)
            switchingToDashboard = nil
            // The sheet belongs to the outgoing dashboard's bar; a switch
            // that ends at sign-in shows the login behind it.
            if !closedForConnectedSwitch { dismiss() }
        }
    }

    private func closeOnSwitchedDashboardConnected(_ connected: Bool) {
        guard Self.closesForConnectedSwitch(
            connected: connected,
            alreadyClosed: closedForConnectedSwitch,
            switchingTo: switchingToDashboard,
            active: appState.activeDashboardID
        ) else { return }
        closedForConnectedSwitch = true
        dismiss()
    }

    /// Closes once, when the dashboard a switch from this sheet is going to
    /// is the selected one and its socket is up; a switch that never
    /// connects (it failed, or another took over) leaves it to the switch's
    /// end.
    static func closesForConnectedSwitch(connected: Bool, alreadyClosed: Bool, switchingTo target: UUID?, active: UUID?) -> Bool {
        guard connected, !alreadyClosed, let target else { return false }
        return active == target
    }
}

/// One profile card. Selection covers the whole card — see the selection
/// surface on the body for why, and for the accessibility split between the
/// card and its nested controls.
///
/// Covered by `ConduitUITests/ProfilePickerUITests`: the picker is reached with
/// the DEBUG-only `-CONDUIT_UI_TEST_CONNECTED_DASHBOARD` stub plus the
/// `-CONDUIT_UI_TEST_PROFILES` roster seam in `AppState.uiTestSeededProfiles()`,
/// which seeds through the same `orderedProfiles` a real `/api/profiles`
/// discovery uses.
private struct ProfilePickerRow: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let profile: String
    let isReordering: Bool
    /// A dashboard switch from this sheet is under way: its profiles are
    /// on their way out.
    let isDashboardSwitching: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let moveEarlier: () -> Void
    let moveLater: () -> Void
    let select: () -> Void
    @State private var showingImagePicker = false
    @State private var pickedImage: UIImage?
    /// Choose GIF or Video: the Photos picker, which hands over a GIF's own
    /// file (Choose Photo's crop keeps one frame).
    @State private var showingMotionPicker = false
    @State private var pickedMotion: PhotosPickerItem?
    /// Apple's Image Playground (ImagePlaygroundPicture).
    @State private var showingPlayground = false
    @State private var saveError: String?
    @State private var isSavingPhoto = false
    @State private var isRenaming = false
    @State private var isSavingName = false
    @State private var draftName = ""
    private var isCurrent: Bool { profile == appState.activeProfile }
    /// One rule for both selection paths: the text column's button and the
    /// card-sized selection surface behind the row must agree on when a
    /// profile can be selected.
    private var canSelect: Bool {
        !isCurrent && !appState.isProfileSwitching && !isReordering && !isDashboardSwitching
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            profileLine
            if !isReordering { glowLine }
            if let saveError {
                Text(saveError).scaledFont(.caption2).foregroundStyle(.red)
            }
        }
        .padding(12)
        // The card's empty area selects the profile. The selection surface has
        // to be a card-sized button BEHIND the row, not a container
        // `.onTapGesture`: a gesture on an ancestor also recognizes taps that
        // land on the nested controls, so tapping the avatar or the
        // photo-removal button would switch profiles (and dismiss the sheet)
        // as well as running its own action. As a sibling behind the row it is
        // reached only where nothing interactive sits above it — the padding,
        // the trailing accessory column, and the space beside the name — and
        // the nested controls keep every tap that lands on them.
        //
        // Accessibility stays on the inner select button, which VoiceOver
        // already exposes with the profile name and the `canSelect` disabled
        // state; this surface is hidden to avoid a duplicate target. The
        // Kanban card's `.accessibilityElement(children: .combine)` treatment
        // is wrong here for the same reason the gesture is — this row carries
        // further controls (photo, removal, glow color) that combining would
        // fold into the card.
        .background {
            Button(action: select) {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.clear)
                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canSelect)
            .accessibilityHidden(true)
        }
        .conduitGlassSurface(cornerRadius: 20, tint: isCurrent ? .conduitAccent.opacity(0.12) : .clear)
        .sheet(isPresented: $showingImagePicker) {
            ImagePicker(image: $pickedImage)
        }
        .photosPicker(
            isPresented: $showingMotionPicker,
            selection: $pickedMotion,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        .onChange(of: pickedMotion) { _, item in
            guard let item else { return }
            pickedMotion = nil
            saveAnimation(item)
        }
        .onChange(of: pickedImage) { _, newImage in
            guard let newImage else { return }
            pickedImage = nil
            savePhoto(newImage)
        }
        .imagePlaygroundPicture(
            isPresented: $showingPlayground,
            prompt: ImagePlaygroundPicture.Prompt(name: appState.profileDisplayName(profile)),
            source: appState.profileAvatarURL(for: profile).flatMap(ProfileAvatarImageCache.image(at:)),
            onImage: { savePhoto($0) },
            onFailure: {
                saveError = AppLocalization.string("That picture could not be used.")
                UIAccessibility.post(notification: .announcement, argument: saveError)
            }
        )
        .alert(AppLocalization.string("Rename profile", table: .settings), isPresented: $isRenaming) {
            TextField(AppLocalization.string("Name"), text: $draftName)
                .textInputAutocapitalization(.words)
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
            Button(AppLocalization.string("Save")) { saveName(draftName) }
        } message: {
            Text(BotManagement.isDefaultProfile(profile) || !appState.profilePhotosLiveOnHermes
                 ? AppLocalization.string("This only changes how the profile is named in Conduit.", table: .settings)
                 : AppLocalization.string("Chats and settings stay with the profile. Bots and Hermes Desktop show the new name too.", table: .settings))
        }
    }

    private var profileLine: some View {
        HStack(spacing: 12) {
            Group {
                if isReordering {
                    ProfileAvatarView(profile: profile, displayName: appState.profileDisplayName(profile), url: appState.profileAvatarURL(for: profile), size: 48, animates: true)
                } else {
                    Button {
                        Haptics.selection()
                        showingImagePicker = true
                    } label: {
                ZStack(alignment: .bottomTrailing) {
                    ProfileAvatarView(profile: profile, displayName: appState.profileDisplayName(profile), url: appState.profileAvatarURL(for: profile), size: 48, animates: true)
                        .overlay {
                            if isSavingPhoto {
                                ProgressView().frame(width: 48, height: 48).background(.ultraThinMaterial, in: Circle())
                            }
                        }
                    Image(systemName: "camera.fill").scaledFont(.caption2.weight(.bold)).foregroundStyle(Color.conduitBackgroundColor)
                        .frame(width: 20, height: 20).background(Color.conduitAccent, in: Circle())
                        .overlay { Circle().strokeBorder(.background, lineWidth: 1) }
                }
                    }
                    .buttonStyle(.plain)
                    .disabled(isSavingPhoto)
                    .accessibilityLabel("Choose photo for \(appState.profileDisplayName(profile))")
                    .accessibilityValue(isSavingPhoto ? AppLocalization.string("Saving…") : "")
                }
            }

            Button(action: select) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(appState.profileDisplayName(profile)).scaledFont(.headline).foregroundStyle(.primary)
                    Text(BotManagement.isDefaultProfile(profile) ? AppLocalization.string("Primary Hermes profile", table: .settings) : AppLocalization.string("Hermes profile", table: .settings)).scaledFont(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canSelect)

            if isReordering {
                HStack(spacing: 2) {
                    reorderArrow("chevron.up", enabled: canMoveEarlier, action: moveEarlier)
                        .accessibilityLabel("Move \(appState.profileDisplayName(profile)) earlier")
                    reorderArrow("chevron.down", enabled: canMoveLater, action: moveLater)
                        .accessibilityLabel("Move \(appState.profileDisplayName(profile)) later")
                }
            } else if isCurrent {
                Label("Current", systemImage: "checkmark.circle.fill").scaledFont(.caption.weight(.semibold)).foregroundStyle(.conduitAccent)
            } else {
                Image(systemName: "chevron.right").scaledFont(.caption.weight(.semibold)).foregroundStyle(.conduitTertiary)
            }
            if !isReordering { editMenu }
        }
    }

    /// The card's Edit menu: its name, and its photo, which the avatar's
    /// camera badge also picks.
    private var editMenu: some View {
        Menu {
            Button {
                draftName = appState.profileDisplayName(profile)
                isRenaming = true
            } label: {
                Label(AppLocalization.string("Rename…"), systemImage: "pencil")
            }
            Button {
                showingImagePicker = true
            } label: {
                Label(AppLocalization.string("Choose Photo"), systemImage: "photo")
            }
            Button {
                showingMotionPicker = true
            } label: {
                Label(AppLocalization.string("Choose GIF or Video"), systemImage: "film")
            }
            if ImagePlaygroundPicture.current == .available {
                Button {
                    showingPlayground = true
                } label: {
                    Label(AppLocalization.string("Image Playground"), systemImage: "apple.image.playground")
                }
            }
            if let url = appState.profileAvatarURL(for: profile), !ProfileAvatarImageCache.isAnimated(at: url) {
                Button {
                    Haptics.light()
                    bringToLife(url)
                } label: {
                    Label(AppLocalization.string("Bring to Life"), systemImage: "wand.and.stars")
                }
            }
            if appState.profileAvatarURL(for: profile) != nil {
                Button(role: .destructive) {
                    Haptics.warning()
                    savePhoto(nil)
                } label: {
                    Label(AppLocalization.string("Remove Photo"), systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "pencil")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
                .opacity(isSavingName ? 0 : 1)
                .frame(width: 30, height: 30)
                .background(Color.conduitAccent.opacity(0.12), in: Circle())
                .overlay { if isSavingName { ProgressView().controlSize(.small) } }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSavingPhoto || isSavingName)
        .accessibilityLabel(AppLocalization.string("Edit \(appState.profileDisplayName(profile))"))
        .accessibilityIdentifier("profile-edit-\(profile)")
    }

    private func saveName(_ name: String) {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines) != appState.profileDisplayName(profile) else { return }
        isSavingName = true
        saveError = nil
        Task { @MainActor in
            saveError = await appState.renameProfile(profile, to: name)
            isSavingName = false
            if let saveError {
                UIAccessibility.post(notification: .announcement, argument: saveError)
            }
        }
    }

    /// The backdrop glow for this profile: drawn from its photo until a
    /// color is picked here; Automatic goes back to the photo's color.
    private var glowLine: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(AppLocalization.string("Background glow", table: .settings))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            if appState.profileGlowPicks[profile] != nil {
                Button(AppLocalization.string("Automatic")) {
                    Haptics.selection()
                    appState.setProfileGlowColor(nil, for: profile)
                }
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityLabel("Automatic background glow for \(appState.profileDisplayName(profile))")
            }
            ColorPicker(selection: glowColor, supportsOpacity: false) {
                Text(AppLocalization.string("Background glow", table: .settings))
            }
            .labelsHidden()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("Background glow for \(appState.profileDisplayName(profile))")
            .accessibilityIdentifier("profile-glow-color-\(profile)")
        }
        // Lines up with the name, past the 48 pt avatar.
        .padding(.leading, 60)
    }

    private var glowColor: Binding<Color> {
        Binding(
            get: { appState.profileGlowTint(profile) ?? Color.conduitAccent },
            set: { color in
                guard let picked = ProfileGlowRGB(UIColor(color)) else { return }
                appState.setProfileGlowColor(picked, for: profile)
            }
        )
    }

    /// A picked GIF or video, made into a looping APNG (AnimatedAvatar)
    /// first, then saved like a photo; a still picked there is saved as one.
    private func saveAnimation(_ item: PhotosPickerItem) {
        isSavingPhoto = true
        saveError = nil
        Task { @MainActor in
            let source: AnimatedAvatar.Source?
            switch await AnimatedAvatar.pick(from: item) {
            case .animation(let picked): source = picked
            case .still(let image):
                isSavingPhoto = false
                savePhoto(image)
                return
            case .unreadable: source = nil
            }
            switch await AnimatedAvatar.picture(fromPicked: source) {
            case .success(let apng):
                saveError = await appState.setProfilePhoto(nil, animation: apng, for: profile)
            case .failure(let failure):
                saveError = AnimatedAvatar.message(for: failure)
            }
            isSavingPhoto = false
            if let saveError {
                UIAccessibility.post(notification: .announcement, argument: saveError)
            }
        }
    }

    /// Bring to Life: the still photo, its subject swaying (LivingPortrait),
    /// saved as the profile's moving picture.
    private func bringToLife(_ url: URL) {
        guard let image = UIImage(contentsOfFile: url.path) else {
            saveError = AppLocalization.string("That picture could not be used.")
            return
        }
        isSavingPhoto = true
        saveError = nil
        Task { @MainActor in
            switch await LivingPortrait.picture(from: image) {
            case .success(let apng):
                saveError = await appState.setProfilePhoto(nil, animation: apng, for: profile)
            case .failure(let failure):
                saveError = LivingPortrait.message(for: failure)
            }
            isSavingPhoto = false
            if let saveError {
                UIAccessibility.post(notification: .announcement, argument: saveError)
            }
        }
    }

    /// Nil removes the photo.
    private func savePhoto(_ image: UIImage?) {
        isSavingPhoto = true
        saveError = nil
        Task { @MainActor in
            saveError = await appState.setProfilePhoto(image, for: profile)
            isSavingPhoto = false
            if let saveError {
                UIAccessibility.post(notification: .announcement, argument: saveError)
            }
        }
    }

    /// A reorder arrow with a full 44 pt tap target (#552). A `.plain` button
    /// hit-tests only its label's drawn content, so without the content shape
    /// just the small chevron glyph took taps; the space around it fell to the
    /// disabled text button and the disabled selection surface behind the row,
    /// which swallow taps, and the arrows looked dead on device.
    private func reorderArrow(_ systemImage: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .scaledFont(.subheadline.weight(.bold))
                .foregroundStyle(Color.conduitAccent)
                .frame(width: 34, height: 34)
                .background(Color.conduitAccent.opacity(0.12), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

struct ProfileAvatarView: View {
    let profile: String
    let displayName: String
    let url: URL?
    /// The one face size every identity mark in a transcript draws at; the
    /// transcript's bot face sizes itself to it.
    static let defaultSize: CGFloat = 30
    var size: CGFloat = ProfileAvatarView.defaultSize
    /// Plays a moving picture (AnimatedAvatarFrames); only where the face is
    /// the focus, never in rows or the transcript.
    var animates = false
    /// Another combined dashboard's profile: its starter face is that
    /// dashboard's (BotFaceDirectory). Nil: the one on screen.
    var dashboardID: UUID? = nil
    private var initials: String {
        let letters = displayName.split(separator: " ").prefix(2).compactMap(\.first)
        return letters.isEmpty ? "H" : String(letters).uppercased()
    }
    var body: some View {
        Group {
            if let url, let image = ProfileAvatarImageCache.image(at: url) {
                ZStack {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                    if animates, ProfileAvatarImageCache.isAnimated(at: url) {
                        AnimatedAvatarFrames(playback: .file(url, revision: ProfileAvatarImageCache.revision(of: url)))
                    }
                }
                .frame(width: size, height: size)
                .clipped()
                // Always beside the profile's name, or inside a labelled button.
                .accessibilityHidden(true)
            } else if let look = BotFaceDirectory.shared.look(for: profile, on: dashboardID) {
                // A bot's profile with no picture wears its starter face.
                StarterFaceView(face: look.face, background: look.color.map { BotAvatarView.color(for: $0, name: profile) })
                    .frame(width: size, height: size)
                    .accessibilityHidden(true)
            } else {
                Text(initials).font(.system(size: max(10, size * 0.36), weight: .bold, design: .rounded))
                    .foregroundStyle(Color.conduitAccent).frame(width: size, height: size)
                    .background(Color.conduitAccent.opacity(0.17))
            }
        }
        .frame(width: size, height: size)
        .clipShape(BotFaceShape())
        .overlay { BotFaceShape().strokeBorder(Color.conduitAccent.opacity(0.28), lineWidth: 1) }
    }
}
