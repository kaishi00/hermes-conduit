//
//  DictationSettingsSection.swift
//  Conduit
//
//  Voice settings for the composer's dictate button: which engine turns
//  speech into text, which one writes voice messages' transcripts, and
//  custom words they should expect, and corrections of what they mishear
//  (issue 4858), kept once per Hermes (DictationVocabularyStore).
//

import SwiftUI

struct DictationSettingsSection: View {
    @AppStorage(DictationEngine.preferenceKey) private var engineRaw = DictationEngine.apple.rawValue
    /// Unset follows dictation's engine.
    @AppStorage(VoiceMessageEngine.preferenceKey) private var voiceMessageEngineRaw: String?
    @ObservedObject private var vocabulary = DictationVocabularyStore.shared
    @State private var draft = ""
    /// The word Edit put in the field; saving replaces it in place.
    @State private var editingWord: String?
    @State private var heardDraft = ""
    @State private var writtenDraft = ""
    /// The correction Edit put in the fields; saving replaces it in place.
    @State private var editingCorrection: DictationCorrection?

    private var words: [String] { vocabulary.words }
    private var corrections: [DictationCorrection] { vocabulary.corrections }

    private var engine: DictationEngine {
        DictationEngine.resolved(engineRaw, isSupported: { $0.isSupportedOnThisDevice })
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Dictation", table: .voice), symbol: "mic", tint: .conduitAccent) {
            ConduitMenuPicker(
                value: engine.rawValue,
                choices: DictationEngine.available.map { (id: $0.rawValue, title: $0.title) },
                onSelect: select
            ) {
                Text("Engine").foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("voice.dictationEngine")
            Text(verbatim: engine.summary)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            voiceMessageEngine
            customWords
            correctionsList
        }
    }

    /// The stored voice message choice, or this id for following dictation
    /// (nothing stored, or a choice this device can't run).
    private static let sameAsDictation = "sameAsDictation"

    private var voiceMessageChoice: String {
        VoiceMessageEngine.ownChoice(voiceMessageEngineRaw, isSupported: { $0.isSupportedOnThisDevice })?.rawValue
            ?? Self.sameAsDictation
    }

    private var voiceMessageEngine: some View {
        VStack(alignment: .leading, spacing: 8) {
            ConduitMenuPicker(
                value: voiceMessageChoice,
                choices: [(id: Self.sameAsDictation, title: AppLocalization.string("Same as dictation", table: .voice))]
                    + DictationEngine.available.map { (id: $0.rawValue, title: $0.title) },
                onSelect: selectVoiceMessageEngine
            ) {
                Text("Voice message").foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("voice.voiceMessageEngine")
            Text("The words sent with a voice message, which are what Hermes reads. Choose another engine here to keep dictation on this iPhone while voice messages use Hermes, or the other way round.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if VoiceMessageEngine.current() == .hermes {
                Text("With Hermes, a voice message goes as soon as you send it, and Hermes writes the words when it arrives.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var customWords: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom words")
                .scaledFont(.subheadline.weight(.semibold))
            if vocabulary.isShared {
                SettingsRowScopeLine("Custom words", in: "Dictation")
            }
            Text(vocabulary.isShared
                 ? AppLocalization.string("Names and terms dictation and calls should expect, written the way you want them: your company, people, products. Kept on your Hermes, so your other devices and Hermes' own speech to text use them too.", table: .voice)
                 : AppLocalization.string("Names and terms dictation and calls should expect, written the way you want them: your company, people, products. Update the Conduit plugin and your Hermes keeps them for your other devices and its own speech to text.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            ForEach(words, id: \.self) { word in
                HStack(spacing: 10) {
                    Text(verbatim: word)
                        .scaledFont(.subheadline)
                    Spacer()
                    SettingsRowMenu(itemName: word, onEdit: {
                        draft = word
                        editingWord = word
                    }, onDelete: {
                        // Deleting the word in the field ends that edit, so Add
                        // can't put it straight back.
                        if editingWord == word {
                            editingWord = nil
                            draft = ""
                        }
                        save(words.filter { $0 != word })
                    })
                }
                .padding(.vertical, 2)
            }
            HStack(spacing: 8) {
                TextField(AppLocalization.string("Add a word or name", table: .voice), text: Binding(
                    get: { draft },
                    // Longer entries are cut, so the field shows what is kept.
                    set: { draft = String($0.prefix(DictationCustomWords.maximumLength)) }
                ))
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                    .accessibilityIdentifier("voice.dictationWordField")
                Button(editingWord == nil ? AppLocalization.string("Add") : AppLocalization.string("Save"), action: add)
                    .buttonStyle(.settingsPrimary)
                    .disabled(DictationCustomWords.canonicalized(draft).isEmpty || (editingWord == nil && words.count >= DictationCustomWords.maximumCount))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func select(_ raw: String) {
        engineRaw = raw
        if #available(iOS 26.0, *), raw == DictationEngine.appleSpeechAnalyzer.rawValue {
            // The model for your language, before the first dictation.
            Task { await SpeechAnalyzerDictationRecognizer.prepare() }
        }
    }

    private func selectVoiceMessageEngine(_ raw: String) {
        guard raw != Self.sameAsDictation else {
            voiceMessageEngineRaw = nil
            return
        }
        voiceMessageEngineRaw = raw
        if #available(iOS 26.0, *), raw == DictationEngine.appleSpeechAnalyzer.rawValue {
            Task { await SpeechAnalyzerDictationRecognizer.prepare() }
        }
    }

    private func add() {
        let word = DictationCustomWords.canonicalized(draft)
        guard !word.isEmpty else { return }
        if let editingWord {
            // Save while editing only ever replaces; a word that has gone
            // meanwhile ends the edit without adding one.
            if let index = words.firstIndex(of: editingWord) {
                var updated = words
                updated[index] = word
                save(updated)
            }
        } else {
            guard words.count < DictationCustomWords.maximumCount else { return }
            save(words + [word])
        }
        draft = ""
        editingWord = nil
    }

    private func save(_ updated: [String]) {
        vocabulary.save(words: updated, corrections: corrections)
    }

    private var correctionsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Corrections")
                .scaledFont(.subheadline.weight(.semibold))
            if vocabulary.isShared {
                SettingsRowScopeLine("Corrections", in: "Dictation")
            }
            Text("What dictation keeps getting wrong, and what you meant. Whatever engine heard it, the words are fixed before they reach the message, and calls are told too. When you fix dictated words before sending, Conduit offers to remember the fix.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            ForEach(corrections) { pair in
                HStack(spacing: 10) {
                    Text(verbatim: "\(pair.heard) → \(pair.written)")
                        .scaledFont(.subheadline)
                    Spacer()
                    SettingsRowMenu(itemName: pair.written, onEdit: {
                        heardDraft = pair.heard
                        writtenDraft = pair.written
                        editingCorrection = pair
                    }, onDelete: {
                        if editingCorrection == pair {
                            editingCorrection = nil
                            heardDraft = ""
                            writtenDraft = ""
                        }
                        vocabulary.save(words: words, corrections: corrections.filter { $0 != pair })
                    })
                }
                .padding(.vertical, 2)
            }
            HStack(spacing: 8) {
                TextField(AppLocalization.string("Heard as", table: .voice), text: Binding(
                    get: { heardDraft },
                    set: { heardDraft = String($0.prefix(DictationCustomWords.maximumLength)) }
                ))
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("voice.dictationHeardField")
                TextField(AppLocalization.string("Meant", table: .voice), text: Binding(
                    get: { writtenDraft },
                    set: { writtenDraft = String($0.prefix(DictationCustomWords.maximumLength)) }
                ))
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(addCorrection)
                .accessibilityIdentifier("voice.dictationWrittenField")
                Button(editingCorrection == nil ? AppLocalization.string("Add") : AppLocalization.string("Save"), action: addCorrection)
                    .buttonStyle(.settingsPrimary)
                    .disabled(DictationCorrections.canonicalized(DictationCorrection(heard: heardDraft, written: writtenDraft)) == nil)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func addCorrection() {
        guard let pair = DictationCorrections.canonicalized(DictationCorrection(heard: heardDraft, written: writtenDraft)) else { return }
        var updated = corrections
        if let editingCorrection {
            // Save while editing replaces it in place; one gone meanwhile
            // ends the edit without adding one.
            guard let index = updated.firstIndex(of: editingCorrection) else {
                self.editingCorrection = nil
                return
            }
            updated[index] = pair
        } else {
            updated.append(pair)
        }
        vocabulary.save(words: words, corrections: updated)
        heardDraft = ""
        writtenDraft = ""
        editingCorrection = nil
    }
}
