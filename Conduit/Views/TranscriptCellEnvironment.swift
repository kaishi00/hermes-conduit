//
//  TranscriptCellEnvironment.swift
//  Conduit
//
//  What a transcript row reads from the chat's environment, handed to the
//  row's own hosting controller (#1533, the transcript rewrite).
//

import SwiftUI

/// What a transcript row reads from the chat's environment (#1533, the
/// transcript rewrite). Each row draws in a hosting controller of its own,
/// the root of its own SwiftUI hierarchy, so it inherits nothing from
/// ChatView: every value a row reads comes through here.
/// scripts/check-transcript-environment.py fails when one of Conduit's
/// environment keys is neither copied here nor listed in `setInsideRows`.
struct TranscriptCellEnvironment: Equatable {
    /// Keys the rows set themselves, where they read them, for what they
    /// hold: they aren't copied from the chat (the checker reads this
    /// list). The checker sees only that something in Conduit sets each,
    /// not where, so a key set above the transcript is copied, never
    /// listed here.
    static let setInsideRows = [
        "richSourceActionsOnRow",
        "textSelectionTint",
        "markupDrawsInPlace",
        "markdownReferences",
        "markdownTapsCardsOnly",
        "chatPinReplyAction",
        "chatQuoteSourceID",
        "richChecklistContext",
        "richChecklistInChat",
        "richCardActions",
        "richCardHostDashboard",
        // The kept pane sets it on its own rows (chatRowsBeside), which
        // draw outside the transcript; a transcript row's is nil.
        "chatRowsKeptChat",
        // The call screen's control row sets it for its own buttons; no
        // transcript row reads it.
        "liveVoiceCallButtonSlotWidth",
        // The shell sets it for the main button in a Duo's status strip;
        // no transcript row reads it.
        "v2MainButtonDiameter",
        // The shell sets it on the list column, for a chat row's Open
        // Beside; no transcript row reads it.
        "v2BesideChatFits",
        // Settings sets them on a page Settings search opened, for its
        // cards; no transcript row reads them.
        "settingsLanding",
        "settingsScroll",
        // Settings sets it on the pages home opens, for their cards' scope
        // lines; no transcript row reads it.
        "settingsScopes",
        // A card a reply made sets drawnCard over itself; the other two are
        // set only on the copy its picture is drawn from.
        "drawnCard",
        "cardPicture",
        "pictureLoads",
    ]

    // Conduit's
    var chatRowState: ChatRowState
    var chatRowActions: ChatRowActions?
    @OptionalIdentityEquatable var chatRowDisclosure: ChatRowDisclosure?
    @OptionalIdentityEquatable var imageGallery: ImageGallerySource?
    var selectableTextDrawsUntilTouched: Bool
    var composerStaysExpanded: Bool
    var chatWidthTextSteps: Int
    var columnText: ColumnText?
    var chatTextSize: ChatTextAppearance
    var markdownTablePlainCells: Bool
    var quotedReplyJump: QuotedReplyJumpAction?
    var chatQuoteAction: ChatQuoteAction?
    var markdownJoinsProseRuns: Bool
    /// Whether a preview in this transcript offers its controls in place.
    var inlinePreviewInteractionEnabled: Bool
    /// The chat that interaction belongs to.
    var inlinePreviewOwner: String
    @OptionalIdentityEquatable var gatewayMediaFiles: GatewayMediaDataURLResolver?
    @OptionalIdentityEquatable var roomFilePictures: GatewayMediaDataURLResolver?
    @OptionalIdentityEquatable var roomFileReads: GatewayMediaDataURLResolver?
    var v2Shell: V2ShellContext
    var v2OpenBeside: V2OpenBeside?
    var botZoomNamespace: Namespace.ID?
    var botsHomeCovered: Bool
    var tipsCovered: Bool
    var botPortraitSize: CGFloat
    var botChatZoomed: Bool
    var rosterRowsInScroll: Bool
    /// A board in a row reads the far profile Tasks shows (never in a
    /// chat's transcript, where it stays false).
    var readsFarTasks: Bool
    var v2TabBarClearance: CGFloat
    /// The side safe area the chat's column takes (#1900); no row reads it yet.
    var windowSideInsets: WindowSideInsets?
    var v2ComposerRests: Bool
    var groupMemberTints: [String: CustomAccentColor]
    var readsOpenRoomRuntime: Bool
    var roomTileDashboardID: UUID?
    var groupRoomLooks: RoomLooks
    /// A tab's held updates (Bots Home's), for a bot's face; nil under a
    /// chat, whose faces follow AppState. No row's size hangs on it.
    @OptionalIdentityEquatable var v2ShownUpdates: V2ShownUpdates?
    var conduitAccent: ConduitAccent
    var settingsGlowTint: Color?
    /// Whose window background a backdrop in a row shows; no row's size hangs on it.
    var conduitBackgroundOwner: ConduitBackgroundOwner?
    /// A sheet's half-open height under a laptop-posture fold; no row's size
    /// hangs on it.
    var foldSheetLower: CGFloat?
    // SwiftUI's that the chat or the app sets (traits carry the rest)
    var locale: Locale
    var dynamicTypeSize: DynamicTypeSize
    var font: Font?
    var colorScheme: ColorScheme
    var layoutDirection: LayoutDirection
    var horizontalSizeClass: UserInterfaceSizeClass?
    var scenePhase: ScenePhase
    var isEnabled: Bool
    /// Not compared: an action has no equality, and the app's is set once.
    @EqualityIgnored var openURL: OpenURLAction

    /// The values at the transcript, the chat's disclosure in place of any
    /// other (the stack set it on the rows).
    init(_ values: EnvironmentValues, disclosure: ChatRowDisclosure?) {
        chatRowState = values.chatRowState
        chatRowActions = values.chatRowActions
        chatRowDisclosure = disclosure
        imageGallery = values.imageGallery
        selectableTextDrawsUntilTouched = values.selectableTextDrawsUntilTouched
        composerStaysExpanded = values.composerStaysExpanded
        chatWidthTextSteps = values.chatWidthTextSteps
        columnText = values.columnText
        chatTextSize = values.chatTextSize
        markdownTablePlainCells = values.markdownTablePlainCells
        quotedReplyJump = values.quotedReplyJump
        chatQuoteAction = values.chatQuoteAction
        markdownJoinsProseRuns = values.markdownJoinsProseRuns
        inlinePreviewInteractionEnabled = values.inlinePreviewInteractionEnabled
        inlinePreviewOwner = values.inlinePreviewOwner
        gatewayMediaFiles = values.gatewayMediaFiles
        roomFilePictures = values.roomFilePictures
        roomFileReads = values.roomFileReads
        v2Shell = values.v2Shell
        v2OpenBeside = values.v2OpenBeside
        botZoomNamespace = values.botZoomNamespace
        botsHomeCovered = values.botsHomeCovered
        tipsCovered = values.tipsCovered
        botPortraitSize = values.botPortraitSize
        botChatZoomed = values.botChatZoomed
        rosterRowsInScroll = values.rosterRowsInScroll
        readsFarTasks = values.readsFarTasks
        v2TabBarClearance = values.v2TabBarClearance
        windowSideInsets = values.windowSideInsets
        v2ComposerRests = values.v2ComposerRests
        groupMemberTints = values.groupMemberTints
        readsOpenRoomRuntime = values.readsOpenRoomRuntime
        roomTileDashboardID = values.roomTileDashboardID
        groupRoomLooks = values.groupRoomLooks
        v2ShownUpdates = values.v2ShownUpdates
        conduitAccent = values.conduitAccent
        settingsGlowTint = values.settingsGlowTint
        conduitBackgroundOwner = values.conduitBackgroundOwner
        foldSheetLower = values.foldSheetLower
        locale = values.locale
        dynamicTypeSize = values.dynamicTypeSize
        font = values.font
        colorScheme = values.colorScheme
        layoutDirection = values.layoutDirection
        horizontalSizeClass = values.horizontalSizeClass
        scenePhase = values.scenePhase
        isEnabled = values.isEnabled
        openURL = values.openURL
    }

    /// What a row's height hangs on besides its width and content: the
    /// text's size and face, at the chat's and the system's size.
    var textScope: String {
        "\(chatTextSize)|\(dynamicTypeSize)|\(chatWidthTextSteps)|\(String(describing: columnText))|\(String(describing: font))"
    }

    /// Whether a row could measure differently under `other` (issue 1763,
    /// #2341 review): equal apart from what only colors or pauses a row, or
    /// what no row reads (the app's phase, enabled state and color scheme,
    /// Bots Home's cover, the tips' cover, the roster's scroll, the tab bar's clearance, the
    /// side insets, the tints, a fold's sheet height). Those leave every row's measured height
    /// current (TranscriptLayout.forgetCurrentMeasurements).
    func measuresLike(_ other: Self) -> Bool {
        var same = other
        same.scenePhase = scenePhase
        same.isEnabled = isEnabled
        same.colorScheme = colorScheme
        same.botsHomeCovered = botsHomeCovered
        same.tipsCovered = tipsCovered
        same.rosterRowsInScroll = rosterRowsInScroll
        same.v2TabBarClearance = v2TabBarClearance
        same.windowSideInsets = windowSideInsets
        same.conduitAccent = conduitAccent
        same.settingsGlowTint = settingsGlowTint
        same.conduitBackgroundOwner = conduitBackgroundOwner
        same.inlinePreviewInteractionEnabled = inlinePreviewInteractionEnabled
        same.inlinePreviewOwner = inlinePreviewOwner
        same.foldSheetLower = foldSheetLower
        same.groupMemberTints = groupMemberTints
        same.readsOpenRoomRuntime = readsOpenRoomRuntime
        same.roomTileDashboardID = roomTileDashboardID
        same.v2ShownUpdates = v2ShownUpdates
        return self == same
    }

    /// Which rows could measure differently under this environment than
    /// under `other` (issue 2358). A turn starting or ending, or a reply
    /// landing, moves only the rows' state that names its rows (the
    /// running turn's, the newest reply, the follow-ups' board, a run's
    /// summary, a teammate's reply), so only those rows forget their
    /// heights; anything else changing still forgets every row's.
    func measurementChange(from other: Self) -> TranscriptMeasurementChange {
        if measuresLike(other) { return .none }
        let new = chatRowState
        let old = other.chatRowState
        var rest = other
        rest.chatRowState.isBusy = new.isBusy
        rest.chatRowState.cardsCanSend = new.cardsCanSend
        rest.chatRowState.latestAssistantMessageID = new.latestAssistantMessageID
        rest.chatRowState.retryableReplyID = new.retryableReplyID
        rest.chatRowState.followUpBoardRowID = new.followUpBoardRowID
        rest.chatRowState.teammateReplies = new.teammateReplies
        rest.chatRowState.placedBoardIDs = new.placedBoardIDs
        rest.chatRowState.shownBoards = new.shownBoards
        rest.chatRowState.shownBoardRows = new.shownBoardRows
        rest.chatRowState.stepSummaries = new.stepSummaries
        rest.chatRowState.stepSummariesAsked = new.stepSummariesAsked
        rest.chatRowState.cardInDeck = new.cardInDeck
        guard measuresLike(rest) else { return .all }
        // `cardsCanSend` only enables a card's buttons; the follow-ups it
        // shows or hides go with `followUpBoardRowID`.
        var messages: Set<String> = []
        for (before, after) in [
            (old.latestAssistantMessageID, new.latestAssistantMessageID),
            (old.retryableReplyID, new.retryableReplyID),
            (old.followUpBoardRowID, new.followUpBoardRowID),
            (old.cardInDeck, new.cardInDeck),
        ] where before != after {
            if let before { messages.insert(before) }
            if let after { messages.insert(after) }
        }
        for id in Set(old.teammateReplies.keys).union(new.teammateReplies.keys)
        where old.teammateReplies[id] != new.teammateReplies[id] {
            messages.insert(id)
        }
        // A reply draws the boards its lines place (issue 3215), and the
        // follow-ups of the one whose follow-ups show: a board taken from
        // its conduit_show row, or that row's follow-ups coming or going,
        // changes that reply's height. The row itself leaves the transcript.
        let followUpRows = old.followUpBoardRowID != new.followUpBoardRowID
            ? Set([old.followUpBoardRowID, new.followUpBoardRowID].compactMap { $0 })
            : Set<String>()
        for reply in Set(old.placedBoardIDs.keys).union(new.placedBoardIDs.keys) {
            let before = old.placedBoardIDs[reply] ?? []
            let after = new.placedBoardIDs[reply] ?? []
            if before != after || after.contains(where: { id in
                old.shownBoards[id] != new.shownBoards[id] || old.shownBoardRows[id] != new.shownBoardRows[id]
                    || (new.shownBoardRows[id].map { followUpRows.contains($0) } ?? false)
            }) {
                messages.insert(reply)
            }
        }
        var runs: Set<String> = []
        for key in Set(old.stepSummaries.keys).union(new.stepSummaries.keys)
        where old.stepSummaries[key] != new.stepSummaries[key] {
            runs.insert(key)
        }
        runs.formUnion(old.stepSummariesAsked.symmetricDifference(new.stepSummariesAsked))
        return .rows(messages: messages, runs: runs, turn: old.isBusy != new.isBusy)
    }
}

extension View {
    /// Applies what the chat's environment had for the rows.
    func transcriptCellEnvironment(_ values: TranscriptCellEnvironment) -> some View {
        modifier(TranscriptCellConduitEnvironment(values: values))
            .modifier(TranscriptCellSystemEnvironment(values: values))
    }
}

private struct TranscriptCellConduitEnvironment: ViewModifier {
    let values: TranscriptCellEnvironment

    func body(content: Content) -> some View {
        content
            .environment(\.chatRowState, values.chatRowState)
            .environment(\.chatRowActions, values.chatRowActions)
            .environment(\.chatRowDisclosure, values.chatRowDisclosure)
            .environment(\.imageGallery, values.imageGallery)
            .environment(\.selectableTextDrawsUntilTouched, values.selectableTextDrawsUntilTouched)
            .environment(\.composerStaysExpanded, values.composerStaysExpanded)
            .environment(\.chatWidthTextSteps, values.chatWidthTextSteps)
            .environment(\.columnText, values.columnText)
            .environment(\.chatTextSize, values.chatTextSize)
            .environment(\.markdownTablePlainCells, values.markdownTablePlainCells)
            .modifier(TranscriptCellConduitEnvironmentMore(values: values))
    }
}

private struct TranscriptCellConduitEnvironmentMore: ViewModifier {
    let values: TranscriptCellEnvironment

    func body(content: Content) -> some View {
        content
            .environment(\.quotedReplyJump, values.quotedReplyJump)
            .environment(\.chatQuoteAction, values.chatQuoteAction)
            .environment(\.markdownJoinsProseRuns, values.markdownJoinsProseRuns)
            .environment(\.inlinePreviewInteractionEnabled, values.inlinePreviewInteractionEnabled)
            .environment(\.inlinePreviewOwner, values.inlinePreviewOwner)
            .environment(\.gatewayMediaFiles, values.gatewayMediaFiles)
            .environment(\.roomFilePictures, values.roomFilePictures)
            .environment(\.roomFileReads, values.roomFileReads)
            .environment(\.v2Shell, values.v2Shell)
            .environment(\.v2OpenBeside, values.v2OpenBeside)
            .environment(\.botZoomNamespace, values.botZoomNamespace)
            .environment(\.botsHomeCovered, values.botsHomeCovered)
            .environment(\.tipsCovered, values.tipsCovered)
            .environment(\.botPortraitSize, values.botPortraitSize)
            .environment(\.botChatZoomed, values.botChatZoomed)
            .environment(\.rosterRowsInScroll, values.rosterRowsInScroll)
            .environment(\.readsFarTasks, values.readsFarTasks)
            .environment(\.v2TabBarClearance, values.v2TabBarClearance)
            .environment(\.windowSideInsets, values.windowSideInsets)
            .environment(\.v2ComposerRests, values.v2ComposerRests)
            .environment(\.groupMemberTints, values.groupMemberTints)
            .environment(\.readsOpenRoomRuntime, values.readsOpenRoomRuntime)
            .environment(\.roomTileDashboardID, values.roomTileDashboardID)
            .environment(\.groupRoomLooks, values.groupRoomLooks)
            .environment(\.v2ShownUpdates, values.v2ShownUpdates)
            .environment(\.conduitAccent, values.conduitAccent)
            .environment(\.settingsGlowTint, values.settingsGlowTint)
            .environment(\.conduitBackgroundOwner, values.conduitBackgroundOwner)
            .environment(\.foldSheetLower, values.foldSheetLower)
    }
}

private struct TranscriptCellSystemEnvironment: ViewModifier {
    let values: TranscriptCellEnvironment

    func body(content: Content) -> some View {
        content
            .environment(\.locale, values.locale)
            .environment(\.dynamicTypeSize, values.dynamicTypeSize)
            .environment(\.font, values.font)
            .environment(\.colorScheme, values.colorScheme)
            .environment(\.layoutDirection, values.layoutDirection)
            .environment(\.horizontalSizeClass, values.horizontalSizeClass)
            .environment(\.scenePhase, values.scenePhase)
            .environment(\.isEnabled, values.isEnabled)
            .environment(\.openURL, values.openURL)
            .tint(Color.conduitAccent)
    }
}

/// Which of the transcript's rows forget their measured heights when its
/// environment changes (TranscriptCellEnvironment.measurementChange).
enum TranscriptMeasurementChange: Equatable {
    /// None: nothing a row's height reads changed.
    case none
    /// Every row, on screen or not.
    case all
    /// The rows of `messages`, the rows of the step runs whose summary key
    /// is in `runs`, and with `turn` every row after the last message sent
    /// (the running turn's: its run draws live while Hermes works).
    case rows(messages: Set<String>, runs: Set<String>, turn: Bool)

    /// The ids of `rows` this change reaches; nil for every row.
    func rowIDs(in rows: [TranscriptRow]) -> Set<String>? {
        switch self {
        case .none: return []
        case .all: return nil
        case let .rows(messages, runs, turn):
            var ids: Set<String> = []
            if turn {
                let lastSent = rows.lastIndex { row in
                    if case .message(let target) = row.kind { return target.message.role == .user }
                    return false
                }
                for row in rows[(lastSent.map { $0 + 1 } ?? 0)...] { ids.insert(row.id) }
            }
            guard !messages.isEmpty || !runs.isEmpty else { return ids }
            var runKeys: [String: String?] = [:]
            for row in rows {
                guard case .message(let target) = row.kind else { continue }
                if messages.contains(target.message.id) { ids.insert(row.id) }
                guard !runs.isEmpty, let group = target.step?.group else { continue }
                let key = runKeys[group.id] ?? group.summaryKey
                runKeys[group.id] = key
                if let key, runs.contains(key) { ids.insert(row.id) }
            }
            return ids
        }
    }
}
