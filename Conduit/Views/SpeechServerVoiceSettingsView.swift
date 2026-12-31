//
//  SpeechServerVoiceSettingsView.swift
//  Conduit
//
//  Replies spoken by the user's own speech server, the one Classic listens
//  through. The server's LLM setting points at the notifier's model address
//  so it reads Hermes' replies back word for word; this view shows that
//  address, its key and the flags to start the server with.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SpeechServerVoiceSettingsView: View {
    @ObservedObject var service: HermesVoiceConfigurationService
    /// Classic's line about the server speaking replies; Local Live's
    /// section says it its own way.
    var showsIntro = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var status: SpeechServerVoiceStatus?
    @State private var isRotating = false
    @State private var rotateError: String?
    /// Why a read failed while a status was shown: the status stays, with
    /// this under it, and the page's next check reads again (#1533).
    @State private var readError: String?
    /// Bumped by each load (a profile switch), so a rotate that finishes
    /// later doesn't show the old profile's status.
    @State private var generation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsIntro {
                Label(AppLocalization.string("Your speech server speaks the replies in its own voice, so one server listens and speaks. It uses the address set under Speech to text.", table: .voice), systemImage: "server.rack")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let status {
                if status.ownModel == true, status.available {
                    Label(AppLocalization.string("This server's own model answers Live calls, and the Conduit plugin runs every other call's turns on it, so there's nothing to set up on it.", table: .voice), systemImage: "checkmark.circle.fill")
                        .scaledFont(.caption)
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice.speechServerVoice.ownModel")
                } else if status.omniDirect, status.available {
                    Label(AppLocalization.string("Your fast model listens and speaks directly, so no separate speech server setup is needed.", table: .voice), systemImage: "checkmark.circle.fill")
                        .scaledFont(.caption)
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice.speechServerVoice.omniDirect")
                } else if status.drivesTurns, status.available {
                    Label(AppLocalization.string("Hermes answers on this server, so there's nothing to set up on it. The Conduit plugin runs each turn and has the server read the reply aloud.", table: .voice), systemImage: "checkmark.circle.fill")
                        .scaledFont(.caption)
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice.speechServerVoice.drivesTurns")
                } else if let address = status.modelAddress, let key = status.apiKey {
                    Text(AppLocalization.string("On the speech server, set its language model to this address and key, with the model name \(status.modelName). It then reads Hermes' replies aloud instead of writing its own.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let setup = status.agentSetupText {
                        agentSetupButton(setup)
                    }
                    copyRow(title: AppLocalization.string("Model address", table: .voice), value: address, identifier: "voice.speechServerVoice.address")
                    copyRow(title: AppLocalization.string("Key"), value: key, identifier: "voice.speechServerVoice.key")
                    if let flags = status.serverFlags {
                        copyRow(title: AppLocalization.string("Flags for speech-to-speech", table: .voice), value: flags, identifier: "voice.speechServerVoice.flags")
                    }
                    Text(AppLocalization.string("Run it with two pipelines so it can listen and speak at once.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    if status.answersAlone {
                        Label(AppLocalization.string("Your speech server answered a call by itself, so Hermes never got a turn. Turn on Hermes answers under Your speech server.", table: .voice), systemImage: "exclamationmark.triangle.fill")
                            .scaledFont(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("voice.speechServerVoice.answersAlone")
                    } else {
                        lastAskedRow(status.lastRequestAt)
                    }
                    HStack {
                        Button(role: .destructive) { Task { await rotate() } } label: {
                            if isRotating {
                                ProgressView().accessibilityLabel(Text(AppLocalization.string("Making a new key…", table: .voice)))
                            } else { Text(AppLocalization.string("Make a new key", table: .voice)) }
                        }
                        .accessibilityLabel(Text(AppLocalization.string("Make a new key", table: .voice)))
                        .disabled(isRotating)
                        .accessibilityIdentifier("voice.speechServerVoice.rotate")
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .scaledFont(.footnote)
                }
                if !status.available || (status.modelAddress == nil && !status.drivesTurns && !status.omniDirect) {
                    Label(status.reason ?? AppLocalization.string("Your Hermes host didn't send a key.", table: .voice), systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice.speechServerVoice.reason")
                }
                if let readError {
                    Label(readError, systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("voice.speechServerVoice.readError")
                }
                if let rotateError {
                    Label(rotateError, systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                }
            } else {
                ProgressView()
                    .accessibilityLabel(Text(AppLocalization.string("Loading profile voice settings…")))
            }
        }
        .task(id: service.profile) { await load() }
        // The switch above (Hermes answers) changes what this section says.
        .onChange(of: service.speechServer?.driveTurns) { _, _ in
            Task { await read() }
        }
        // So do Live > Local's own model and omni direct-speech settings,
        // whose saves read the status again.
        .onChange(of: service.speechServerVoice?.ownModel) { _, _ in
            guard let refreshed = service.speechServerVoice, !refreshed.readFailed else { return }
            show(refreshed)
        }
        .onChange(of: service.speechServerVoice?.omniDirect) { _, _ in
            guard let refreshed = service.speechServerVoice, !refreshed.readFailed else { return }
            show(refreshed)
        }
        .onChange(of: service.speechServerVoice?.available) { _, _ in
            guard let refreshed = service.speechServerVoice, !refreshed.readFailed else { return }
            show(refreshed)
        }
        .onChange(of: service.speechServerVoice?.video) { _, _ in
            guard let refreshed = service.speechServerVoice, !refreshed.readFailed else { return }
            show(refreshed)
        }
        // After a read that failed, the page's next check (its Check again
        // too) asks the host again.
        .onChange(of: service.isLoading) { _, loading in
            guard !loading, status?.readFailed == true || readError != nil, !isRotating else { return }
            Task { await read() }
        }
    }

    /// Everything above as one block, for an agent or whoever sets up the
    /// server, rather than commands a person runs one by one.
    private func agentSetupButton(_ setup: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Self.copy(setup)
                UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Copied"))
            } label: {
                Label(AppLocalization.string("Copy setup for your agent", table: .voice), systemImage: "doc.on.doc")
            }
            .buttonStyle(.settingsPrimary)
            .accessibilityIdentifier("voice.speechServerVoice.copySetup")
            Text(AppLocalization.string("One block with the address, key and flags, written for whoever sets up the server, such as your Hermes agent.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The key is a credential: what this screen copies leaves the
    /// clipboard after ten minutes, time enough to paste it on the server.
    private static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]],
                                      options: [.expirationDate: Date().addingTimeInterval(600)])
    }

    private func copyRow(title: String, value: String, identifier: String) -> some View {
        // At accessibility text sizes the button goes under the title.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(verbatim: title).scaledFont(.subheadline.weight(.semibold))
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                Button(AppLocalization.string("Copy")) {
                    Self.copy(value)
                    UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Copied"))
                }
                .buttonStyle(.borderless)
                .scaledFont(.footnote)
                .accessibilityLabel(Text(AppLocalization.string("Copy \(title)", table: .voice)))
                .accessibilityIdentifier(identifier)
            }
            Text(verbatim: value)
                .scaledFont(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func lastAskedRow(_ date: Date?) -> some View {
        if let date {
            Label(AppLocalization.string("Your speech server last asked for words \(date.formatted(.relative(presentation: .named))). It's pointed here.", table: .voice), systemImage: "checkmark.circle.fill")
                .scaledFont(.caption)
                .foregroundStyle(.green)
        } else {
            Label(AppLocalization.string("Your speech server hasn't asked for words yet. Set the address and key on it, then restart it.", table: .voice), systemImage: "clock")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Opens on the status the page read earlier, held in memory with its
    /// key, while the host is asked again; a profile switch brings that
    /// profile's page, with nothing read yet.
    private func load() async {
        status = service.speechServerVoice
        readError = nil
        rotateError = nil
        await read()
    }

    private func read() async {
        generation += 1
        let started = generation
        let loaded = await service.speechServerVoiceStatus()
        // A rotate meanwhile shows the new key, not this older read.
        guard !Task.isCancelled, generation == started else { return }
        show(loaded)
    }

    /// A read that fails keeps the status shown, as the service keeps it,
    /// a new key included, and says why under it (#1533).
    private func show(_ loaded: SpeechServerVoiceStatus) {
        if loaded.readFailed, let shown = service.speechServerVoice, !shown.readFailed {
            status = shown
            readError = loaded.reason
        } else {
            status = loaded
            readError = nil
        }
    }

    private func rotate() async {
        generation += 1
        let started = generation
        isRotating = true
        defer { isRotating = false }
        rotateError = nil
        let rotated = await service.rotateSpeechServerVoiceKey()
        // Read now: later work on the service can replace its message.
        let failure = rotated ? nil : service.errorMessage
        let loaded = await service.speechServerVoiceStatus()
        // A profile switch meanwhile loads that profile's own status.
        guard generation == started else { return }
        rotateError = failure
        show(loaded)
    }
}
