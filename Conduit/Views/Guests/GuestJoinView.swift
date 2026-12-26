//
//  GuestJoinView.swift
//  Conduit
//
//  Join as guest (Welcome and Join mockups): scan or paste an owner's
//  invite, see who's sharing which bots, and join. GuestJoinModel does the
//  work; this draws it.
//

import SwiftUI
import UIKit

struct GuestJoinView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: GuestJoinModel
    @State private var scanning = false
    @State private var typedInvite = ""
    /// Called once the join went through.
    var onJoined: (GuestAccess) -> Void = { _ in }

    /// `invite`: a tapped link's text, so the view opens on its card.
    @MainActor init(app: GuestApp? = nil, invite: String? = nil, onJoined: @escaping (GuestAccess) -> Void = { _ in }) {
        let app = app ?? .shared
        _model = StateObject(wrappedValue: {
            let model = GuestJoinModel(app: app, deviceName: UIDevice.current.name)
            if let invite { model.read(invite) }
            return model
        }())
        self.onJoined = onJoined
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                ScrollView {
                    VStack(spacing: 20) {
                        switch model.phase {
                        case .scanning:
                            scanChoices
                        case .card(let invite), .joining(let invite):
                            GuestInviteCard(invite: invite)
                            LoginPrimaryButton(title: AppLocalization.string("Join", table: .rooms),
                                               isBusy: model.phase == .joining(invite)) {
                                Task { await model.join() }
                            }
                            .disabled(model.phase == .joining(invite) || invite.isExpired())
                            .accessibilityIdentifier("guest.join")
                            Button(AppLocalization.string("Scan another invite", table: .rooms)) {
                                typedInvite = ""
                                model.scanAgain()
                            }
                                .scaledFont(.footnote)
                                .disabled(model.phase == .joining(invite))
                        case .joined:
                            ProgressView()
                        }
                        if let error = model.error {
                            Text(verbatim: error)
                                .scaledFont(.footnote)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("guest.join.error")
                        }
                        if model.storeUnreadable {
                            Button(role: .destructive) { model.askReset() } label: {
                                Text(AppLocalization.string("Reset guest access", table: .rooms))
                            }
                            .scaledFont(.footnote)
                            .accessibilityIdentifier("guest.resetAccess")
                        }
                    }
                    .loginReadableWidth()
                    .padding(16)
                }
            }
            .navigationTitle(Text(AppLocalization.string("Join as guest")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
        }
        .sheet(isPresented: $scanning) {
            DashboardCodeScannerSheet(purpose: .guestInvite) { text in
                guard model.read(text) else { return false }
                scanning = false
                return true
            }
        }
        .alert(Text(verbatim: GuestJoinModel.resetTitle), isPresented: $model.confirmingReset) {
            Button(role: .destructive) { model.resetGuestAccess() } label: {
                Text(AppLocalization.string("Reset"))
            }
            Button(role: .cancel) { model.cancelReset() } label: {
                Text(AppLocalization.string("Cancel"))
            }
        } message: {
            Text(verbatim: GuestJoinModel.resetMessage)
        }
        .onDisappear { model.close() }
        .onChange(of: model.phase) { _, phase in
            if case .joined(let access) = phase {
                onJoined(access)
                dismiss()
            }
        }
    }

    private var scanChoices: some View {
        VStack(spacing: 14) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(AppLocalization.string(
                "Someone shared a bot with you? Scan the code on their screen, or open or paste the link they sent. You don't need a Hermes of your own."))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            LoginPrimaryButton(title: AppLocalization.string("Scan the invite code")) { scanning = true }
                .accessibilityIdentifier("guest.scan")
            // The system paste control: it reads the clipboard only when tapped, so iOS asks nothing first.
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in
                    if !strings.contains(where: { model.read($0) }) { model.pasteRefused() }
                }
            }
            .labelStyle(.titleAndIcon)
            .tint(.conduitAccent)
            .accessibilityIdentifier("guest.paste")
            // Typed or pasted by hand (the system Paste is off while the clipboard has no text):
            // the card shows as soon as the box holds an invite.
            TextField(AppLocalization.string("Invite link"), text: $typedInvite)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .onChange(of: typedInvite) { _, text in
                    if model.read(text) { typedInvite = "" } else { model.typedEdited() }
                }
                .onSubmit {
                    let text = typedInvite.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    if model.read(text) { typedInvite = "" } else { model.typedRefused() }
                }
                .accessibilityIdentifier("guest.invite-field")
        }
        .padding(.top, 24)
    }
}

/// "Eric is sharing 2 bots with you", as Mei, the bots' faces, and who can read what's sent.
struct GuestInviteCard: View {
    let invite: GuestInvite

    var body: some View {
        VStack(spacing: 14) {
            Text(verbatim: GuestJoinModel.sharingTitle(invite))
                .scaledFont(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            GuestBotFaces(bots: invite.bots, size: 48)
            Text(verbatim: GuestJoinModel.trustNote)
                .scaledFont(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: GuestJoinModel.privacyNote)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// A row of shared bots with their starter faces (the plugin sends no pictures in stage 2).
struct GuestBotFaces: View {
    let bots: [GuestBot]
    var size: CGFloat = 44
    var selected: String? = nil
    /// Where the bots' own pictures come from; nil (an invite's card) draws the starter faces.
    var downloads: GuestDownloads? = nil
    var onTap: ((GuestBot) -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(Array(bots.enumerated()), id: \.element.id) { index, bot in
                    let face = VStack(spacing: 6) {
                        GuestBotAvatar(bot: bot, index: index, size: size, downloads: downloads)
                            .overlay {
                                if selected == bot.id {
                                    BotFaceShape().stroke(Color.conduitAccent, lineWidth: 2.5).padding(-3)
                                }
                            }
                        Text(verbatim: bot.name)
                            .scaledFont(.caption)
                            .lineLimit(1)
                    }
                    .frame(minWidth: size + 8)
                    if let onTap {
                        Button { onTap(bot) } label: { face }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: bot.name))
                            .accessibilityAddTraits(selected == bot.id ? .isSelected : [])
                    } else {
                        face
                    }
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

/// A shared bot's face: its own picture once fetched (stage 3), else its starter face.
struct GuestBotAvatar: View {
    let bot: GuestBot
    let index: Int
    var size: CGFloat = 36
    var downloads: GuestDownloads? = nil
    @State private var picture: UIImage?

    var body: some View {
        BotAvatarView(name: bot.name, label: bot.name, colorString: nil, image: picture, size: size, face: StarterFaces.face(index))
            .task(id: bot.avatar) {
                // A newer picture's task may finish first: a replaced one doesn't draw over it.
                let fetched = await Self.picture(for: bot, downloads: downloads)
                if !Task.isCancelled { picture = fetched }
            }
    }

    /// The bot's picture, fetched once per revision; nil for none (the starter face).
    static func picture(for bot: GuestBot, downloads: GuestDownloads?) async -> UIImage? {
        guard bot.avatar != nil, let downloads, let url = await downloads.avatar(for: bot) else { return nil }
        return await ImageGalleryThumbnails.image(at: url)
    }
}
