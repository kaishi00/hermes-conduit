import SwiftUI

struct LiveVoiceSetupSheet: View {
    enum Mode {
        case gemini
        case qwen
        case gpt
        case grok
        case gradium

        var checkTitle: String {
            switch self {
            case .gemini: AppLocalization.string("Check Gemini Live", table: .voice)
            case .qwen: AppLocalization.string("Check Qwen Live", table: .voice)
            case .gpt: AppLocalization.string("Check GPT-Live", table: .voice)
            case .grok: AppLocalization.string("Check Grok Live", table: .voice)
            case .gradium: AppLocalization.string("Check Interpreter", table: .voice)
            }
        }
    }

    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appLanguage = AppLanguageStore.shared

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                Text(AppLocalization.string("Install the notifier if it is missing, or update your existing installation. Both commands target the Hermes gateway used by this profile.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)

                NotificationSetupCommand(
                    step: 1,
                    title: AppLocalization.string("Install the notifier"),
                    command: "hermes plugins install kaishi00/hermes-conduit-notifier --enable"
                )
                NotificationSetupCommand(
                    step: 1,
                    title: AppLocalization.string("Update the notifier"),
                    command: "hermes plugins update conduit_push"
                )

                modeInstructions

                NotificationSetupCommand(
                    step: 3,
                    title: AppLocalization.string("Restart the gateway"),
                    command: "hermes gateway restart"
                )

                Link(destination: URL(string: "https://github.com/kaishi00/hermes-conduit-notifier")!) {
                    Label(AppLocalization.string("Hermes notifier repository", table: .voice), systemImage: "arrow.up.right.square")
                        .scaledFont(.subheadline.weight(.medium))
                }
                .accessibilityHint(AppLocalization.string("Opens the notifier project on GitHub", table: .voice))

                Label(
                    AppLocalization.string("Return to Voice settings, enable this mode if it is off, and tap \(mode.checkTitle) to check availability.", table: .voice),
                    systemImage: "arrow.uturn.backward"
                )
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .navigationTitle(AppLocalization.string("Live voice setup", table: .voice))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var modeInstructions: some View {
        switch mode {
        case .gemini:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: "2")
                        .scaledFont(.caption.weight(.bold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        // The sent-bubble fill: the dark-mode accent is
                        // too light under white text.
                        .background(Color.conduitUserBubble, in: Circle())
                    Text(AppLocalization.string("Add a Gemini API key", table: .voice))
                        .scaledFont(.subheadline.weight(.semibold))
                }
                Text(AppLocalization.string("Add it in Voice settings under API key, or set GEMINI_API_KEY in the active Hermes profile’s .env file. The key stays on your Hermes server.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .qwen:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: "2")
                        .scaledFont(.caption.weight(.bold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        // As the Gemini step: white on the sent-bubble fill.
                        .background(Color.conduitUserBubble, in: Circle())
                    Text(AppLocalization.string("Add a Qwen API key", table: .voice))
                        .scaledFont(.subheadline.weight(.semibold))
                }
                Text(AppLocalization.string("Set DASHSCOPE_API_KEY and CONDUIT_QWEN_LIVE_WORKSPACE on your Hermes profile. The permanent key stays on your server.", table: .voice) + " " + AppLocalization.string("On a Bailian (百炼) Token Plan, DASHSCOPE_API_KEY is the plan's sk-sp- key, the one Hermes' Alibaba models use, and no workspace is needed. If the plan can't give a short-lived credential, your iPhone or Watch gets the plan key for the call.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .gpt:
            VStack(alignment: .leading, spacing: 6) {
                NotificationSetupCommand(
                    step: 2,
                    title: AppLocalization.string("Sign in to OpenAI Codex", table: .voice),
                    command: "hermes auth"
                )
                Text(AppLocalization.string("Choose OpenAI Codex when prompted. The sign-in stays on your Hermes server.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .grok:
            VStack(alignment: .leading, spacing: 6) {
                NotificationSetupCommand(
                    step: 2,
                    title: AppLocalization.string("Sign in to SuperGrok", table: .voice),
                    command: "hermes auth add xai-oauth"
                )
                Text(AppLocalization.string("Sign in with your SuperGrok or X Premium+ account, or add an xAI key in Voice settings under API key instead. The sign-in and the key stay on your Hermes server.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .gradium:
            VStack(alignment: .leading, spacing: 6) {
                Text(AppLocalization.string("Interpreter needs a Gradium API key on your Hermes server. Get a free key at gradium.ai/api and add it:", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                NotificationSetupCommand(
                    step: 2,
                    title: AppLocalization.string("Add your Gradium key", table: .voice),
                    command: "echo 'GRADIUM_API_KEY=your_key' >> ~/.hermes/.env"
                )
                Text(AppLocalization.string("The key stays on your Hermes server. The free plan covers about 22 minutes of translation a month (15 credits a second); after that a paid plan is needed.", table: .voice))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct LiveVoiceSetupLink: View {
    let mode: LiveVoiceSetupSheet.Mode
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var showingSetup = false

    private var accessibilityTitle: String {
        switch mode {
        case .gemini: AppLocalization.string("Set up Gemini Live", table: .voice)
        case .qwen: AppLocalization.string("Set up Qwen Live", table: .voice)
        case .gpt: AppLocalization.string("Set up GPT-Live", table: .voice)
        case .grok: AppLocalization.string("Set up Grok Live", table: .voice)
        case .gradium: AppLocalization.string("Set up Interpreter", table: .voice)
        }
    }

    var body: some View {
        Button { showingSetup = true } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(AppLocalization.string("Requires Hermes notifier ·", table: .voice))
                    .foregroundStyle(.secondary)
                Text(AppLocalization.string("Setup"))
                    .fontWeight(.semibold)
            }
            .scaledFont(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint(AppLocalization.string("Opens live voice setup instructions", table: .voice))
        .sheet(isPresented: $showingSetup) {
            LiveVoiceSetupSheet(mode: mode)
        }
    }
}
