//
//  GroupRoomComposer.swift
//  Conduit
//
//  A group chat room's composer: the chat composer's card, attach menu and
//  dictation, without what only a session has (model, context ring, voice,
//  slash commands). It sends through `groups.send`; files go up through the
//  host's plugin first, since a room has no session to stage them in.
//

import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct GroupRoomComposer: View {
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let members: [GroupMember]
    /// The room's height between its bars and the keyboard, once known.
    var visibleHeight: CGFloat?

    @State private var draft = ""
    /// A whole room message quoted with the next one (its Quote button).
    @State private var replyReference: ComposerReplyReference?
    /// The bots picked in the "To" row, by tag, in the order picked. The
    /// next message is addressed to them; none picked, it goes to every bot.
    @State private var recipients: [String] = []
    @Environment(\.groupMemberTints) private var tints
    /// A Mac, or an iPad with the room: the controls stay showing, as in a
    /// chat (#1483).
    @Environment(\.composerStaysExpanded) private var staysExpanded
    /// A room split Settings covers, or a hidden tab's, keeps its field:
    /// Return and ⌘Return don't send from it.
    @Environment(\.v2Shell) private var shell
    @State private var attachments: [Attachment] = []
    /// Whether this composer is on screen: an import that finishes after it
    /// was replaced, with the room still open, drops its staged copies
    /// instead of landing in this gone view (issue 3702). A reference, so a
    /// finishing import reads the view's current answer.
    @State private var presence = GroupRoomComposerPresence()
    @State private var isFocused = false
    /// The mention row a hardware keyboard's arrows highlighted; typing
    /// clears it. And the draft whose list Escape closed.
    @State private var mentionHighlight: Int?
    @State private var mentionsDismissedFor: String?
    @State private var isUploading = false
    /// Drops still staging their files, by room: Send waits for the open
    /// room's, which would otherwise go in the next draft (issue 3637).
    @State private var stagingDropRooms: [String?] = []
    /// The upload in flight, cancelled when the composer goes away.
    @State private var uploadTask: Task<Void, Never>?
    @State private var composerError: String?
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showDocumentPicker = false
    @State private var showCamera = false
    @State private var isShowingFullEditor = false
    /// The draft is taller than the field, which a short room or large
    /// words make of a few lines.
    @State private var fieldScrolls = false
    /// A send from the full editor that keeps focus: the field takes it
    /// once the sheet has gone, as in a chat.
    @State private var focusesAfterFullEditor = false
    @StateObject private var dictation = ComposerDictationService()
    @ObservedObject private var dictationClips = DictationClipInbox.shared
    /// The draft as it was when dictation began; dictated text goes after it.
    @State private var dictationPrefix = ""
    /// The draft as dictation last wrote it, to tell its writes from typing.
    @State private var dictatedDraft: String?
    /// The whole draft as dictation last wrote it, read against the sent
    /// message for the corrections the person made (issue 4858).
    @State private var draftAsDictated: String?
    @State private var correctionOffer: [DictationCorrection] = []
    @AppStorage(AttachmentSizeLimit.preferenceKey) private var attachmentLimitMegabytes = AttachmentSizeLimit.defaultMegabytes

    private let controlSize = ComposerBar.controlSize

    private var surface: AppState.GroupRoomSurface? { appState.activeRoomSurface }

    private var hasText: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the room takes a message at all right now.
    private var roomAccepts: Bool {
        Self.roomAccepts(
            sendInFlight: appState.activeRoomSendInFlight,
            hasPendingMessage: appState.pendingRoomMessage != nil,
            isCopy: isCopy,
            copyTakesPosts: appState.activeRoomCopyTakesPosts,
            hostSends: appState.readingRoomRuntime { appState.groupCapabilities?.supports("groups.send") == true },
            isDisbanded: surface?.room.isDisbanded,
            showsSavedCopy: appState.activeRoomSavedAt != nil
        )
    }

    /// The room's gate, apart from the view so tests can drive it (issue
    /// 3669). A room you host takes a message while your plugin has
    /// `groups.send` and the room stands; a copy while its host takes posts.
    static func roomAccepts(
        sendInFlight: Bool,
        hasPendingMessage: Bool,
        isCopy: Bool,
        copyTakesPosts: Bool,
        hostSends: Bool,
        isDisbanded: Bool?,
        showsSavedCopy: Bool
    ) -> Bool {
        !sendInFlight
            // An ambiguous-outcome pending message owns the composer: retry
            // it explicitly (same event id) or it stays visible — a NEW
            // message typed meanwhile would be silently swallowed.
            && !hasPendingMessage
            && (isCopy ? copyTakesPosts : hostSends && isDisbanded == false)
            // Nothing goes from a room showing the phone's copy: its words
            // stay in the draft until Hermes is back.
            && !showsSavedCopy
    }

    /// A room someone else hosts: posts go through your Hermes, and files
    /// can't, since they'd stay on your Hermes.
    private var isCopy: Bool { surface?.copy != nil }

    private var canSend: Bool {
        (hasText || !attachments.isEmpty) && roomAccepts && !isUploading
            && !stagingDropRooms.contains(surface?.room.roomID)
    }

    /// A dictation's settle counts, so typing then ends it as in a chat.
    private var isDictationActive: Bool {
        dictation.isDictating || dictation.isCapturing || dictation.isStarting || dictation.isTranscribing
    }

    /// Send's place is dictation's Stop until its words are in, as in a
    /// chat (#1309), and the small mic steps aside meanwhile.
    private var dictationHoldsSendSlot: Bool {
        ComposerDictation.holdsSendSlot(isDictating: dictation.isDictating, isStarting: dictation.isStarting)
    }

    /// Resting, it is one slim bar: attach beside the field. Anything in
    /// progress opens the controls row under the field.
    private var rests: Bool {
        !staysExpanded && !inUse
    }

    /// What animates the bar open and closed; the layout rule changing
    /// switches it at once.
    private var inUse: Bool {
        isFocused || hasText || !attachments.isEmpty || isDictationActive || isUploading
            || composerError != nil || replyReference != nil || !recipients.isEmpty
    }

    private var mentionCandidates: [MentionAutocomplete.Candidate] {
        guard isFocused, mentionsDismissedFor != draft,
              let query = MentionAutocomplete.activeQuery(in: draft) else { return [] }
        return MentionAutocomplete.filter(MentionAutocomplete.roomCandidates(members), query: query)
    }

    /// The field's arrows, Tab, Escape and a highlighted Return, while the
    /// mention list shows (ComposerSuggestionKeys).
    private var mentionKeys: ComposerSuggestionKeys? {
        let count = mentionCandidates.count
        guard count > 0 else { return nil }
        return ComposerSuggestionKeys(hasHighlight: (mentionHighlight ?? count) < count) { key in
            let candidates = mentionCandidates
            switch key {
            case .up, .down:
                mentionHighlight = ComposerSuggestionHighlight.moved(mentionHighlight, by: key, count: candidates.count)
            case .dismiss:
                mentionHighlight = nil
                mentionsDismissedFor = draft
            case .choose, .chooseFirst:
                guard let index = ComposerSuggestionHighlight.picked(mentionHighlight, by: key, count: candidates.count)
                else { return }
                mentionHighlight = nil
                Haptics.selection()
                draft = MentionAutocomplete.completing(draft, with: candidates[index])
            }
        }
    }

    /// Solid, so the chat scrolling under the composer never shows
    /// through what is being typed.
    private var foundation: Color {
        colorScheme == .dark
            ? Color(red: 0.072, green: 0.080, blue: 0.106)
            : Color.white
    }

    private var stroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }

    // The composer's type is cut into stages, each over an erased view, so
    // no one type is long: iOS 27 decodes a view's type on the main
    // thread's stack as it first draws, and the chat composer's, spelled
    // out whole, ran it past its end (issue 4539, #4993).
    var body: some View {
        pickerStage(AnyView(handlerStage(AnyView(chromeStage(AnyView(stack))))))
    }

    private var stack: some View {
        VStack(spacing: 0) {
            notices
            if !mentionCandidates.isEmpty {
                MentionSuggestionList(candidates: mentionCandidates, highlighted: mentionHighlight) { candidate in
                    draft = MentionAutocomplete.completing(draft, with: candidate)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !rests, !pickableMembers.isEmpty {
                recipientRow
                    .padding(.top, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let replyReference {
                replyReferenceChip(replyReference)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
            }
            if !attachments.isEmpty {
                attachmentStrip
            }
            HStack(alignment: .bottom, spacing: 0) {
                if rests, !isCopy {
                    // Capped as in the controls row, so the field keeps
                    // its width at accessibility sizes. Its 6 pt hit padding
                    // already centres the 32 pt face in the 44 pt row.
                    attachButton
                        .conduitFixedGlyph()
                        .transition(.opacity)
                }
                field
            }
            .padding(.horizontal, 6)
            .padding(.top, 6)
            .padding(.bottom, rests ? 6 : 0)
            if !rests {
                controlsRow
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private func chromeStage(_ content: AnyView) -> some View {
        content
        .background(foundation, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .anchorPreference(key: RoomComposerBounds.self, value: .bounds) { $0 }
        .overlay {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(stroke, lineWidth: 1)
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: inUse)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: mentionCandidates.isEmpty)
        // Send and the mic give way to dictation's Stop, and come back.
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: dictationHoldsSendSlot)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func handlerStage(_ content: AnyView) -> some View {
        content
        // The view is keyed by room, so appear/change bracket exactly one
        // room: the draft and its files come back on reopen and are kept
        // as they change.
        .onAppear {
            presence.isShown = true
            draft = appState.activeRoomDraft()
            attachments = appState.activeRoomAttachments()
            applyQuoteRequest(appState.roomQuoteRequest)
            applyRecipientRequest(appState.roomRecipientRequest)
            applyDraftHandBack(appState.roomDraftHandBack)
            // A chat's transcript paste still waiting for focus isn't this
            // room's: a room can open over the chat without it leaving.
            ReturnKeyTextView.cancelPendingPaste()
            focusOnOpen()
        }
        // ⌘V in the room's transcript on a Mac: the field takes focus and
        // the paste, as a chat's does (issue 1692).
        .onReceive(ComposerPaste.requests) { target in
            guard target == .room, takesKeys else { return }
            isFocused = true
            ReturnKeyTextView.pasteOnceFocused()
        }
        .onChange(of: appState.roomQuoteRequest) { _, request in
            applyQuoteRequest(request)
        }
        .onChange(of: appState.roomDraftHandBack) { _, handBack in
            applyDraftHandBack(handBack)
        }
        .onChange(of: appState.roomDropRequest) { _, request in
            guard let request, appState.consumeRoomDropRequest(request.id) else { return }
            importDroppedFiles(request.providers)
        }
        // A dictation Retry added words to this room's kept draft, which
        // tracks the field as it changes: show it. Reading the kept draft
        // keeps both of two Retries that land in the same update.
        .onChange(of: appState.roomDraftAppend) { _, append in
            guard let append, let surface,
                  append.dashboardID == surface.dashboardID, append.roomID == surface.room.roomID else { return }
            draft = appState.activeRoomDraft()
        }
        .onChange(of: appState.roomRecipientRequest) { _, request in
            applyRecipientRequest(request)
        }
        // A picked bot that leaves drops off the To row, so the row shows
        // who the next message actually goes to.
        .onChange(of: pickableHandles) { _, handles in
            recipients.removeAll { !handles.contains($0.lowercased()) }
        }
        .onChange(of: draft) { _, text in
            appState.saveActiveRoomDraft(text)
            if text.isEmpty { draftAsDictated = nil }
            mentionHighlight = nil
            if mentionsDismissedFor != text { mentionsDismissedFor = nil }
            composerError = nil
            // Typing ends a dictation; the words so far stay.
            if ComposerDictation.isTyping(text, dictationWrote: dictatedDraft), isDictationActive {
                dictatedDraft = nil
                dictation.yieldToTyping()
            }
        }
        .onChange(of: attachments) { _, files in
            appState.saveActiveRoomAttachments(files)
        }
        .onChange(of: appState.isVoiceInUse) { _, inUse in
            // Voice took the microphone: dictation steps aside.
            if inUse { dictation.cancel() }
        }
        .onDisappear {
            // The camera's full-screen cover hides this composer without
            // replacing it: a capture it hands back still lands here.
            if !showCamera { presence.isShown = false }
            // A send whose files were still going up stops here; they stay
            // in the room's draft for the next visit.
            dictation.cancel()
            uploadTask?.cancel()
            // A transcript paste still waiting for focus belongs to this room.
            ReturnKeyTextView.cancelPendingPaste()
        }
    }

    private func pickerStage(_ content: AnyView) -> some View {
        content
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: ComposerBar.photoPickerSelectionLimit,
            selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos])
        )
        .conduitOutOfProcessAccentTint()
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            importPhotos(items)
        }
        .fileImporter(
            isPresented: $showDocumentPicker,
            allowedContentTypes: [.data],
            allowsMultipleSelection: true
        ) { result in
            importDocuments(result)
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraCapture(
                videoLimitMegabytes: GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes),
                onPhoto: { image in
                    importCapturedPhoto(image)
                },
                onVideo: { recording in
                    importRecordedVideo(recording)
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $isShowingFullEditor, onDismiss: {
            if focusesAfterFullEditor { isFocused = true }
            focusesAfterFullEditor = false
        }) {
            ComposerFullEditor(
                text: $draft,
                placeholder: AppLocalization.string("Message the room", table: .rooms),
                fieldIdentifier: "room.composer.fullEditor.field",
                enabled: true,
                onUserEdit: { _ in },
                onCollapse: { isShowingFullEditor = false },
                canSubmitFromReturn: canSubmitFromReturn,
                onSubmitFromReturn: { submitFromReturnKey() },
                onDropFiles: surface?.room.isDisbanded == false ? { providers in importDroppedFiles(providers) } : nil,
                onLongTextPaste: { attachLongPaste($0, fitsField: $1) },
                attachments: {
                    // A drop on the editor that left files out says so here,
                    // not only behind the sheet.
                    if let composerError, !composerError.isEmpty {
                        Label(composerError, systemImage: "exclamationmark.triangle.fill")
                            .scaledFont(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            // The slash note's spacing, so the two stack evenly.
                            .padding(.top, 10)
                    }
                    if showsSlashNote { notice(slashNote, color: .secondary) }
                    if showsStagingNote { notice(AppLocalization.string("Attaching…"), color: .secondary) }
                    if !attachments.isEmpty { attachmentStrip }
                },
                dictateButton: {
                    if !dictationHoldsSendSlot { dictateButton }
                },
                actionButton: { sendSlot(identifier: "room.composer.fullEditor.dictation.stop") }
            )
            .preferredColorScheme(appState.themePreference.colorScheme)
            .environmentObject(appState)
        }
    }

    /// A drop on this room still staging holds Send; the composer and the
    /// full editor say so (issue 3637).
    private var showsStagingNote: Bool {
        !isUploading && stagingDropRooms.contains(surface?.room.roomID)
    }

    // MARK: - Pieces

    @ViewBuilder
    private var notices: some View {
        if appState.activeRoomSendInFlight, appState.pendingRoomMessage == nil {
            // A poll can show the message delivered before the send's own
            // answer returns; Send stays off until it does.
            notice(AppLocalization.string("Sending…"), color: .secondary)
        }
        if isUploading {
            notice(AppLocalization.string("Uploading files…", table: .rooms), color: .secondary)
        }
        if showsStagingNote {
            notice(AppLocalization.string("Attaching…"), color: .secondary)
        }
        if showsSlashNote {
            notice(slashNote, color: .secondary)
        }
        if appState.pendingRoomMessage != nil, !appState.activeRoomSendInFlight {
            // The pending row owns the composer; say why Send is off
            // instead of leaving a silently disabled button.
            notice(AppLocalization.string(
                "Your previous message is still pending. Retry it from the room, or wait for it to deliver."
            ), color: .secondary)
        }
        UndeliveredDictationNotice(
            inbox: dictationClips,
            identity: dictationClipIdentity,
            delivering: appState.dictationClipsOnTheirWay,
            onRetry: retryDictationClip
        )
        if !correctionOffer.isEmpty {
            DictationCorrectionOfferNotice(offer: $correctionOffer)
        }
        // The session surface's error banner lives inside ChatView, which
        // this room surface replaces: room errors must render here.
        if let error = composerError ?? appState.errorMessage, !error.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(error)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if error == ComposerBar.cameraAccessMessage {
                    Button(AppLocalization.string("Open Settings")) {
                        composerError = nil
                        SystemSettings.open(.camera)
                    }
                    .scaledFont(.caption.weight(.semibold))
                }
            }
            .scaledFont(.caption)
            .foregroundStyle(.red)
            .padding(.horizontal, 14)
            .padding(.top, 10)
        }
    }

    /// Nothing runs a slash command in a room, so none is suggested; a
    /// draft that reads as one (leading spaces aside, as a chat reads it)
    /// says so, while the room would take it (issue 3657).
    private var showsSlashNote: Bool {
        Self.showsSlashNote(draft: draft, roomAccepts: roomAccepts)
    }

    static func showsSlashNote(draft: String, roomAccepts: Bool) -> Bool {
        roomAccepts && ComposerBar.readsAsSlashCommand(draft)
    }

    private var slashNote: String {
        AppLocalization.string("Rooms don’t run slash commands, so this goes to the bots as written.", table: .rooms)
    }

    private var showsExpand: Bool { Self.showsExpand(draft: draft, fieldScrolls: fieldScrolls) }

    /// A long draft, or any the field can't show whole. The button takes some
    /// of the field's width, so a draft that scrolls without it does with it.
    static func showsExpand(draft: String, fieldScrolls: Bool) -> Bool {
        fieldScrolls || draft.count > 240 || draft.filter({ $0 == "\n" }).count >= 3
    }

    private func notice(_ text: String, color: Color) -> some View {
        Text(text)
            .scaledFont(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 10)
    }

    /// The most the field takes: a chat's, or less of a room short of space
    /// (a keyboard up). In a short room leave up to 200 pt for the member
    /// strip, To row, controls and spacing (199 pt at the largest size).
    /// ReturnKeyTextEditor always keeps at least one whole line.
    static func fieldMaximum(visibleHeight: CGFloat?) -> CGFloat {
        guard let visibleHeight, visibleHeight > 0 else { return ComposerPasteTextView.tallest }
        let remaining = max(0, visibleHeight - 200)
        return min(ComposerPasteTextView.tallest, floor(visibleHeight * 0.4), remaining)
    }

    private var field: some View {
        ReturnKeyTextEditor(
            text: $draft,
            isFocused: $isFocused,
            accessibilityLabel: AppLocalization.string("Message the room", table: .rooms),
            accessibilityIdentifier: "room.composer.field",
            maxLines: 6,
            maxHeight: Self.fieldMaximum(visibleHeight: visibleHeight),
            onScrollsChange: { fieldScrolls = $0 },
            canSubmitFromReturn: canSubmitFromReturn,
            onSubmitFromReturn: { submitFromReturnKey() },
            onLongTextPaste: { attachLongPaste($0, fitsField: $1) },
            suggestionKeys: mentionKeys
        )
            .background(alignment: .topLeading) {
                if draft.isEmpty {
                    ComposerPlaceholderText(text: AppLocalization.string("Message the room", table: .rooms))
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 12)
            // Clear of the expand button once it shows.
            .padding(.trailing, showsExpand ? 44 : 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            // As tall as its words, up to its cap: with a least height alone the
            // frame takes less when the screen is short, and large words ran
            // over the To row and the buttons.
            .fixedSize(horizontal: false, vertical: true)
            .overlay(alignment: .topTrailing) {
                if showsExpand {
                    Button {
                        Haptics.selection()
                        isFocused = false
                        isShowingFullEditor = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(AppLocalization.string("Expand editor")))
                    .transition(.opacity)
                }
            }
    }

    private var controlsRow: some View {
        HStack(spacing: 8 - ComposerBar.controlHitPadding) {
            if !isCopy {
                attachButton
            }
            Spacer(minLength: 0)
            // Each control carries `controlHitPadding` around its 32 pt face
            // (44 pt real frame), so spacing 0 keeps 12 pt between faces with
            // zero overlap (issues 2525, 3933).
            HStack(spacing: 0) {
                if !dictationHoldsSendSlot {
                    dictateButton
                }
                sendSlot()
            }
        }
        .padding(.horizontal, 10 - ComposerBar.controlHitPadding)
        .padding(.top, 0)
        .padding(.bottom, 10 - ComposerBar.controlHitPadding)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    ComposerAttachmentChip(
                        attachment: attachment,
                        canRemove: !isUploading,
                        pastedText: isUploading ? nil : pastedTextActions(for: attachment.id)
                    ) {
                        attachments.removeAll { $0.id == attachment.id }
                        ComposerBar.discardStagedFile(attachment)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .frame(maxWidth: .infinity)
        .clipShape(Rectangle())
    }

    @ViewBuilder
    private var attachButton: some View {
        let canAttach = appState.canAttachRoomFiles
        Menu {
            if canAttach {
                if CameraCapture.isAvailable {
                    Button {
                        openCamera()
                    } label: {
                        Label(AppLocalization.string("Camera"), systemImage: "camera")
                    }
                }
                Button {
                    Haptics.selection()
                    showPhotoPicker = true
                } label: {
                    Label(AppLocalization.string("Photo Library"), systemImage: "photo")
                }
                Button {
                    Haptics.selection()
                    showDocumentPicker = true
                } label: {
                    Label(AppLocalization.string("Document"), systemImage: "doc")
                }
            } else {
                // Older plugins can't store a room's files; say what fixes it.
                Text(PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to send files to group chats.", table: .rooms)))
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(canAttach ? Color.primary : Color.secondary)
                .frame(width: controlSize, height: controlSize)
                .conduitGlassControl(cornerRadius: controlSize / 2, tint: .conduitAccent.opacity(0.08), interactive: false)
                .padding(ComposerBar.controlHitPadding)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(AppLocalization.string("Attach")))
        .disabled(isUploading)
        // The controls row is capped; touch and hold shows each control large.
        .accessibilityShowsLargeContentViewer {
            Label(AppLocalization.string("Attach"), systemImage: "plus")
        }
    }

    /// Tap to dictate into the draft, tap again to stop; the words are
    /// never sent on their own.
    private var dictateButton: some View {
        let canDictate = !appState.isVoiceInUse
        let isCapturing = dictation.isCapturing
        return Button {
            switch ComposerDictation.tap(
                isCapturing: dictation.isCapturing,
                isStarting: dictation.isStarting,
                canDictate: canDictate,
                isTranscribing: dictation.isTranscribing
            ) {
            case .start: beginDictation()
            case .stop: dictation.stop()
            case .cancelStart: dictation.cancel()
            case .nothing: break
            }
        } label: {
            Image(systemName: isCapturing ? "mic.fill" : "mic")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isCapturing ? Color.red : (canDictate ? Color.primary : Color.secondary))
                .symbolEffect(.pulse, isActive: isDictationActive && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: controlSize, height: controlSize)
                .conduitGlassControl(
                    cornerRadius: controlSize / 2,
                    tint: isCapturing ? .red.opacity(0.16) : .primary.opacity(0.025),
                    interactive: false
                )
                .padding(ComposerBar.controlHitPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canDictate && !isDictationActive)
        .accessibilityShowsLargeContentViewer {
            Label {
                dictateTitle(isCapturing: isCapturing)
            } icon: {
                Image(systemName: isCapturing ? "mic.fill" : "mic")
            }
        }
        .accessibilityLabel(dictateTitle(isCapturing: isCapturing))
    }

    private func dictateTitle(isCapturing: Bool) -> Text {
        if isCapturing { return Text(AppLocalization.string("Stop dictation")) }
        if dictation.isStarting { return Text(AppLocalization.string("Cancel dictation")) }
        if dictation.isTranscribing { return Text(AppLocalization.string("Transcribing")) }
        return Text(AppLocalization.string("Dictate"))
    }

    @ViewBuilder
    private func sendSlot(identifier: String = "room.composer.dictation.stop") -> some View {
        if dictationHoldsSendSlot {
            ComposerDictationStopButton(dictation: dictation, identifier: identifier)
        } else {
            sendButton
        }
    }

    private var sendButton: some View {
        Button {
            send()
        } label: {
            Group {
                if isUploading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .foregroundStyle(canSend || isUploading ? Color.white : Color.secondary.opacity(0.48))
            .frame(width: controlSize, height: controlSize)
            .conduitGlassControl(
                cornerRadius: controlSize / 2,
                tint: canSend || isUploading ? Color.conduitAccent : Color.primary.opacity(0.025),
                prominent: canSend,
                interactive: false
            )
            .padding(ComposerBar.controlHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityShowsLargeContentViewer {
            Label(AppLocalization.string("Send"), systemImage: "arrow.up")
        }
        .accessibilityLabel(Text(AppLocalization.string("Send")))
        .accessibilityIdentifier("room.composer.send")
    }

    /// The room on screen: not one split Settings covers, a hidden tab's,
    /// or one a Bot Chat on its way covers.
    private var takesKeys: Bool {
        shell.chatTakesKeys && appState.botChatComingOverAnother == nil
    }

    /// On a Mac a room opens ready to type, as a chat does (issue 1692).
    /// The view is keyed by room, so this runs once a room.
    private func focusOnOpen() {
        guard ComposerLayout.focusesOnOpen(), takesKeys else { return }
        Task { @MainActor in
            guard takesKeys, ComposerLayout.openMayTakeFocus else { return }
            isFocused = true
        }
    }

    // MARK: - Sending

    /// Return key sends (Settings > Chat > Keyboard), as in a chat: Return
    /// stands for Send, which is dictation's Stop while it runs.
    private var canSubmitFromReturn: Bool {
        shell.chatTakesKeys && appState.botChatComingOverAnother == nil && (canSend || dictationHoldsSendSlot)
    }

    private func submitFromReturnKey() -> Bool {
        // Checked live as well as in the field's gate, which a Bot Chat
        // coming over the room reaches a render later.
        guard appState.botChatComingOverAnother == nil else { return true }
        if dictationHoldsSendSlot {
            dictation.tapSlot()
            return true
        }
        guard canSend else { return false }
        send()
        return true
    }

    private func send() {
        guard canSend else { return }
        let typed = draft
        // Words typed over the dictation's: offered to remember (issue 4858).
        correctionOffer = draftAsDictated.map { DictationCorrectionLearner.candidates(dictated: $0, sent: typed) } ?? []
        draftAsDictated = nil
        let reply = replyReference
        let picked = recipients
        // The picked bots' tags lead the user's own words, so they show in
        // the sent bubble too. Files sent alone still carry the tags, or
        // every bot would answer them.
        let addressed = GroupRoomRecipients.addressing(typed, to: picked, members: members)
        // The quoted message goes ahead of that; with nothing typed, the
        // chip waits for the next message.
        let quoted = reply.flatMap { reply in
            hasText ? GroupRoomReplyQuote.outboundText(quoting: reply.text, author: reply.authorName, message: addressed) : nil
        }
        let text = quoted ?? addressed
        let sendsReply = quoted != nil
        let sendsRecipients = !picked.isEmpty
        let files = attachments
        dictation.stop()
        Haptics.light()
        // As in a chat: the field lets go after a send unless a Mac or a
        // hardware keyboard is typing on (ComposerLayout.keepsFocusAfterSend);
        // from the full editor it takes focus once the sheet has gone.
        if !ComposerLayout.keepsFocusAfterSend() {
            isFocused = false
        } else if isShowingFullEditor {
            focusesAfterFullEditor = true
        }
        isShowingFullEditor = false
        if sendsReply { replyReference = nil }
        if sendsRecipients { recipients = [] }
        if files.isEmpty {
            draft = ""
            Task {
                // The pending row owns the text only once AppState REGISTERS
                // the send. A declined send (connection or room changed
                // before the guards ran) hands the text back.
                let registered = await SentBubbleDeparture.$isUnderWay.withValue(true) {
                    await appState.sendGroupRoomMessage(text, threadID: sendsReply ? reply?.threadID : nil)
                }
                if !registered {
                    // Anything typed since goes after the text handed back.
                    draft = draft.isEmpty ? typed : typed + "\n" + draft
                    restoreAfterDecline(reply: sendsReply ? reply : nil, recipients: sendsRecipients ? picked : [])
                }
            }
            return
        }
        // Staged before someone else's agents joined, a file can be over
        // the 16 MB such a room shares: it stays in the draft, as when it's
        // staged now.
        let roomCap = appState.roomFileCapMegabytes
        let oversized = files.filter { file in
            !AttachmentSizeLimit.allows(byteCount: Int64(AppState.roomFilesBytes([file])), megabytes: roomCap)
        }
        if !oversized.isEmpty {
            composerError = GroupRoomFilesClient.tooLargeMessage(names: oversized.map { $0.name }, preference: attachmentLimitMegabytes,
                                                                 roomCap: roomCap)
            Haptics.error()
            restoreAfterDecline(reply: sendsReply ? reply : nil, recipients: sendsRecipients ? picked : [])
            return
        }
        isUploading = true
        let roomID = surface?.room.roomID
        // A room of another dashboard can share its id.
        let roomDashboardID = surface?.dashboardID
        uploadTask = Task {
            defer { isUploading = false }
            let message: AppState.RoomMessage
            do {
                message = try await appState.roomMessage(text, attachments: files)
            } catch {
                // Left the room: the files stay in its draft.
                if Task.isCancelled { return }
                composerError = AppLocalization.string("Attachment failed: \(UserFacingError.message(for: error))")
                Haptics.error()
                restoreAfterDecline(reply: sendsReply ? reply : nil, recipients: sendsRecipients ? picked : [])
                return
            }
            // Left for another room while the files went up: they never go
            // to the room open now. The typed text and the files stay in
            // this room's draft.
            guard !Task.isCancelled, appState.activeRoomSurface?.room.roomID == roomID,
                  appState.activeRoomSurface?.dashboardID == roomDashboardID else { return }
            // Uploaded: the composer hands over its text and files now, so a
            // second tap can't send them twice.
            // Typed on after it while the files went up: only the sent
            // text leaves the draft.
            let handedOver = !typed.isEmpty && draft.hasPrefix(typed)
            if handedOver {
                draft = String(draft.dropFirst(typed.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            attachments.removeAll { file in files.contains { $0.id == file.id } }
            let registered = await SentBubbleDeparture.$isUnderWay.withValue(true) {
                await appState.sendGroupRoomMessage(
                    message.text,
                    threadID: sendsReply ? reply?.threadID : nil,
                    attachments: message.attachments
                )
            }
            if registered {
                files.forEach(ComposerBar.discardStagedFile)
            } else {
                if handedOver, !typed.isEmpty { draft = draft.isEmpty ? typed : typed + "\n" + draft }
                attachments = files + attachments
                restoreAfterDecline(reply: sendsReply ? reply : nil, recipients: sendsRecipients ? picked : [])
            }
        }
    }

    // MARK: - Recipients

    private var pickableMembers: [GroupMember] { GroupRoomRecipients.pickable(members) }

    private var pickableHandles: Set<String> {
        Set(pickableMembers.compactMap { $0.handle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    }

    /// "To" and a chip per bot: tap to address the next message to it.
    private var recipientRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text(AppLocalization.string("To", table: .rooms))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                ForEach(pickableMembers, id: \.identityKey) { member in
                    recipientChip(member)
                }
            }
            .padding(.horizontal, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLocalization.string("To", table: .rooms))
        .accessibilityHint(AppLocalization.string("Only the bots you pick answer. With none picked, every bot can answer.", table: .rooms))
    }

    private func recipientChip(_ member: GroupMember) -> some View {
        let handle = member.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = GroupRoomTurns.displayName(of: member)
        let picked = recipients.contains { $0.caseInsensitiveCompare(handle) == .orderedSame }
        let tint = tints[member.identityKey].map { Color(uiColor: $0.readableColor) } ?? Color.conduitAccent
        return Button {
            Haptics.selection()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                if picked {
                    recipients.removeAll { $0.caseInsensitiveCompare(handle) == .orderedSame }
                } else {
                    recipients.append(handle)
                }
            }
        } label: {
            HStack(spacing: 5) {
                GroupMemberAvatar(member: member, name: name, size: 20)
                Text(name)
                    .scaledFont(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.leading, 3)
            .padding(.trailing, 10)
            .padding(.vertical, 3)
            .foregroundStyle(picked ? tint : Color.secondary)
            .background(
                Capsule().fill(picked ? tint.opacity(0.16) : Color.primary.opacity(0.05))
            )
            .overlay {
                Capsule().strokeBorder(picked ? tint.opacity(0.55) : Color.clear, lineWidth: 1)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func applyRecipientRequest(_ request: RoomRecipientRequest?) {
        guard let request else { return }
        appState.consumeRoomRecipientRequest(request.id)
        guard let member = pickableMembers.first(where: {
            $0.handle?.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(request.handle.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }), let handle = member.handle?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        if !recipients.contains(where: { $0.caseInsensitiveCompare(handle) == .orderedSame }) {
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                recipients.append(handle)
            }
        }
        Haptics.selection()
        isFocused = true
    }

    /// A send that didn't go through hands back its reply chip and picks,
    /// unless new ones were chosen meanwhile.
    private func restoreAfterDecline(reply: ComposerReplyReference?, recipients picked: [String]) {
        if let reply, replyReference == nil { replyReference = reply }
        if !picked.isEmpty, recipients.isEmpty { recipients = picked }
    }

    // MARK: - Quotes

    /// A refused post's text, back to edit: ahead of anything typed since.
    private func applyDraftHandBack(_ handBack: RoomDraftHandBack?) {
        guard let handBack else { return }
        appState.consumeRoomDraftHandBack(handBack.id)
        dictation.yieldToTyping()
        draft = draft.isEmpty ? handBack.text : handBack.text + "\n" + draft
        isFocused = true
    }

    /// A quote from the room (#385 in a chat): selected text joins the draft
    /// as a `>` quote; a message's Quote button attaches the whole message
    /// as the "Replying to…" chip. Either way the composer takes focus.
    private func applyQuoteRequest(_ request: ComposerQuoteRequest?) {
        guard let request else { return }
        appState.consumeRoomQuoteRequest(request.id)
        let announcement: String
        switch request.content {
        case .text(let quote):
            dictation.yieldToTyping()
            draft = ChatQuote.inserting(quote, into: draft)
            announcement = AppLocalization.string("Quoted in your message")
        case .reply(let reference):
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                replyReference = reference
            }
            announcement = AppLocalization.string("Replying to \(reference.authorName)")
        }
        Haptics.selection()
        isFocused = true
        UIAccessibility.post(
            notification: .announcement,
            argument: NSAttributedString(
                string: announcement,
                attributes: [.accessibilitySpeechQueueAnnouncement: true]
            )
        )
    }

    private func replyReferenceChip(_ reference: ComposerReplyReference) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "quote.bubble")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(AppLocalization.string("Replying to \(reference.authorName)"))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(reference.excerpt)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppLocalization.string("Sent with your next message"))
            Spacer(minLength: 0)
            Button {
                Haptics.selection()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                    replyReference = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.body)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Remove quoted reply"))
            .accessibilityIdentifier("room.composer.reply-reference.remove")
        }
        .padding(.leading, 12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: - Dictation

    private func beginDictation() {
        guard let token = dictation.reserveStart() else { return }
        composerError = nil
        dictationPrefix = draft
        dictatedDraft = nil
        Haptics.medium()
        dictation.onTranscript = { transcript in
            let prefix: String
            if ComposerDictation.draftIsAsDictationLeftIt(draft, prefix: dictationPrefix, lastWrite: dictatedDraft) {
                prefix = dictationPrefix
            } else if dictation.isTranscribing {
                // Words that never reached the draft (a Hermes upload) go
                // after whatever it holds now.
                prefix = draft
                dictationPrefix = draft
            } else {
                dictation.cancel()
                return
            }
            let next = ComposerDictation.draft(before: prefix, dictated: transcript)
            dictatedDraft = next
            draftAsDictated = next
            draft = next
        }
        dictation.onFinish = { _ in Haptics.light() }
        dictation.onFailure = { message in composerError = message }
        Task {
            do {
                try await dictation.start(token: token, hermesGateway: { appState.makeOpenRoomMicGateway() })
            } catch {
                composerError = UserFacingError.message(for: error)
            }
        }
    }

    /// Where this room's dictations keep their recordings: none in a room
    /// that takes no messages (disbanded, or a host without room sends),
    /// so it offers nothing to retry. A send in flight or a pending
    /// message only holds Send; the draft still takes words.
    private var dictationClipIdentity: String? {
        guard surface?.room.isDisbanded == false,
              appState.readingRoomRuntime({ appState.groupCapabilities?.supports("groups.send") == true }) else { return nil }
        return appState.roomDictationClipIdentity
    }

    /// Retry on a dictation whose words never came: one more upload of
    /// its kept recording. The words go to this room's draft, even if
    /// another room or chat opened meanwhile.
    private func retryDictationClip(_ clip: DictationClip) {
        guard let gateway = appState.makeOpenRoomMicGateway(), let surface = appState.activeRoomSurface else {
            composerError = AppLocalization.string("Dictation with Hermes needs a connection to Hermes.")
            return
        }
        let dashboardID = surface.dashboardID
        let roomID = surface.room.roomID
        // A far room's draft is kept on its own dashboard's runtime.
        let farRuntime = appState.farRoomRuntime
        composerError = nil
        Task {
            do {
                // With the person's corrections made, as a dictation's are (issue 4858).
                let words = try await DictationCorrections.apply(dictationClips.retry(clip, transcribe: gateway.transcribe))
                guard !words.isEmpty else {
                    composerError = AppLocalization.string("No speech was captured.")
                    return
                }
                // Through the room's kept draft: this composer may be gone,
                // or another one shows the room now. A room gone meanwhile
                // takes nothing: the recording stays for a Retry elsewhere.
                let taken: Bool
                if let farRuntime {
                    taken = appState.act(onRuntime: farRuntime) {
                        appState.appendToRoomDraft(words, dashboardID: dashboardID, roomID: roomID)
                    }
                } else {
                    taken = appState.appendToRoomDraft(words, dashboardID: dashboardID, roomID: roomID)
                }
                guard taken else { return }
                dictationClips.delivered(clip.id)
            } catch is CancellationError {
                return
            } catch is DictationClipUnreadable {
                composerError = AppLocalization.string("The recording couldn't be read. Try again in a moment.")
            } catch {
                composerError = AppLocalization.string("Hermes couldn't transcribe that: \(UserFacingError.message(for: error))")
            }
        }
    }

    // MARK: - Attachments

    private func openCamera() {
        composerError = nil
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            showCamera = true
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted { showCamera = true } else { showCameraAccessNotice() }
            }
        default:
            showCameraAccessNotice()
        }
    }

    private func showCameraAccessNotice() {
        composerError = ComposerBar.cameraAccessMessage
        Haptics.error()
    }

    private func importPhotos(_ items: [PhotosPickerItem]) {
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        Task {
            var outcomes: [AttachmentStaging.StagedImport] = []
            for (index, item) in items.enumerated() {
                outcomes.append(await Task.detached(priority: .userInitiated) {
                    await ComposerBar.stagePickedItem(item, ordinal: index + 1, limitMegabytes: limit)
                }.value)
            }
            finishImport(outcomes, target: target)
        }
    }

    private func importDocuments(_ result: Result<[URL], Error>) {
        let urls: [URL]
        switch result {
        case .success(let picked):
            urls = picked
        case .failure(let error):
            composerError = AppLocalization.string("Could not open the file: \(UserFacingError.message(for: error))")
            Haptics.error()
            return
        }
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        Task {
            var outcomes: [AttachmentStaging.StagedImport] = []
            for url in urls {
                outcomes.append(await Task.detached(priority: .userInitiated) {
                    ComposerBar.stageDocument(at: url, limitMegabytes: limit)
                }.value)
            }
            finishImport(outcomes, target: target)
        }
    }

    /// Files dropped on the room (#1408), staged like picked documents,
    /// even while a send's files go up: a send takes only its own files
    /// out of the draft. A plugin that can't store a room's files says
    /// what fixes it, as the Attach menu does. A folder isn't attached;
    /// the notice names it and says to drop the files inside.
    private func importDroppedFiles(_ providers: [NSItemProvider]) {
        // A disbanded room sends nothing, whichever target took the drop.
        guard !providers.isEmpty, surface?.room.isDisbanded == false else { return }
        guard appState.canAttachRoomFiles else {
            composerError = PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to send files to group chats.", table: .rooms))
            Haptics.error()
            return
        }
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        let roomID = surface?.room.roomID
        let files = providers.filter { !AttachmentDrop.isFolder($0) }
        // The cursor goes in the field, so typing goes with the files (desktop#932),
        // as in the chat: only folders attach nothing, so the keyboard stays down,
        // and a drop on the full editor leaves its own field focused.
        if !files.isEmpty, !isShowingFullEditor { isFocused = true }
        let folders = files.count < providers.count ? AttachmentDrop.folderNames(in: providers) : nil
        if !files.isEmpty { stagingDropRooms.append(roomID) }
        Task {
            let outcomes = await AttachmentDrop.stage(files, limitMegabytes: limit)
            if !files.isEmpty, let staged = stagingDropRooms.firstIndex(of: roomID) {
                stagingDropRooms.remove(at: staged)
            }
            finishImport(outcomes, target: target, folders: folders)
        }
    }

    private func importCapturedPhoto(_ image: UIImage) {
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                ComposerBar.stageCapturedPhoto(image, limitMegabytes: limit)
            }.value
            finishImport([outcome], target: target)
        }
    }

    /// A video recorded with Camera, staged as a chat's is, within the
    /// room's limit.
    private func importRecordedVideo(_ recording: URL?) {
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        Task {
            let outcome: AttachmentStaging.StagedImport
            if let recording {
                outcome = await Task.detached(priority: .userInitiated) {
                    await ComposerVideoCapture.stage(recordingAt: recording, limitMegabytes: limit)
                }.value
            } else {
                outcome = .failed(AttachmentTypePolicy.filename(suggested: nil, type: .quickTimeMovie))
            }
            finishImport([outcome], target: target)
        }
    }

    /// A long paste goes in as a text attachment, written before this
    /// answers and uploaded to the room's files like any other. Where the
    /// room can't store files it stays in the field as before
    /// (`PastedText.roomComposerTakesPaste`), unless the field can't hold
    /// it: that one is left out with a notice.
    private func attachLongPaste(_ pasted: String, fitsField: Bool) -> LongPasteOutcome {
        let takesFiles = PastedText.roomComposerTakesPaste(
            canStoreFiles: appState.canAttachRoomFiles,
            disbanded: surface?.room.isDisbanded != false
        )
        let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
        let target = Self.importTarget(surface)
        switch PastedText.destination(of: pasted, fitsField: fitsField, takesFiles: takesFiles, attachesPastes: takesFiles, limitMegabytes: limit) {
        case .attachment:
            break
        case .field:
            return .field
        case .overAttachmentLimit:
            finishImport([.tooLarge(PastedText.displayName)], target: target)
            return .refused
        case .noFiles:
            composerError = PastedText.noFilesMessage
            Haptics.error()
            return .refused
        }
        let outcome = PastedText.stage(pasted, limitMegabytes: limit)
        guard case .staged = outcome else {
            // The file couldn't be written: the words go in the field after
            // all, so the paste isn't lost, or stay on the clipboard.
            if fitsField { return .field }
            finishImport([outcome], target: target)
            return .refused
        }
        composerError = nil
        finishImport([outcome], target: target)
        return .attached
    }

    /// The sheet behind a pasted text's chip: edits replace its file, and
    /// Paste as text moves it into the field, after what was typed. Clearing
    /// all its text removes it, as × does.
    private func pastedTextActions(for id: String) -> PastedTextActions {
        PastedTextActions(
            save: { edited in
                guard let old = attachments.first(where: { $0.id == id }) else { return }
                guard !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    attachments.removeAll { $0.id == id }
                    ComposerBar.discardStagedFile(old)
                    return
                }
                let limit = GroupRoomFilesClient.stagingLimit(preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
                guard PastedText.fits(edited, limitMegabytes: limit) else {
                    composerError = GroupRoomFilesClient.tooLargeMessage(names: [PastedText.displayName], preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
                    Haptics.error()
                    return
                }
                Task {
                    let outcome = await Task.detached(priority: .userInitiated) {
                        PastedText.restage(old, with: edited, limitMegabytes: limit)
                    }.value
                    switch outcome {
                    case .staged(let updated):
                        // Removed or sent meanwhile: the edit has nothing
                        // left to replace.
                        guard let index = attachments.firstIndex(where: { $0.id == id && $0.uri == old.uri }) else {
                            ComposerBar.discardStagedFile(updated)
                            return
                        }
                        attachments[index] = updated
                        ComposerBar.discardStagedFile(old)
                    case .tooLarge(let name):
                        composerError = GroupRoomFilesClient.tooLargeMessage(names: [name], preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes)
                        Haptics.error()
                    case .failed(let name):
                        composerError = AppLocalization.string("Could not prepare \(name) for upload.")
                        Haptics.error()
                    }
                }
            },
            insertAsText: { pasted in
                guard let attachment = attachments.first(where: { $0.id == id }) else { return }
                attachments.removeAll { $0.id == id }
                ComposerBar.discardStagedFile(attachment)
                draft = PastedText.joined(draft, with: pasted)
            }
        )
    }

    /// The room an import is for, by dashboard too: room ids are only
    /// unique per host, so another dashboard's room of the same id isn't it.
    static func importTarget(_ surface: AppState.GroupRoomSurface?) -> String? {
        surface.map { "\($0.dashboardID.uuidString)|\($0.copy?.id ?? $0.room.roomID)" }
    }

    /// Whether an import's files land in this composer when staging ends:
    /// only in the room it began in (`target`, against the room open now)
    /// and while this composer is still the one on screen. A composer that
    /// was replaced (a room copy's bar, a reopen) or a room left drops the
    /// staged copies; the camera's cover hides the composer without
    /// replacing it, so it counts as shown (issue 3702).
    static func importLands(target: String?, active: AppState.GroupRoomSurface?, composerShown: Bool) -> Bool {
        target != nil && importTarget(active) == target && composerShown
    }

    /// One cue per selection: the error and its message when anything was
    /// left out, otherwise a light tap.
    private func finishImport(_ outcomes: [AttachmentStaging.StagedImport], target: String?, folders: [String]? = nil) {
        guard Self.importLands(target: target, active: appState.activeRoomSurface, composerShown: presence.isShown) else {
            for case .staged(let attachment) in outcomes {
                ComposerBar.discardStagedFile(attachment)
            }
            return
        }
        var oversized: [String] = []
        var failed: [String] = []
        for outcome in outcomes {
            switch outcome {
            case .staged(let attachment): attachments.append(attachment)
            case .tooLarge(let name): oversized.append(name)
            case .failed(let name): failed.append(name)
            }
        }
        var messages: [String] = []
        if !oversized.isEmpty {
            messages.append(GroupRoomFilesClient.tooLargeMessage(names: oversized, preference: attachmentLimitMegabytes, roomCap: appState.roomFileCapMegabytes))
        }
        if !failed.isEmpty {
            let list = failed.joined(separator: ", ")
            messages.append(AppLocalization.string("Could not prepare \(list) for upload."))
        }
        if let folders {
            messages.append(AttachmentDrop.folderMessage(names: folders))
        }
        if messages.isEmpty {
            if !outcomes.isEmpty { Haptics.light() }
        } else {
            composerError = messages.joined(separator: "\n")
            Haptics.error()
        }
    }
}

/// GroupRoomComposer's on-screen state, read by imports that finish later.
final class GroupRoomComposerPresence {
    var isShown = false
}
