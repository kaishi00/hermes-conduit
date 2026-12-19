# Guest access, stage 3: everything a chat has (iPhone and iPad) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In the guest app, a guest sends pictures, files and voice messages, and sees the bot's pictures, files and cards in replies and in past chats. Each bot shows its real picture. The guest gets a notification when a reply, an approval or a question waits, and a tap opens that chat.

**Architecture:** Stage 2's `GuestSession` learns the new request kinds. Two small services sit beside it:
- `GuestUploads` cuts a picked file into `guest.upload` chunks, sends them, and resumes from `guest.attach`'s `missing`. Its state survives a relaunch.
- `GuestDownloads` fetches an offer with `guest.file` windows, checks the sha256 and keeps the file in the app's cache.

Messages gain `files`, `cards` and `missingPictures`. The chat draws them with the views the app already has: `PictureGrid`, `InlineAudioClipView`, `RichCardsView`. A card's follow-ups are sent through a `RichCardActionContext` whose `send` is the guest's send and whose `tap` is nil. The composer gets the + menu and the hold-to-record mic from the full app's pieces (`ComposerAttachments`, `VoiceMessageRecorder`).

Notifications: the device asks the relay for a pairing code and makes an e2e key. It sends `guest.push` and saves the key as an `E2EKeyRecord` under the gateway id the owner's reply names. A tapped push that carries `guest` opens the guest app at that chat.

**Tech Stack:** Swift 6 and SwiftUI, PhotosUI, UniformTypeIdentifiers, CryptoKit (SHA256), AVFoundation (the existing recorder and player), UserNotifications, XCTest.

**Spec:** Claude Doc "Guest access to shared bots", https://claude.ai/artifact/Dd6L8Hhb9eLtvv5okLNVAR (rev 35), stage 3 "Everything a chat has: pictures, files, voice messages, cards, notifications". Mockups: https://claude.ai/artifact/4dpXMwaJ781Wp1bQppcUr2 (Chat, Settings).

The wire protocol is the merged plugin: notifier `guest_protocol.py` (v3 bodies, `FEATURES = ("files", "push")`), `guest_files.py`, `guest_push.py`, `guest_handlers.py`. Its plan is `docs/superpowers/plans/2026-12-19-guest-access-stage-3-plugin.md` (section "Siblings: the app and desktop plans (outline)"). Also notifier#1790, under which `guest.push` answers `{push: true, gateway_id}`. Where this plan and the plugin code differ, the plugin code wins.

**Siblings:** the desktop's plan, `hermes-conduit-desktop/docs/superpowers/plans/2026-12-19-guest-access-stage-3-desktop.md`, mirrors this one. The plugin needs nothing more past notifier#1790. The relay and the mailbox need no change.

## Global Constraints

- No Hermes core, relay or mailbox change.
- Limits come from `guest_protocol.py`:
  - `CHUNK_BYTES = 98,304` raw bytes per upload chunk (base64 in `data`).
  - `MAX_FILE_BYTES = 16,777,216`, and at most `MAX_FILES_PER_SEND = 10` files on one send.
  - `FILE_WINDOW = 16` chunks per `guest.file` answer.
  - An upload id is `^\d{8}-[0-9a-f]{32}$` (UTC `yyyyMMdd`, a dash, then 32 random lowercase hex), chosen by the device.
  - An offer id is `^f\.[0-9a-f]{32}$`.
  - A file name has no `/`, `\`, control characters or bidi marks, and is 1 to 255 characters.
- Request bodies, exactly as the plugin parses them:
  - `guest.upload {req, upload, name, size, sha256, i, of, data}`, where `of = max(1, ceil(size / CHUNK_BYTES))`. A chunk that's taken gets no reply. A refused one gets its `v.{req}` refusal.
  - `guest.attach {req, upload}` answers `{stored: true, size, name}` or `{missing: [i…]}`.
  - `guest.file {req, file, from}` answers `v.{req}` with `{file, name, size, mime, sha256, of, from}`. The answer is followed by `guest.chunk {req, i, data}` envelopes with ids `c.{req}.{i}`, for `from ..< min(of, from + 16)`.
  - `guest.send` adds `files: [{upload, name}]` and `voice: {upload, name, words?}`. Text may be empty only when files or voice are present.
  - `guest.push {req, relay_url, code, installation_id, e2e: {kid, secret}}`. The kid is 32 lowercase hex and the secret is 32 bytes base64url without padding. It answers `{push: true, gateway_id}`.
- Refusal codes the app words (exact copy in the tasks):
  - `too_large`, `upload_budget`, `bad_upload`, `upload_incomplete`, `not_yours`, `gone`, `unavailable`, `relay_refused`.
  - Any other code gets "Something went wrong. Try again."
- A page message may carry three new fields:
  - `files: [{file, name, size, mime, kind}]`, where `kind` is `image audio video file`.
  - `cards: {cards?, layout?, next?, markdown?}`.
  - `missing_pictures: Int`.
  
  A `guest.done`'s last part may carry `files` and `cards`. A bot may carry `avatar: {file, revision}`.
- The welcome and the `guest.bots` reply carry `features`. The +, the mic and the Notifications row show only for an owner whose `features` holds `"files"` (the +, the mic) or `"push"` (Notifications). An owner on plugin 0.309 or older sends none, and the guest app stays as stage 2 for them.
- A downloaded file is kept only if its SHA-256 matches the offer's `sha256`. It lives in `Caches/GuestFiles/<owner inbox>/<offer id>/<name>`, and Leave or revoke deletes that owner's folder.
- Upload state lives in `Application Support/GuestUploads/<owner inbox>/<upload id>/` (the staged copy and a `state.json`), outside the Keychain. A send that finished, or one the guest removed, deletes its folder. Folders older than 24 hours are swept at launch, matching the plugin's `INCOMING_TTL_S`.
- A guest pairing's `E2EKeyRecord` has these fields:
  - `installationID` is this device's relay installation.
  - `gatewayID` is the reply's `gateway_id`.
  - `dashboardID` is the owner's `GuestAccess.pushDashboardID`, a UUID made once per owner and only ever used for this pairing.
  - `profile` is nil.
  
  The pairing code is minted with that same `dashboardID`. Leave, revoke and Notifications off remove that record and forget the pairing.
- Cards: `tap` is nil, so no card action calls the owner's routes. `next` follow-ups and button sends go through the guest's send, as plain messages.
- Never log tokens, keys, secrets, file names, paths or message text. Log codes, sizes and timings.
- Copy is gender-neutral. Every new string goes into `Localizable.xcstrings` in all 14 languages in the same task (`scripts/l10n.py import FILE --create`), and `check-l10n-coverage.py` passes after every task.
- Branch `claude/project-thread-g52zra` (restarted from main), one app PR at the end. No Co-Authored-By or AI attribution lines in commits.
- The map entry "Guest access" (`docs/FEATURE_MAP.md`) is updated in Task 9. Its stage 2 "text only" rulings are replaced with stage 3's, and it gets Code paths, the Desktop app line and a Checked line naming the PR.

## Review Focus

1. **The app is killed halfway through an upload, then the guest sends again after relaunch.** `GuestUploads` reads `state.json` and sends `guest.attach`. Only the chunks in `missing` go again, and the send runs only once every file answers `stored`. Test in Task 2: `testAResumedUploadSendsOnlyMissingChunks`.
2. **A downloaded file's bytes don't match its digest** (a chunk got lost and the owner's file changed under the offer, or a bug). Nothing is kept or shown. The row says "This file couldn't be opened." and a second tap fetches it again from 0. Test in Task 3: `testADigestMismatchKeepsNothing`.
3. **An offer answers `gone` or `not_yours`.** The row says "No longer available", and the tile never spins forever. A later page with a new offer id for the same name fetches the new one. Test in Task 3: `testGoneOfferSaysNoLongerAvailable`.
4. **A push arrives for an owner the guest has left, or who revoked them.** Leave and revoke removed the key, so the extension can't open it and shows the generic text. A tap whose `guest` names no stored access opens the guest home, never a dashboard sign-in or a crash. Test in Task 7: `testATapForAGoneOwnerOpensGuestHome`.
5. **An owner on an older plugin (no `features`).** There's no +, no mic and no Notifications row, and the composer is stage 2's. When the same device also has a 0.310 owner, that owner's chats get them. Test in Task 6: `testNoFeaturesKeepsTheTextComposer`.

---

### Task 1: Protocol v3 in Swift, checked against the plugin's vectors

**Files:**
- Modify: `Conduit/Services/Guests/GuestSession.swift` (bodies for upload, attach, file, push; send with files and voice), `Conduit/Services/Guests/GuestAccessStore.swift` (`GuestBot.avatar`, `GuestAccess.features`, `GuestAccess.pushDashboardID`, `GuestAccess.pushKid`), `Conduit/Services/Guests/GuestJoin.swift` (welcome `features` and avatars)
- Create: `Conduit/Services/Guests/GuestFilesProtocol.swift`
- Modify: `ConduitTests/Fixtures/guest_vectors.json` (copied from notifier main)
- Test: `ConduitTests/GuestAccessTests+Files.swift`

**Interfaces:**
- Produces:
  - `enum GuestFilesProtocol` with:
    - `chunkBytes = 98_304`, `maxFileBytes = 16_777_216`, `maxFilesPerSend = 10`, `fileWindow = 16`
    - `static func newUploadID(now: Date) -> String`
    - `static func chunkCount(size: Int) -> Int`
    - `static func isOfferID(_:) -> Bool`
    - `static func isFileName(_:) -> Bool`
  - `struct GuestFile: Codable, Equatable, Hashable, Sendable { let offer: String; let name: String; let size: Int; let mime: String; let kind: Kind }`, where `enum Kind: String { image, audio, video, file }`, plus `init?(json: GuestJSON)`.
  - `struct GuestCards: Equatable, Sendable { let raw: GuestJSON }`, with `var richCards: [RichCard]` (via `RichCard.cards(raw:)`) and `var next: [String]`.
  - `GuestBot` gains `avatar: GuestBot.Avatar?` (`{file, revision}`). It is decoded with `decodeIfPresent`, so stage 2 Keychain records still load.
  - `GuestAccess` gains `features: Set<String>` (default empty), `pushDashboardID: UUID?` and `pushKid: String?`. All three are `decodeIfPresent`.
  - `GuestSession` gains these, all over `request(_:_:)`:
    - `func uploadChunk(upload: String, name: String, size: Int, sha256: String, i: Int, of: Int, data: Data) async throws`. It sends one envelope and waits for nothing. A refusal arrives as a reply to its req and is surfaced by `attach`.
    - `func attach(upload: String) async throws -> GuestAttachState`, where `enum GuestAttachState: Equatable { case stored(size: Int, name: String); case missing([Int]) }`.
    - `func fileWindow(offer: String, from: Int) async throws -> (GuestFileHead, [Int: Data])`.
    - `func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String`, which returns `gateway_id`.
  - `send(chat:bot:text:files:voice:retryOf:)` takes `files: [GuestUploadRef]` and `voice: GuestVoiceRef?`. `struct GuestUploadRef: Codable, Equatable { let upload: String; let name: String }` and `struct GuestVoiceRef: Codable, Equatable { let upload: String; let name: String; let words: String? }`. These are kept on `GuestOpenTurn`, so a resent turn names the same uploads.

- [ ] **Step 1: Write the failing tests.**
  - `testUploadChunkMatchesTheVector`: builds the vector's upload envelope from its fixed inputs and compares the bytes.
  - `testAttachMatchesTheVector`.
  - `testFileRequestMatchesTheVectorAndItsChunksOpen`: two chunks join to the vector's bytes, and their sha256 matches the reply.
  - `testSendWithAFileAndAVoiceMessageMatchesTheVector`.
  - `testDoneLastPartCarriesFilesAndCards`: parses the vector and checks for 1 file, `kind == .image` and cards with one card.
  - `testPushRequestMatchesTheVector`.
  - `testUploadIDShape`: matches `^\d{8}-[0-9a-f]{32}$` for a fixed date in UTC.
  - `testChunkCount`: `chunkCount(98_304) == 1` and `chunkCount(98_305) == 2`. `chunkCount(0) == 1` (the plugin's `max(1, ceil(size / CHUNK_BYTES))`).
  - `testStageTwoRecordsStillDecode`: a stage 2 `GuestAccess` JSON without the new keys decodes with `features == []`.
- [ ] **Step 2:** Copy the fixture: `curl -sf https://raw.githubusercontent.com/kaishi00/hermes-conduit-notifier/main/tests/fixtures/guest_vectors.json -o ConduitTests/Fixtures/guest_vectors.json`. Run `GuestAccessTests` on the Mac over RC. Expected: the new tests FAIL to compile or fail.
- [ ] **Step 3:** Implement. `GuestJSON` keeps member order, so build each body in the plugin's key order. Read the order from the vector, not from memory. `features` comes from the welcome (`GuestJoin`) and from every `guest.bots` reply (`refreshBots`).
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: protocol v3 bodies for files, cards and notifications".

### Task 2: `GuestUploads`: picked files to the owner, resumable

**Files:**
- Create: `Conduit/Services/Guests/GuestUploads.swift`
- Test: `ConduitTests/GuestAccessTests+Uploads.swift`

**Interfaces:**
- Consumes: Task 1's `uploadChunk`, `attach` and `GuestFilesProtocol`.
- Produces:
  - `@MainActor final class GuestUploads: ObservableObject` with `init(owner: String, root: URL, session: GuestUploading)`. `protocol GuestUploading` holds `uploadChunk` and `attach`, so tests can fake the session.
  - `struct GuestUploadItem: Identifiable, Equatable { let id: String /* upload id */; let name: String; let size: Int; let kind: GuestFile.Kind; var state: State }`, where `enum State { case staged, sending(sent: Int, of: Int), stored, failed(code: String) }`.
  - `func stage(_ url: URL, name: String) throws -> GuestUploadItem` copies the file into `root/<owner>/<upload>/` and writes `state.json` (`{name, size, sha256, at}`). It throws `GuestUploadError.tooLarge` past 16 MB.
  - `func remove(_ id: String)`.
  - `func storeAll(_ ids: [String]) async -> Result<[GuestUploadRef], GuestUploadError>` sends every chunk of each file at most 4 in flight, then calls `attach`. On `missing` it sends those chunks again, up to 3 rounds. It returns refs only when all are `stored`.
  - `func sweep(now: Date)` deletes folders past 24 h.
  - `func finished(_ ids: [String])` deletes the folders of a send the owner accepted.

- [ ] **Step 1: Write the failing tests.**
  - `testStageCopiesAndHashes`: a 200,000-byte file gives `of == 3` and a sha256 that matches CryptoKit's.
  - `testStageRefusesPast16MB`.
  - `testStoreSendsEveryChunkThenAttaches`: the fake records chunk i 0, 1, 2 and one attach.
  - `testAResumedUploadSendsOnlyMissingChunks`: make a new `GuestUploads` over the same root (a relaunch). The fake's attach first answers `missing [1]`, then `stored`. Only chunk 1 is sent again.
  - `testARefusalFailsTheItemWithItsCode`: attach throws `GuestRequestError(code: "upload_budget")`, and the item is `.failed("upload_budget")`.
  - `testSweepDropsFoldersOlderThanADay`.
  - `testTenFilesIsTheMostOnASend`: an 11th `stage` for the same draft throws `.tooMany`.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement. A picture picked from Photos that isn't one of `jpg png webp gif heic` is transcoded to JPEG with the existing `AttachmentStaging.writeJPEG`, so the owner can send it to the model as a picture. HEIC goes as is, and the owner sends it as a file reference.
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: guests upload files to the owner, resuming after a relaunch".

### Task 3: `GuestDownloads`: offers to files on disk

**Files:**
- Create: `Conduit/Services/Guests/GuestDownloads.swift`
- Test: `ConduitTests/GuestAccessTests+Downloads.swift`

**Interfaces:**
- Consumes: Task 1's `fileWindow`.
- Produces:
  - `@MainActor final class GuestDownloads: ObservableObject` with `init(owner: String, root: URL, session: GuestFetching)`.
  - `enum Outcome: Equatable { case none, fetching(Double), ready(URL), unavailable, failed }`.
  - `@Published private(set) var outcomes: [String: Outcome]`, keyed by offer id.
  - `func fetch(_ file: GuestFile) async`. It does nothing when the file is ready or already fetching. Windows are fetched one after another from 0, the chunks are written to a `.part` file and checked against the head's sha256, then the file is renamed to its name.
  - `func url(for file: GuestFile) -> URL?` returns a cached file.
  - `func wipe()` deletes the owner's cache.

- [ ] **Step 1: Write the failing tests.**
  - `testThreeWindowsJoinAndCheck`: 40 chunks give three windows (16, 16, 8), and the file's bytes match.
  - `testADigestMismatchKeepsNothing`: no file and no `.part` remain, the outcome is `.failed`, and a second `fetch` starts again from 0.
  - `testGoneOfferSaysNoLongerAvailable`: `GuestRequestError(code: "gone")` gives `.unavailable`, and so does `not_yours`.
  - `testTwoFetchesOfOneOfferMakeOneRequestChain`.
  - `testAMissingChunkInAWindowAsksFromIt`: a window answers 0 to 15 without 7. The next request is `from 7`.
  - `testWipeRemovesTheOwnersFolder`.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement. `GuestSession.fileWindow` collects `guest.chunk` envelopes whose `req` matches, until it has every i in the window or 15 s pass. It returns what arrived, and the caller asks again from the first gap. A chunk for a req nobody waits on is dropped and acked.
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: guests fetch the files they're shown, checked against the owner's digest".

### Task 4: Messages carry files, cards and pictures, and a send carries files and a voice message

**Files:**
- Modify: `Conduit/Services/Guests/GuestSession.swift` (`GuestMessage` gains `files: [GuestFile]`, `cards: GuestCards?` and `missingPictures: Int`; the page parse; `send` with files), `Conduit/Services/Guests/GuestTranscript.swift` (`State.done` keeps `files` and `cards` from the last part), `Conduit/Views/Guests/GuestChatModel.swift` (`Reply.done(text:files:cards:)`; `send(text:files:voice:)` calls `storeAll`, then `session.send`, then `finished`)
- Test: `ConduitTests/GuestAccessTests+Transcript.swift`, `ConduitTests/GuestAccessTests+Session.swift`

**Interfaces:**
- Consumes: Tasks 1 to 3.
- Produces:
  - `GuestChatModel.send(text: String, uploads: [String], voice: (id: String, words: String?)?) async`. It refuses with no request when the text is empty and there are no uploads or voice.
  - A user message on the page matches this device's turn by text and also by its files' names, so a picture-only message isn't drawn twice.

- [ ] **Step 1: Write the failing tests.**
  - `testPageMessageWithFilesCardsAndMissingPictures`.
  - `testDoneFilesComeFromTheLastPartOnly`: 3 parts out of order, and only part 2 has `files`.
  - `testASendWaitsForEveryUploadToBeStored`: one item fails `upload_budget`, so no `guest.send` goes and the draft keeps its words and files.
  - `testAPictureOnlySendIsNotDrawnTwice`.
  - `testARetryNamesTheSameUploads`: the open turn's refs are resent unchanged.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement. The words for each refusal code are exact:
  - `too_large`: "This file is over 16 MB."
  - `upload_budget`: "You've sent a lot of files today. Try again tomorrow."
  - `bad_upload`: "A file didn't arrive whole. Try sending it again."
  - `upload_incomplete`: "A file is still on its way. Try again in a moment."
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: guest chats carry files, cards and voice messages".

### Task 5: Bot pictures

**Files:**
- Modify: `Conduit/Views/Guests/GuestJoinView.swift` (`GuestBotAvatar` draws the cached picture, else the starter face), `Conduit/Services/Guests/GuestApp.swift` (one `GuestDownloads` per owner, shared with the chats)
- Test: `ConduitTests/GuestAccessTests+Views.swift`

**Interfaces:**
- Consumes: Task 1's `GuestBot.avatar` and Task 3's `GuestDownloads`.
- Produces: `GuestApp.downloads(for owner: String) -> GuestDownloads`. A bot picture is kept at `Caches/GuestFiles/<owner>/avatars/<bot id>-<revision>`. A new revision replaces the old file, and an avatar's offer is fetched once per revision.

- [ ] **Step 1: Write the failing tests.** `testAvatarIsFetchedOncePerRevision`, `testANewRevisionReplacesTheOldPicture`, and `testNoAvatarKeepsTheStarterFace`.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement. Every place the starter face shows today (home, chat title, join card, Shared with you) goes through `GuestBotAvatar`.
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: bots show their own pictures to guests".

### Task 6: The chat and the composer

**Files:**
- Create: `Conduit/Views/Guests/GuestMessageMedia.swift`, which holds `GuestFilesView` (pictures in a `PictureGridLayout`, audio in `InlineAudioClipView`, other files as rows), `GuestCardsView` (`RichCardsView` with a `RichCardActionContext`) and `GuestMissingPicturesTile`
- Create: `Conduit/Views/Guests/GuestComposer.swift`. It holds the text field and Send/Stop moved out of `GuestChatView`, the + menu (Photos, Camera, File), the strip of staged items with a remove ✕ each, and the hold-to-record mic. The mic uses `VoiceMessageRecorder.shared`, and `Recording.transcript` goes as `words` when `transcriptIsComplete`.
- Modify: `Conduit/Views/Guests/GuestChatView.swift`
- Test: `ConduitTests/GuestAccessTests+Views.swift`

**Interfaces:**
- Consumes: Tasks 2 to 5.
- Produces: a picture tile, file row and voice bar per `GuestFile`, each driven by `GuestDownloads.outcomes[offer]`:
  - `.none` and `.fetching` show a placeholder with progress. Pictures and voice messages fetch on appear, and files fetch on tap.
  - `.ready` shows the picture or opens the file with `MediaPreviewPresenter`.
  - `.unavailable` shows "No longer available".
  - `.failed` shows "This file couldn't be opened." and a tap tries again.

- [ ] **Step 1: Write the failing tests.**
  - `testNoFeaturesKeepsTheTextComposer`: an owner without `"files"` has no + and no mic.
  - `testFilesFeatureShowsPlusAndMic`.
  - `testACardFollowUpSendsAsAMessage`: invoking the context's `send("Show me more")` calls the model's send with that text, and `tap` is nil.
  - `testMissingPicturesDrawsOnePlaceholderEach`.
  - `testSendIsOffWhileAnItemIsStillStaging`.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement. The copy is exact:
  - The + menu items: "Photos", "Camera", "File".
  - The mic's accessibility label: "Hold to record a voice message".
  - A missing picture's placeholder: "Picture not available".
  - A card's markdown-only fallback uses `MarkdownText`.
  
  Before adding them, check that `VoiceMessageRecorder.shared` isn't held by a full-app chat on the same screen. The guest app is its own root, so only one is live. Note this in the ledger.
- [ ] **Step 4:** Run `GuestAccessTests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: guests send and see pictures, files, voice messages and cards".

### Task 7: Notifications

**Files:**
- Modify: `Conduit/Services/PushNotificationService.swift`. Add `func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String)`, which wraps `requestPairingCode` and first runs `enable()` when the device has no registration. Add `func saveGuestKey(kid: String, secret: Data, gatewayID: String, dashboardID: UUID) -> Bool` and `func removeGuestKey(kid: String)`, both over the shared `E2EKeyStoring`.
- Create: `Conduit/Services/Guests/GuestNotifications.swift`. It holds `turnOn(owner:)`, `turnOff(owner:)` and `static func route(_ payload: [String: Any]) -> GuestRoute?`, where `struct GuestRoute { let owner: String; let bot: String?; let chat: String? }`.
- Modify: `Conduit/ConduitApp.swift` (`didReceive`: a payload whose routing has `guest` goes to `GuestApp.open(route)` before any dashboard handling, and skips `releaseLaunchDashboardChoice`), `Conduit/Services/Guests/GuestApp.swift` (`open(_:)`; Leave and revoke call `turnOff` and `GuestDownloads.wipe`), `Conduit/Views/Guests/GuestSettingsView.swift` (a Notifications toggle per owner with `"push"`)
- Test: `ConduitTests/GuestAccessTests+Notifications.swift`

**Interfaces:**
- Consumes: Task 1's `registerPush`, `GuestAccess.pushDashboardID` and `pushKid`.
- Produces: `turnOn` takes these steps:
  1. Make `pushDashboardID` if it's nil.
  2. Get a pairing code with that id.
  3. Make a kid and a secret with `NotificationE2E.newKid()` and `randomBytes(32)`.
  4. Send `guest.push`.
  5. Save the `E2EKeyRecord` with the reply's `gateway_id`.
  6. Store `pushKid`.
  
  Turning on again replaces the old key: the new one is saved before the old one is removed. `turnOff` removes the key and sets `pushKid` to nil. The owner forgets the pairing when the guest leaves or is revoked. With the switch off, a later push can't be opened.

- [ ] **Step 1: Write the failing tests.** Use a fake push service and a fake session.
  - `testTurnOnSavesTheKeyUnderTheOwnersGateway`: the record's `gatewayID == "gw-1"`, its `dashboardID == pushDashboardID`, and its `profile` is nil.
  - `testTurnOnTwiceReplacesTheKey`.
  - `testARelayRefusalSaysSo`: `relay_refused` gives "Notifications couldn't be turned on. Try again later.", and no key is saved.
  - `testRouteReadsGuestBotAndChat`: from `["guest": "inbox", "profile_name": "furina", "session_id": "c1", "type": "response.ready"]`.
  - `testATapForAGoneOwnerOpensGuestHome`.
  - `testLeaveRemovesTheKeyAndTheCache`.
- [ ] **Step 2:** Run `GuestAccessTests`. Expected: FAIL.
- [ ] **Step 3:** Implement.
  - The Settings row is "Notifications", captioned "Get a notification when {bot names} reply to you or need an answer." (the owner's bots joined by the app's list formatter).
  - The first turn-on asks iOS for permission the same way the full app does (`enable()`).
  - Check that the Notification Service extension opens a guest push with the generic sealed path and never tries room or read-chat handling on it. `NotificationService.swift` reads `session_id`: confirm with a test that a sealed `response.ready` with `guest` shows its title and body. Record what you found in the ledger.
- [ ] **Step 4:** Run `GuestAccessTests` plus `NotificationE2ETests`. Expected: PASS.
- [ ] **Step 5:** Commit "Guest access: guests get notifications for their replies and questions".

### Task 8: Strings

**Files:**
- Modify: `Conduit/Localizable.xcstrings` (via `scripts/l10n.py import FILE --create`)

- [ ] **Step 1:** Collect every new string from Tasks 4 to 7 and translate it into all 14 languages, gender-neutral.
- [ ] **Step 2:** Run `python3 scripts/check-l10n-coverage.py --repo-root .`. Expected: exit 0.
- [ ] **Step 3:** Commit "Guest access: stage 3 strings in every language".

(Do each task's strings with that task when you can. This task catches any left over.)

### Task 9: Map entry, docs, App Review note

**Files:**
- Modify: `docs/FEATURE_MAP.md` (Guest access: stage 3 lines, the replaced text-only rulings, Code paths for the new files, the Desktop app line naming the desktop PR, and Checked naming this PR), `README.md` (the guest bullet adds files, voice messages, cards and notifications), `docs/APP_REVIEW.md` (guests can now send pictures and files, and everything goes through the owner's plugin)

- [ ] **Step 1:** Write them.
- [ ] **Step 2:** Run the four Linux checks from CONTRIBUTING.md. Expected: all pass.
- [ ] **Step 3:** Commit "Guest access: map, README and App Review note for stage 3".

---

## Builder's calls made in this plan (change any)

- The + and the mic appear only for owners whose plugin says `files`, so an older owner's guests never meet a send that fails.
- Pictures and voice messages download as they scroll into view. Other files wait for a tap, so a 16 MB PDF costs nothing until it's wanted.
- A voice message sends the words the phone's own speech recognition made, when they're complete. Otherwise the owner transcribes it.
- Notifications are off until the guest turns them on in Settings. Stage 3 doesn't ask at join, so the join stays one step.
- One relay pairing per owner, not per bot: a guest of three of Eric's bots has one Notifications switch for Eric.
