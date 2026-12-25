//
//  PastedTextAttachment.swift
//  Conduit
//
//  A long paste goes into the composer as a removable text attachment
//  instead of a wall of words in the field, as in Hermes Desktop. It is a
//  plain `.txt` file staged like any other, so it reaches Hermes as an
//  `@file:` reference whose text Hermes puts in the prompt, and a chat
//  reopened anywhere (Desktop included) shows it as pasted content.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What a composer did with text too long for its field.
enum LongPasteOutcome {
    /// It goes in as an attachment.
    case attached
    /// It goes nowhere, and the composer says why: the field, and what was
    /// selected in it, stay as they were.
    case refused
    /// It is the field's to insert, as any words.
    case field
}

enum PastedText {
    /// Past this many UTF-16 units a paste becomes an attachment, Hermes
    /// Desktop's threshold (apps/desktop large-paste.ts), so a paste
    /// behaves the same in both apps.
    static let characterThreshold = 3_000

    static func becomesAttachment(_ text: String) -> Bool {
        text.utf16.count > characterThreshold
    }

    /// The most text (UTF-16 units) one paste, drop or keyboard action puts
    /// in a composer's field. Past it the field isn't an option, wherever
    /// the text came from: a text view lays all of it out on the main
    /// thread, and 790,000 characters on one line left the app barely
    /// usable until they were sent (issue 5326).
    static let fieldLimit = 50_000

    static func fitsField(_ text: String) -> Bool {
        text.utf16.count <= fieldLimit
    }

    /// Where a long paste goes.
    enum Destination: Equatable {
        case attachment
        case field
        /// Too long for the field, and over the attachment limit.
        case overAttachmentLimit
        /// Too long for the field, where files can't be taken now.
        case noFiles
    }

    /// `takesFiles`: the composer stages files now. `attachesPastes`: it
    /// also takes an ordinary long paste as one (a chat being read back
    /// takes files but keeps those as words, which can wait there as a
    /// message). A paste past `fieldLimit` goes as a file wherever one can
    /// be taken, and never into the field.
    static func destination(of text: String, takesFiles: Bool, attachesPastes: Bool, limitMegabytes: Int) -> Destination {
        let fitsField = fitsField(text)
        let fitsFile = fits(text, limitMegabytes: limitMegabytes)
        if takesFiles, fitsFile, attachesPastes || !fitsField { return .attachment }
        if fitsField { return .field }
        return takesFiles ? .overAttachmentLimit : .noFiles
    }

    /// Why text too long for the field was left out where files can't go.
    static var noFilesMessage: String {
        AppLocalization.string("This text is too long for the message box and can't be attached as a file right now, so it wasn't added.", table: .chat)
    }

    /// The pasteboard types whose data is the words themselves. A text file
    /// copied from a share sheet or Files (JSON, CSV, a log) offers only its
    /// own type, never plain text, yet the field pastes it as words.
    /// Formatted text is left to the text system, which knows its words.
    static func plainTextTypes(in identifiers: [String]) -> [String] {
        identifiers.filter { identifier in
            guard let type = UTType(identifier), type.conforms(to: .text) else { return false }
            return ![UTType.rtf, .flatRTFD, .html, .image].contains { type.conforms(to: $0) }
        }
    }

    /// The words on the pasteboard, also when they were copied as a text
    /// file. Reads its contents, so only for a paste the user asked for.
    static func copiedText(on pasteboard: UIPasteboard) -> String? {
        if let text = pasteboard.string { return text }
        for type in plainTextTypes(in: pasteboard.types) {
            if let data = pasteboard.data(forPasteboardType: type), let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    /// Whether a chat composer takes a long paste as an attachment: not
    /// while it's locked, nor while its chat is on its way, whose waiting
    /// message is words only. Otherwise the paste stays in the field.
    static func chatComposerTakesPaste(enabled: Bool, waitsForChat: Bool) -> Bool {
        enabled && !waitsForChat
    }

    /// Whether a room's composer does: only on a plugin that stores the
    /// room's files, and never in a disbanded room.
    static func roomComposerTakesPaste(canStoreFiles: Bool, disbanded: Bool) -> Bool {
        canStoreFiles && !disbanded
    }

    /// Checked before the paste is staged, so one over the limit gets its
    /// notice at once.
    static func fits(_ text: String, limitMegabytes: Int) -> Bool {
        AttachmentSizeLimit.allows(byteCount: Int64(text.utf8.count), megabytes: limitMegabytes)
    }

    /// Past this a sent paste opens in Quick Look, which reads a file as it
    /// scrolls, instead of being laid out whole in a page.
    static let maxReadableBytes = 1_000_000

    /// Whether a sent paste's file is small enough to read in a page.
    static func opensAsText(fileAt url: URL) -> Bool {
        guard let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return false }
        return bytes <= maxReadableBytes
    }

    /// Desktop's name for a saved paste, `pasted_content_<stamp>_<hex>.txt`,
    /// which its chat reads as pasted content rather than a file.
    static func filename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        let random = String(format: "%06x", UInt32.random(in: 0...0xFFFFFF))
        return "pasted_content_\(formatter.string(from: now))_\(random).txt"
    }

    /// Whether a file is a paste, by that exact name, so a file the user
    /// picked isn't taken for one. Hermes may put its own prefix on the
    /// stored name, or `-N` after it.
    static func isPastedText(_ name: String) -> Bool {
        let last = (name as NSString).lastPathComponent
        return last.wholeMatch(of: #/.*pasted_content_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-\d{3}_[0-9a-f]{6}(?:-\d+)?\.txt/#) != nil
    }

    static func isPastedText(_ attachment: Attachment) -> Bool {
        attachment.kind == .document && isPastedText(attachment.name)
    }

    static var displayName: String { AppLocalization.string("Pasted text", table: .chat) }

    /// Stages a paste as a text attachment, checked against the attachment
    /// limit like a picked file.
    static func stage(_ text: String, limitMegabytes: Int) -> AttachmentStaging.StagedImport {
        write(text, name: filename(), id: UUID().uuidString, limitMegabytes: limitMegabytes)
    }

    /// The same attachment holding edited text: a new staged file under the
    /// same id and name, so the strip keeps its place and the chip reloads.
    /// The old file is the caller's to delete once the new one is in.
    static func restage(_ attachment: Attachment, with text: String, limitMegabytes: Int) -> AttachmentStaging.StagedImport {
        write(text, name: attachment.name, id: attachment.id, limitMegabytes: limitMegabytes)
    }

    private static func write(_ text: String, name: String, id: String, limitMegabytes: Int) -> AttachmentStaging.StagedImport {
        let data = Data(text.utf8)
        guard AttachmentSizeLimit.allows(byteCount: Int64(data.count), megabytes: limitMegabytes) else {
            return .tooLarge(displayName)
        }
        guard !data.isEmpty,
              let url = try? AttachmentStaging.destination(for: name),
              (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else {
            return .failed(displayName)
        }
        return .staged(Attachment(
            id: id,
            name: name,
            uri: url.absoluteString,
            mimeType: "text/plain",
            kind: .document
        ))
    }

    /// The staged file's text, nil when it can't be read.
    static func text(of attachment: Attachment) -> String? {
        guard let url = URL(string: attachment.uri), url.isFileURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The first `limit` characters of the staged file, reading only the
    /// start of it.
    static func prefix(of attachment: Attachment, limit: Int) -> String? {
        guard let url = URL(string: attachment.uri), url.isFileURL,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Four bytes a character at most, and one more character's worth,
        // so a character cut at the end is past the limit.
        guard let data = try? handle.read(upToCount: (limit + 1) * 4), !data.isEmpty else { return nil }
        return String(String(decoding: data, as: UTF8.self).prefix(limit))
    }

    /// The start of a message's first paste, for Hermes to title a new
    /// chat from (Desktop's `title_preview`, 1,000 characters): without it
    /// a message that is only a paste is titled from its file's name.
    static func titlePreview(in attachments: [Attachment], limit: Int = 1_000) -> String? {
        guard let paste = attachments.first(where: { isPastedText($0) }),
              let preview = prefix(of: paste, limit: limit)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !preview.isEmpty else { return nil }
        return preview
    }

    /// The chip's line: the first words of the paste's first 2,000
    /// characters.
    static func chipPreview(of attachment: Attachment) -> String? {
        prefix(of: attachment, limit: 2_000).map { preview(of: $0) }
    }

    /// The first words of a paste, for its chip.
    static func preview(of text: String, limit: Int = 80) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard firstLine.count > limit else { return firstLine }
        return String(firstLine.prefix(limit)) + "…"
    }

    /// A paste put back into the message: after what was typed, on a line
    /// of its own.
    static func joined(_ draft: String, with pasted: String) -> String {
        guard !pasted.isEmpty else { return draft }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return pasted }
        let separator = draft.hasSuffix("\n") ? "\n" : "\n\n"
        return draft + separator + pasted
    }
}

/// What a pasted-text chip's sheet can do with the paste besides showing
/// it. Nil actions show it read-only.
struct PastedTextActions {
    /// Keeps edited text as the attachment.
    let save: (String) -> Void
    /// Puts the text into the message and removes the attachment.
    let insertAsText: (String) -> Void
}

/// The paste behind a chip, to read, edit, or put back into the message.
struct PastedTextSheet: View {
    let attachment: Attachment
    let actions: PastedTextActions?

    @Environment(\.dismiss) private var dismiss
    @State private var original: String?
    @State private var text = ""
    @State private var unreadable = false
    /// What the sheet does as it closes, so the chip, which may go with
    /// it, is never asked to act while the sheet is still up.
    @State private var closing: Closing = .keep

    private enum Closing {
        case keep
        case insert
    }

    var body: some View {
        NavigationStack {
            Group {
                if unreadable {
                    ContentUnavailableView {
                        Label(AppLocalization.string("Conduit couldn't read the pasted text.", table: .chat), systemImage: "doc.text")
                    }
                } else if original == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if actions == nil {
                    // Its upload has started: read and select, not edit.
                    PastedTextReader(text: text)
                } else {
                    TextEditor(text: $text)
                        .scaledFont(.body)
                        .padding(.horizontal, 12)
                        .accessibilityIdentifier("composer.pastedText.editor")
                }
            }
            .navigationTitle(Text(PastedText.displayName))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Not for one the field couldn't hold (`fieldLimit`).
                if actions != nil, original != nil, PastedText.fitsField(text) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(AppLocalization.string("Paste as text", table: .chat)) {
                            Haptics.selection()
                            closing = .insert
                            dismiss()
                        }
                        .accessibilityIdentifier("composer.pastedText.insert")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task(id: attachment.uri) {
            let attachment = attachment
            let loaded = await Task.detached(priority: .userInitiated) {
                PastedText.text(of: attachment)
            }.value
            guard let loaded else {
                unreadable = true
                return
            }
            original = loaded
            text = loaded
        }
        .onDisappear {
            // Closed by Done, a swipe, or Paste as text: edits are kept
            // either way.
            guard let actions, let original else { return }
            switch closing {
            case .insert:
                actions.insertAsText(text)
            case .keep:
                if text != original { actions.save(text) }
            }
        }
    }
}

/// A paste to read and select.
private struct PastedTextReader: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .scaledFont(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
    }
}

/// A sent message's paste, read back from the host: all of it to read,
/// select or copy (issue 5111).
struct SentPastedTextSheet: View {
    let text: String

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    /// A new tap starts the confirmation over.
    @State private var copyCount = 0

    var body: some View {
        NavigationStack {
            PastedTextReader(text: text)
                .navigationTitle(Text(PastedText.displayName))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(copied ? AppLocalization.string("Copied") : AppLocalization.string("Copy")) {
                            UIPasteboard.general.string = text
                            Haptics.selection()
                            copied = true
                            copyCount += 1
                        }
                        .accessibilityIdentifier("chat.pastedText.copy")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(AppLocalization.string("Done")) { dismiss() }
                    }
                }
        }
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            await AskHermesPromptView.runCopiedConfirmation { copied = false }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}
