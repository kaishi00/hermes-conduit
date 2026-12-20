# Guest access, stage 2: text guests (iPhone and iPad) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An owner shares a bot from Conduit and manages their guests (including the per-guest "Can run commands and schedule jobs" switch). A person with no Hermes taps Join as guest, scans the code, and chats with the shared bots by text: streamed replies, approvals and questions, Stop, and a reply that's never shown as finished until the owner's close (or a recovered one) says it is.

**Architecture:** Two halves that share nothing but the plugin. **Owner:** a `GuestsClient` over the plugin's `/guests` routes, like `RoomLinksClient` over `/rooms`, drives the Share sheet, the Guests screen and guest names on Shared chats. **Guest:** the app talks to the rooms mailbox directly, with no Hermes connection. `RoomEnvelope` (a Swift port of the plugin's `room_envelope.py`) seals and opens envelopes. `GuestMailbox` makes the signed mailbox calls (`ComputerSignIn`'s signer, moved to a shared file). `GuestSession`, one per owner, reads the guest's inbox, matches answers to requests, and feeds turn envelopes to `GuestTranscript`, a pure value type that places batches by `n` and decides when to Recover or Reconnect. Each owner's identity and cursor live in the Keychain. `RootView` shows the guest app when the device has guest access and no dashboard.

**Tech Stack:** Swift 6 and SwiftUI, CryptoKit (Curve25519 KeyAgreement and Signing, ChaChaPoly, HKDF, SHA256), URLSession, Keychain (`KeychainHelper`), XCTest. Plugin side: Python 3.11 (Task 1 only).

**Spec:** Claude Doc "Guest access to shared bots", https://claude.ai/artifact/Dd6L8Hhb9eLtvv5okLNVAR (Eric approved 2026-12-18, rev 30), stage 2 "Text guests". Mockups: https://claude.ai/artifact/4dpXMwaJ781Wp1bQppcUr2 (Share, Welcome, Join, Home, Chat, Settings). The wire protocol is the merged plugin: notifier `guest_protocol.py`, `guest_handlers.py`, `guest_lane.py`, `room_envelope.py`, `room_mailbox.py`, `dashboard/api/guests.py`, and its plan `docs/superpowers/plans/2026-12-18-guest-access-stage-2-plugin.md` (section "Siblings: the app and desktop plans (outline)"). The plugin code wins wherever this plan and it differ. Commands switch: Eric 2026-12-19 (notifier#1759), recorded in the map entry.

**Siblings:** the desktop's own plan, `hermes-conduit-desktop/docs/superpowers/plans/2026-12-19-guest-access-stage-2-desktop.md`, builds the same two sides. Both use Task 1's vectors. Stage 2 ships on the app, the desktop and the plugin together.

## Global Constraints

- No Hermes core change. The plugin gets only Task 1's capability and vectors.
- Stage 2 is text only. Pictures, files, voice messages, cards and notifications are stage 3. Calls are stage 4. Reminders are stage 5. The guest composer in stage 2 is the text field and Send, which becomes Stop while a reply runs. There's no +, no mic, no model picker, effort, context ring, plan limits or command list.
- The guest app shows only what the guest's bots and chats need: home, chat, settings (Appearance, Shared with you, Leave, Join another invite). No Pulse, Tasks, Kanban, workstreams, Bot Chat, profiles, models, providers, plugin or dashboards.
- Every envelope is `room_envelope` v1, byte for byte: X25519 to the recipient's seal key with a fresh ephemeral key, ChaCha20-Poly1305 with a 12-byte nonce (`sealing.seal`), and an Ed25519 signature over the header lines. LABEL is `conduit-rooms-envelope-v1`. One envelope is at most 262,144 bytes. Header fields are exactly `v, link, from, to, id, kind, at, epk, nonce, ct, sig`. An inbox id is base64url (no padding) of SHA-256 of the signing key, 43 characters.
- Mailbox owner calls are signed `Mailbox-Ed25519 ts=…,nonce=…,sig=…` over `mailbox-v1\nMETHOD\nhost\npath?query\nts\nnonce\nb64url(sha256(body))`. A send uses `Authorization: Bearer <token>` and `Idempotency-Key: <envelope id>`. A long poll waits at most 25 s.
- Protocol limits come from `guest_protocol.py`: turn and request ids `^[A-Za-z0-9_-]{8,64}$`, chat ids `^[A-Za-z0-9_.:-]{1,128}$`, text at most 32,000 characters, an answer at most 2,000. A message starting with `/` is refused by the owner with `slash_refused`. The app says so instead of sending.
- The invite URL is `conduit://guest#` + base64url(JSON) with `v:1, owner, mailbox, inbox, sign, seal, invite, token, secret, exp, bots[{id,name}]`. It's good for one join within 24 hours.
- Owner routes: `/api/plugins/conduit_push/guests` (`POST /guests/invites`, `GET /guests`, `GET /guests/chat-authors?ids=`, `PATCH /guests/{id}`, `DELETE /guests/{id}/allowed`, `DELETE /guests/{id}`, `DELETE /guests/{id}/devices/{device_id}`). The app shows guest features only when the plugin lists the `guests` capability (Task 1).
- "Can run commands and schedule jobs" is off by default for every guest. Its caption (exact): "Lets Mei's turns use the terminal, run code, schedule jobs and control the desktop, and reach the Hermes folder. Off keeps those out; the bot tells Mei why." (the guest's name substituted).
- Copy from the mockups and the design is exact where this plan quotes it. Every new string goes into `Localizable.xcstrings` in all 14 languages in the same task (`scripts/l10n.py import FILE --create`). `check-l10n-coverage.py` passes after every task.
- Bots show their starter faces: the plugin sends no avatars yet (`guest_handlers.bot_list`: "No pictures yet"). Configured avatars come with stage 3's file transfer.
- Never log tokens, keys, secrets or message text. Log codes, sizes and timings.
- Each owner's guest record (keys, inbox, tokens, cursor, bots) is one Keychain item, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced to iCloud.
- Branch `claude/project-thread-g52zra` (restarted from main), one app PR at the end. Task 1 is its own notifier PR and merges first. No Co-Authored-By or AI attribution lines in commits.
- The map entry "Guest access" (`docs/FEATURE_MAP.md`) is updated in Task 12 with Code paths, rulings, the Desktop app line and a Checked line naming the PR.

## Review Focus

1. **The app is killed or backgrounded mid-reply.** On return, `GuestSession` reads on from its saved cursor and `GuestTranscript` is rebuilt from the persisted open turns. A running turn with nothing new for 20 s gets a `guest.sync` (after = the last contiguous n), never a resend of the message. Test in Task 5 (`testRelaunchSyncsAnOpenTurnInsteadOfResending`).
2. **The same envelope is delivered twice, or an ack fails and the inbox is read again.** The transcript drops an n it already placed. A request is resent with the same `req`, and only the first answer counts. Test in Task 6 (`testADuplicateBatchIsPlacedOnce`) and Task 5 (`testAResentRequestKeepsItsReqAndTakesOneAnswer`).
3. **The guest is revoked while the app is closed.** The next read meets `guest.revoked`, or a send refused 401/403 for the guest's own sender. That owner's Keychain record and chats are wiped and the app shows "Eric stopped sharing Furina". Another owner's access on the same device stays. Test in Task 5 (`testRevokedWipesOnlyThatOwner`).
4. **A long reply's done parts arrive out of order or only some of them.** The reply stays "arriving" until every part 0..<parts is placed. Then the joined text replaces the streamed text even when they differ. Test in Task 6 (`testDonePartsOutOfOrderReplaceStreamedText`).
5. **An owner's switch or Revoke fails.** A failed `PATCH commands` puts the switch back and says why. Revoke answered `run_still_going` says the guest's reply is still stopping and offers Try again. Test in Task 11 (`testCommandsSwitchRevertsWhenThePatchFails`, `testRevokeRunStillGoingShowsTryAgain`).

---

### Task 1: Plugin: the `guests` capability and cross-language vectors (notifier PR)

**Files:**
- Modify: notifier `dashboard/api/capabilities.py` (add `"guests"`)
- Create: notifier `scripts/guest_vectors.py`, `tests/fixtures/guest_vectors.json`
- Test: notifier `tests/test_guest_vectors.py`, the capabilities test that lists them

**Interfaces:**
- Produces: `tests/fixtures/guest_vectors.json`, the file both apps copy into their tests:
  - `identities`: two fixed key sets (`owner`, `guest`), each with `sign_private`, `sign_public`, `seal_private`, `seal_public` and `inbox`, all b64u.
  - `envelopes`: for each kind in `KINDS_FROM_GUEST` and each owner-to-guest kind, a sealed envelope with its fixed inputs (`ephemeral_private`, `nonce`, `at`, `link`, `id`, `kind`, `body`) and the exact bytes `room_envelope.seal` makes from them. Plus one `open_only` case per refusal: `bad_signature`, `bad_seal`, `not_for_me`, `wrong_sender`, `malformed`.
  - `mailbox_auth`: `{method, host, target, ts, nonce, body_b64u, signed_string, authorization}` for a fetch with `wait`, an ack and a put sender.
  - `done_parts`: `{text, usage, first_n, parts}` for an empty text, a 300,000-character ASCII text and a text of 4-byte emoji and `\n`s across a part boundary.
  - `invites`: a URL from `guest_handlers.invite_link`'s payload and its decoded fields.
- `python3 scripts/guest_vectors.py write` regenerates the file. `check` exits 1 when it's stale.

- [ ] **Step 1: Write the failing tests** `test_guest_vectors_are_current` (runs `check`), `test_every_vector_envelope_opens` (each envelope opens with `room_envelope.open_envelope` and its recipient's identity), and `test_guests_is_a_capability`.
- [ ] **Step 2: Run them to see them fail.** `python -m pytest --rootdir=tests tests/test_guest_vectors.py -q` fails: no script, no fixture.
- [ ] **Step 3: Write `scripts/guest_vectors.py`.** Fix the ephemeral key and nonce by passing them in through a test seam on `room_envelope.seal`: add keyword-only `_ephemeral: Optional[bytes] = None, _nonce: Optional[bytes] = None`, both for vectors only and documented so. Add `"guests"` to the capabilities list.
- [ ] **Step 4: Run** the new tests and `tests/test_room_envelope.py`. All pass.
- [ ] **Step 5: Commit and open the PR** (Siblings: Guest access, app and desktop consume the vectors; Desktop: Done in the desktop plan's PR). Tests only plus a capability, so no `changes/` note.

### Task 2: `RoomEnvelope` and the shared mailbox signer

**Files:**
- Create: `Conduit/Services/Guests/RoomEnvelope.swift`, `Conduit/Services/MailboxRequestSigner.swift`, `ConduitTests/Fixtures/guest_vectors.json` (copied from Task 1, with its notifier commit in `ConduitTests/Fixtures/README.md`)
- Modify: `Conduit/Services/ComputerSignIn.swift` (uses `MailboxRequestSigner`; behavior unchanged)
- Test: `ConduitTests/RoomEnvelopeTests.swift`, `ConduitTests/MailboxRequestSignerTests.swift`, the computer sign-in tests (`ConduitTests/ConnectionSetupSettingsTests+ComputerSignIn.swift`) stay green

**Interfaces:**
- Produces:
  - `struct GuestKeys: Codable, Equatable { signPrivate, signPublic, sealPrivate, sealPublic: Data; var inbox: String; static func generate() -> GuestKeys }`
  - `enum RoomEnvelope { static let maxBytes = 262_144; static func seal(_ body: [String: Any], kind: String, id: String, link: String, from: GuestKeys, toSign: Data, toSeal: Data, at: Int, ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil, nonce: ChaChaPoly.Nonce? = nil) throws -> Data; static func open(_ data: Data, as keys: GuestKeys, senderSign: Data?, now: Int?) throws -> Opened }`
  - `struct Opened { let link, from, to, id, kind: String; let at: Int; let body: [String: Any] }`, `enum EnvelopeError: Error, Equatable { case malformed, tooLarge, notForMe, wrongSender, badSignature, badSeal, stale }`
  - `enum MailboxRequestSigner { static func authorization(keys signing: Curve25519.Signing.PrivateKey, method: String, host: String, target: String, body: Data, ts: Int, nonce: String) -> String }`
- The body is encoded as Python's `json.dumps(body, separators=(",", ":"), ensure_ascii=False)` does it: keys in insertion order, no spaces. Write a small encoder for `[String: Any]` built from the protocol's types (String, Int, Bool, nil, arrays and objects) with an ordered key list, since `JSONSerialization` doesn't keep order. The body is inside the ciphertext, so order only matters for the vectors' byte checks. The header JSON is written in the fixed field order above.

- [ ] **Step 1: Write the failing tests:** `testSealMatchesEveryVector` (fixed ephemeral and nonce give the vector's bytes except `sig`; CryptoKit signatures are randomized, so `sig` is checked by verifying it), `testOpenReadsEveryVector`, `testOpenRefusalsMatchTheirCodes` (each `open_only` case gives its `EnvelopeError`), `testInboxIsSha256OfSignKey`, `testSignerMatchesEveryMailboxAuthVector`, `testTooLargeIsRefusedBeforeSealing`.
- [ ] **Step 2: Run** `xcodebuild test -only-testing:ConduitTests/RoomEnvelopeTests -only-testing:ConduitTests/MailboxRequestSignerTests` (through `scripts/plan-tests.py` as CI does). They fail: types not defined.
- [ ] **Step 3: Implement** both files and move `ComputerSignIn`'s signing (its `authorization`/`signedMessage`, l.103-108) onto `MailboxRequestSigner`. The body key is HKDF-SHA256 exactly as `room_envelope._body_key` (salt sha256(LABEL), info LABEL + "\nbody\n" + epk + recipient seal key, 32 bytes).
- [ ] **Step 4: Run** them and the computer sign-in tests (`ConnectionSetupSettingsTests+ComputerSignIn.swift`). All pass. Add the new classes to `scripts/test-timings.json` and run `python3 scripts/plan-tests.py validate --repo-root . --baseline scripts/test-timings.json`.
- [ ] **Step 5: Commit.**

### Task 3: `GuestMailbox`, `GuestInvite` and the Keychain record

**Files:**
- Create: `Conduit/Services/Guests/GuestMailbox.swift`, `Conduit/Services/Guests/GuestInvite.swift`, `Conduit/Services/Guests/GuestAccessStore.swift`
- Test: `ConduitTests/GuestMailboxTests.swift` (URLProtocol stub), `ConduitTests/GuestInviteTests.swift`, `ConduitTests/GuestAccessStoreTests.swift`

**Interfaces:**
- Consumes: `RoomEnvelope`, `GuestKeys`, `MailboxRequestSigner` (Task 2).
- Produces:
  - `struct GuestMailbox { init(url: URL, keys: GuestKeys, session: URLSession = .shared, clock: @escaping () -> Int); func register() async throws; func putSender(_ sender: String, token: String) async throws; func fetch(after: Int, limit: Int = 50, wait: Int) async throws -> (envelopes: [Delivered], next: Int); func ack(through: Int) async throws -> Int; static func send(url: URL, inbox: String, token: String, data: Data, idempotencyKey: String, session: URLSession) async throws }`. `Delivered { seq: Int; sender: String; data: Data }`. `MailboxError { code: String; status: Int? }` with the plugin's codes (`unauthorized`, `not_found`, `rate_limited`, `clock_off`, `bad_answer`, `unreachable`).
  - A fetch with `wait` uses a request timeout of `wait + 30` s. A 401 whose `Date` header is more than 300 s from the device clock is `clock_off`. Statuses 429, 502, 503, 504 and 507 (and no status) are retryable; any other is not.
  - `struct GuestInvite: Equatable { owner, mailbox, inbox, sign, seal, invite, token, secret: String; exp: Int; bots: [GuestBot]; static func parse(_ text: String) -> GuestInvite?; var isExpired: Bool }`. `parse` finds `conduit://guest#…` inside pasted text, as `RoomLinkURL.find` does, and accepts only `v == 1`.
  - `struct GuestAccess: Codable, Identifiable { id: String /* owner inbox */; ownerName: String; mailbox: URL; ownerSign, ownerSeal: Data; keys: GuestKeys; deviceID: String; laneToken: String; sendToken: String?; guestID: String?; guestName: String?; bots: [GuestBot]; cursor: Int; openTurns: [GuestOpenTurn] }`
  - `final class GuestAccessStore: ObservableObject { @Published private(set) var all: [GuestAccess]; func save(_ access: GuestAccess); func remove(ownerInbox: String); func wipeAll() }`. One Keychain item per owner (service `conduit.guestAccess`, account = owner inbox).

- [ ] **Step 1: Write the failing tests:** `testFetchSignsAndSendsWait`, `testSendUsesBearerAndIdempotencyKey`, `testClockOffFromDateHeader`, `testRetryableStatuses` (429/502/503/504/507 retryable; 400/403/500 not), `testInviteParsesFromPastedText`, `testInviteRefusesOtherVersionsAndBadFields`, `testInviteParsesTheVectorURL`, `testStoreKeepsEachOwnerApart`, `testStoreItemIsThisDeviceOnly`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement** the three files.
- [ ] **Step 4: Run them.** They pass.
- [ ] **Step 5: Commit.**

### Task 4: Joining

**Files:**
- Create: `Conduit/Services/Guests/GuestJoin.swift`
- Test: `ConduitTests/GuestJoinTests.swift` (a fake mailbox that plays the owner, built from Task 1's identities)

**Interfaces:**
- Consumes: Tasks 2 and 3.
- Produces: `enum GuestJoin { static func join(_ invite: GuestInvite, deviceName: String, store: GuestAccessStore, mailbox: GuestMailboxing) async throws -> GuestAccess }`. `GuestMailboxing` is the protocol `GuestMailbox` adopts, so the tests can fake it. `GuestJoinError: Error, Equatable { case expired, used, unknown, alreadyJoined, unavailable, unreachable, timedOut }`.
- Steps, in order. One new key set per owner. The device id is 16 random bytes in b64u. The guest's own mailbox is the invite's `mailbox`. `register()`, then `putSender("lane", token: laneToken)`, with a fresh 32-byte b64u lane token. The record is saved before the join is sent, so a relaunch can finish it. The join envelope is kind `guest.join`, link = device id, body `{req, invite, secret, inbox, sign, seal, token: laneToken, mailbox, device: {name}}`, sent to the owner's inbox with the invite's `token` as Bearer and a fresh envelope id (16 random bytes, b64u), the same on its resend. Then the guest long-polls its own inbox up to 60 s. A `guest.welcome` whose `req` matches saves `guestID`, `guestName`, `sendToken` (the welcome's `token`) and the bots. A `guest.reply` with `ok: false` maps its code (`invite_expired` → `.expired`, `invite_used` → `.used`, `invite_unknown` → `.unknown`, `already_joined` → `.alreadyJoined`, `unavailable` → `.unavailable`) and removes the record. The same join (same req, same keys) is resent once after 20 s with no answer.

- [ ] **Step 1: Write the failing tests:** `testJoinRegistersPutsLaneSenderAndSendsJoin`, `testWelcomeSavesTheGuest`, `testRefusalCodesMapAndRemoveTheRecord`, `testAnExpiredInviteIsRefusedBeforeAnyCall`, `testNoAnswerResendsTheSameJoinOnceThenTimesOut`, `testARelaunchFinishesASavedJoin`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement** `GuestJoin`.
- [ ] **Step 4: Run them.** They pass.
- [ ] **Step 5: Commit.**

### Task 5: `GuestSession`: reading, requests, revoke

**Files:**
- Create: `Conduit/Services/Guests/GuestSession.swift`, `Conduit/Services/Guests/GuestModels.swift`
- Test: `ConduitTests/GuestSessionTests.swift`

**Interfaces:**
- Consumes: Tasks 2-4.
- Produces:
  - Models: `GuestBot { id, name }`, `GuestChatRow { id, title, updatedAt, startedBy: StartedBy /* .owner or .guest(id, name) */, mine: Bool }`, `GuestMessage { role, text, author: (id, name)?, truncated: Bool }`, `GuestPage { messages: [GuestMessage]; more: Bool }`, `GuestOpenTurn: Codable { turn, chat, bot: String; lastPlaced: Int; sentAt: Date; retryOf: String? }`.
  - `@MainActor final class GuestSession: ObservableObject { init(access: GuestAccess, store: GuestAccessStore, mailbox: GuestMailboxing, clock: …); func start(); func stop(); func bots() async throws -> [GuestBot]; func chats(bot: String) async throws -> [GuestChatRow]; func page(chat: String, before: Int?) async throws -> GuestPage; func send(chat: String /* "new" */, bot: String?, text: String, retryOf: String?) async throws -> String /* turn id */; func stopTurn(_ turn: String) async throws; func answer(turn: String, prompt: String, choice: String) async throws; func sync(turn: String, after: Int) async throws; func leave() async; @Published private(set) var transcripts: [String /* turn */: GuestTranscript]; @Published private(set) var revoked: Bool }`.
- Requests go to the owner's inbox under sender = device id with `sendToken`, envelope id = the request's `req` (`guest_protocol.reply_id` is `r.<req>` for the answer). A request waits 15 s for its `guest.reply`, then is resent once with the same `req` and envelope id, then throws `.unreachable`. A reply with `ok: false` throws `GuestRequestError(code:)` carrying the plugin's code: `not_yours`, `unavailable`, `busy`, `cap_reached`, `slash_refused`, `too_large`, `already_retried`, `prompt_closed`, `bad_choice`, `not_ended`, `storage_unavailable`, `run_still_going`.
- The reader long-polls with `wait: 25` while the app is active. It opens each envelope with the owner's sign key, hands `guest.stream`/`done`/`failed`/`prompt` to that turn's `GuestTranscript` and `guest.reply` to its waiting request. Then it acks through the last seq it handled and saves `cursor` and `openTurns`. An envelope that doesn't open is acked and dropped, and its code logged. On `guest.revoked`, or a 401/403 sending as the device's sender, it sets `revoked`, removes that owner's record, and stops.
- `leave()` sends `guest.leave`, waits up to 5 s for its reply, then removes the record whatever came back.
- On `start()` each persisted open turn gets a `GuestTranscript` back, with its placed n. One with nothing arriving for 20 s gets `sync(turn, after: lastContiguousN)`.

- [ ] **Step 1: Write the failing tests:** `testRequestsMatchAnswersByReq`, `testAResentRequestKeepsItsReqAndTakesOneAnswer`, `testRefusalCodesSurface`, `testReaderAcksAfterHandlingAndSavesCursor`, `testAnEnvelopeThatDoesNotOpenIsAckedAndDropped`, `testRevokedWipesOnlyThatOwner`, `testRelaunchSyncsAnOpenTurnInsteadOfResending`, `testLeaveRemovesTheRecordEvenWithNoAnswer`, `testSlashTextIsRefusedLocally` (`send` throws `slash_refused` without a mailbox call).
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement** both files.
- [ ] **Step 4: Run them.** They pass.
- [ ] **Step 5: Commit.**

### Task 6: `GuestTranscript`: placing a reply

**Files:**
- Create: `Conduit/Services/Guests/GuestTranscript.swift`
- Test: `ConduitTests/GuestTranscriptTests.swift`

**Interfaces:**
- Produces: `struct GuestTranscript: Equatable { let turn: String; mutating func place(kind: String, body: [String: Any]) ; var text: String /* streamed text so far, or the done text */; var tools: [(name: String, state: String)]; var prompts: [GuestPrompt]; var state: State; var lastContiguousN: Int; func needsSync(now: Date, lastHeard: Date) -> Bool }`. `enum State: Equatable { case arriving, checking, done(usage: [String: Any]?), failed(code: String, tools: [LostTool]?), lost(tools: [LostTool]) }`. `GuestPrompt { id, kind /* approval or question */, text: String; choices: [String]; answered: String? }`. `LostTool { name, state /* done, failed, unknown */ }`.
- Rules (from the design's "No reply is ever silently incomplete"):
  - Batches are placed by `n`. A gap is held open: text after a gap is kept but not shown until the gap fills, and the gap means `needsSync`.
  - An n already placed is dropped.
  - Done parts (`part`, `parts`) are held until all of `0..<parts` are in. Then their texts are joined in part order and replace the streamed text. State becomes `.done`.
  - A done (or failed) whose n is ahead of what arrived means `needsSync`, but the close still wins: the done text is the whole reply.
  - `failed` with code `lost` becomes `.lost(tools)`. Any other code becomes `.failed(code, tools)`. `tools` may come with any code.
  - `needsSync` is true while `.arriving` or `.checking` and either a gap is open, a close is ahead, or nothing was heard for 20 s. The session moves `.arriving` to `.checking` on its second sync with no answer.
- The same cases, by name, are the desktop's `guestTranscript.test.ts`.

- [ ] **Step 1: Write the failing tests:** `testBatchesPlaceInOrderOfN`, `testAGapHoldsLaterTextAndAsksForSync`, `testADuplicateBatchIsPlacedOnce`, `testDonePartsOutOfOrderReplaceStreamedText` (the 300,000-character vector), `testADoneAheadOfArrivedAsksForSyncButShowsTheDoneText`, `testLostListsToolsInThreeStates`, `testFailedWithToolsOnAnyCode`, `testSilenceFor20sAsksForSync`, `testPromptIsHeldUntilAnswered`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement** `GuestTranscript`.
- [ ] **Step 4: Run them.** They pass.
- [ ] **Step 5: Commit.**

### Task 7: First screen, Join, and the guest app's root

**Files:**
- Create: `Conduit/Views/Guests/GuestJoinView.swift`, `Conduit/Views/Guests/GuestRootView.swift`
- Modify: `Conduit/Views/Login/LoginScreens.swift` (Join as guest under Connect to my Hermes, LoginAddressStep l.30), `Conduit/Views/Login/DashboardCodeScanner.swift` (`CodeScanPurpose.guestInvite`), `Conduit/Views/RootView.swift` (l.51 routing), `Conduit/Localizable.xcstrings`
- Test: `ConduitTests/GuestRootRoutingTests.swift`, `ConduitTests/GuestJoinViewModelTests.swift`

**Interfaces:**
- Consumes: `GuestInvite`, `GuestJoin`, `GuestAccessStore`.
- Produces: `GuestRootView(store:)` (the guest app), `GuestJoinModel` (invite → card → join), `RootView` choosing: a dashboard → the full app as today; no dashboard and `store.all` not empty → `GuestRootView`; neither → login.
- Copy (Welcome and Join mockups):
  - First screen: "Join as guest", with the caption "Someone shared a bot with you? Scan the code on their screen. You don't need a Hermes of your own."
  - Join: title "Join as guest", "Scan the invite code", and a Paste invite button beside the scanner (`PasteButton`, as `PeopleSettingsViews.swift` l.314). Then the card: "Eric is sharing 2 bots with you" (one bot: "Eric is sharing Furina with you"), "as Mei", the bots' faces and names, and the button "Join".
  - Join card note: "These bots run on Eric's computer, so Eric can read anything you send them, even in a private chat." The invite doesn't say Shared or Private, so the mockup's Shared line is left out. The welcome doesn't say it either, and the plugin can say it in stage 3.
  - Errors: expired "This invite has expired. Ask Eric for a new one."; used "This invite was already used. Ask Eric for a new one."; unknown "This invite isn't valid anymore. Ask Eric for a new one."; already joined "This device already joined. Open Settings to see who's sharing with you."; unavailable or unreachable "Couldn't reach Eric's Hermes. Check your connection and try again."
- The device name sent is `UIDevice.current.name`.

- [ ] **Step 1: Write the failing tests:** `testRootShowsGuestAppWithAccessAndNoDashboard`, `testRootPrefersTheFullAppWithADashboard`, `testJoinModelShowsOneOrManyBotsCopy`, `testJoinErrorsMapToCopy`, `testScannerAcceptsOnlyGuestInvitesForThatPurpose`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement**, and add the strings in 14 languages.
- [ ] **Step 4: Run them** and `check-l10n-coverage.py`. Both pass.
- [ ] **Step 5: Commit.**

### Task 8: Guest home and chat

**Files:**
- Create: `Conduit/Views/Guests/GuestHomeView.swift`, `Conduit/Views/Guests/GuestChatView.swift`, `Conduit/Views/Guests/GuestChatModel.swift`
- Modify: `Localizable.xcstrings`
- Test: `ConduitTests/GuestChatModelTests.swift`

**Interfaces:**
- Consumes: `GuestSession`, `GuestTranscript`.
- Produces: `GuestChatModel(session:, bot:, chat:)` with `messages`, `send(_:)`, `stop()`, `answer(prompt:choice:)`, `retry()`, `checkAgain()`, and a `reply: ReplyView` state per open turn.
- Home (Home mockup): "Shared by Eric" header with a gear (opens Task 9's settings), "Your bots" faces row, "Chats with Furina" for the chosen bot with each row's title, last line and time, and "Eric started this" / "You started this" / "Mei started this" from `startedBy`/`mine`. The "Shared with Eric" tag shows on chats Eric can also see (Shared guests). A "New chat" button. More than one owner: one section per owner, each with its "Shared by <owner>" header. The mockup's Reminders row is stage 5 and is left out.
- Chat (Chat mockup): header with the bot's face, name and "Shared with Eric" on Shared chats. Messages are rendered with the app's Markdown text view as in `GroupChatView`, user messages labeled "Eric · yesterday" / "You · 2m" from `author`. A `truncated` message ends with "(shortened: open on Eric's computer for the rest)". The composer is the text field and Send (Stop while a turn of this device's runs). Approval card: "APPROVAL NEEDED", the prompt's text, "You started this, so it's yours to approve.", and the buttons "Allow once", "Always allow" (only when the prompt's choices include `always`) and "Deny". A question shows its text and choices as buttons, or a text field when it has none.
- Reply states: arriving with no text for 4 s shows "Furina is taking a moment…". `.checking` shows "Checking on this reply…" and, after the second sync fails, a "Check again" button. `.failed`/`.lost` with no tools shows "This reply didn't finish." and "Retry". With tools, it lists them: done "Furina <tool>.", failed "Furina tried <tool>, and it didn't work.", unknown "Furina started <tool>. We don't know if it went through." Retry first asks "Try again anyway?" naming them. Retry sends a new turn with `retryOf`. `already_retried` shows "This reply was already retried."
- Refusals: `cap_reached` "You've reached today's limit for Furina. Try again tomorrow."; `busy` "Furina is still answering. Wait for that reply, then send again."; `not_yours` closes the chat and refreshes the list; `slash_refused` "Commands aren't available to guests."
- A Shared chat refreshes its page when it opens and every 30 s while it's open (others post there too).

- [ ] **Step 1: Write the failing tests:** `testTakingAMomentAfter4s`, `testCheckingThenCheckAgain`, `testRetryAsksFirstWhenToolsRanAndSendsRetryOf`, `testAlwaysAllowOnlyWhenOffered`, `testRefusalCopy`, `testSharedChatRefreshesEvery30s`, `testStartedByLabels`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement**, and add the strings in 14 languages.
- [ ] **Step 4: Run them** and `check-l10n-coverage.py`. Both pass.
- [ ] **Step 5: Commit.**

### Task 9: Guest settings, Leave, revoked, and "Shared with you" in the full app

**Files:**
- Create: `Conduit/Views/Guests/GuestSettingsView.swift`, `Conduit/Views/Guests/GuestRevokedView.swift`
- Modify: `Conduit/Views/PeopleSettingsViews.swift` (a "Shared with you" row in Multiplayer when `GuestAccessStore.all` isn't empty, opening `GuestRootView` for those owners), `Localizable.xcstrings`
- Test: `ConduitTests/GuestSettingsModelTests.swift`

**Interfaces:**
- Consumes: `GuestSession.leave()`, `revoked`, `GuestAccessStore`.
- Copy (Settings mockup, stage 2 rows only): "Settings", "Appearance" (the app's existing appearance choice), "Shared with you" with one row per owner ("Eric", "Furina, Zhongli · Shared"; Private guests read "· Private" once the mode is known, otherwise no suffix), "Leave Eric's bots" with the caption "Leaving signs you out of his bots on this device; your chats stay with Eric.", "Join another invite", and "Have your own Hermes? You can connect it too." (opens the login flow). The Notifications and Voice rows are stage 3 and 4.
- Leave asks "Leave Eric's bots?" with "Leave" (destructive) and "Cancel".
- Revoked: "Eric stopped sharing Furina" (several bots: "Eric stopped sharing his bots with you"), with "OK". With no owners left it returns to the first screen.

- [ ] **Step 1: Write the failing tests:** `testLeaveRemovesOwnerAndReturnsToFirstScreenWhenLast`, `testRevokedCopyForOneAndManyBots`, `testSharedWithYouRowOnlyWithAccess`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement**, and add the strings in 14 languages.
- [ ] **Step 4: Run them** and `check-l10n-coverage.py`. Both pass.
- [ ] **Step 5: Commit.**

### Task 10: Owner: Share with a guest

**Files:**
- Create: `Conduit/Services/GuestsClient.swift`, `Conduit/Views/Guests/ShareWithGuestSheet.swift`
- Modify: `Conduit/Views/BotRosterView.swift` (BotRosterMenu l.2994), `Conduit/Views/V2/V2BotsHome.swift` (BotOverviewSheet l.2033), `Conduit/Views/BotEditorSheet.swift`, `Conduit/Views/V2/V2ConversationScreen.swift` (chat ⋯ ~l.1377), `Localizable.xcstrings`
- Test: `ConduitTests/GuestsClientTests.swift`, `ConduitTests/ShareWithGuestModelTests.swift`

**Interfaces:**
- Produces: `struct GuestsClient { static let capability = "guests"; static let path = "/api/plugins/conduit_push/guests"; func invite(name: String, mode: GuestMode, bots: [String], guestID: String?) async throws -> GuestInviteMade /* url, invite id, expiresAt */; func list() async throws -> GuestsList; func chatAuthors(ids: [String]) async throws -> [String: String]; func update(_ id: String, name: String?, mode: GuestMode?, bots: [String]?, capPerDay: Int??, commands: Bool?) async throws -> OwnerGuest; func clearAllowed(_ id: String) async throws; func revoke(_ id: String, deletePrivateChats: Bool) async throws; func removeDevice(guest: String, device: String) async throws }`. `GuestsList { guests: [OwnerGuest]; privateSessions: Set<String> }`. `OwnerGuest { id, name, mode, bots, devices: [{id, name, joinedAt, lastSeen}], usage, capPerDay: Int?, commands: Bool, allows, revoked: Bool }`. Codes map to `GuestsError` (`invalid`, `unknown_bot`, `unknown_guest`, `unknown_device`, `revoked`, `too_many_invites`, `too_many_guests`, `unreadable`, `mailbox_unavailable`, `run_still_going`). Read the field names from `dashboard/api/guests.py` and `guest_handlers.guest_row`.
- Share shows only when the dashboard lists `guests`.
- Copy (Share mockup): "Share with a guest", "Cancel", "Furina, plus any bots you add", "Guest's name", "How they share Furina". Shared: "One Furina for both of you. Mei sees **all** your chats with Furina, including every past one, and you see hers." Private: "Mei starts fresh with her own chats. Your chats with Furina stay yours, and you don't see hers in Conduit." Under both: "Mei can do what Furina's permissions allow, on your Hermes and your keys. Either way, everything stays on your computer, where you can read it." Then "Add another bot" and "Show invite code". The name stands in for "Mei" (and "Mei's"/"hers" use the name plus they/them wording in languages that need a pronoun: "they see theirs").
- The code screen: `RoomLinkQRCodeView` (`RoomLinkSheets.swift` l.50) with the invite URL, "Copy invite", and "Good for one join in the next 24 hours." Errors use the codes' plain words ("You've made too many invites. Wait for one to be used or to expire.", "Couldn't reach the mailbox. Try again.").

- [ ] **Step 1: Write the failing tests:** `testClientRequestsAndParsesEveryRoute`, `testClientMapsErrorCodes`, `testShareHiddenWithoutCapability`, `testShareCopyUsesTheGuestsName`, `testInviteShowsQRAndCopy`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement**, and add the strings in 14 languages.
- [ ] **Step 4: Run them** and `check-l10n-coverage.py`. Both pass.
- [ ] **Step 5: Commit.**

### Task 11: Owner: Guests in Multiplayer, the commands switch, guest names on chats

**Files:**
- Create: `Conduit/Views/Guests/OwnerGuestsSection.swift`, `Conduit/Views/Guests/OwnerGuestDetailView.swift`
- Modify: `Conduit/Views/PeopleSettingsViews.swift` (a Guests section in `PeopleSettingsPage`, l.120), the bot overview (its guests), the chat list rows (the "started by Mei" label on Shared chats, and Private guests' sessions in `privateSessions` left out of the owner's list), `Conduit/Views/AuxiliaryViews.swift` (a SettingsDestination if the detail needs one), `Localizable.xcstrings`, the Settings search index (`python3 scripts/settings_search_index.py write`)
- Test: `ConduitTests/OwnerGuestsModelTests.swift`, the chat list filter test

**Interfaces:**
- Consumes: `GuestsClient`.
- Guests section: each guest's name, bots, Shared/Private, last seen ("Last seen 2h ago"), usage ("12 turns this month"), and a row opening the detail.
- Detail: name (editable), bots (add/remove from the owner's bots), Shared or Private ("Applies to Mei's new chats."), "Daily limit" (Off, 10, 25, 50, 100 turns), the switch **"Can run commands and schedule jobs"** with the Global Constraints caption, off by default. Always allowed: each listed with "Clear". Devices: each with name and last seen, "Remove device" (asks first). "Invite another device" (Task 10's code screen with `guestID`). "Revoke", with the confirmation "Stop sharing with Mei?", the toggle "Also delete Mei's private chats", and "Revoke" (destructive).
- Every change is a PATCH. The control shows the new value at once and puts the old one back with the error's words if the PATCH fails.
- `run_still_going` on Revoke or Remove device: "Mei's reply is still stopping. Try again in a moment." with "Try again".
- Shared chats the owner sees get "Mei started this" from `chatAuthors` (batched for the visible rows, cached per list load).
- Settings search lists "Guests" and "Can run commands and schedule jobs" (index regenerated and committed).

- [ ] **Step 1: Write the failing tests:** `testCommandsSwitchIsOffByDefaultAndPatches`, `testCommandsSwitchRevertsWhenThePatchFails`, `testRevokeRunStillGoingShowsTryAgain`, `testRevokeSendsDeletePrivateChats`, `testPrivateSessionsLeftOutOfOwnersChatList`, `testStartedByLabelFromChatAuthors`, `testClearAllowed`.
- [ ] **Step 2: Run them.** They fail.
- [ ] **Step 3: Implement**, add the strings in 14 languages, and regenerate the search index.
- [ ] **Step 4: Run them**, `check-l10n-coverage.py` and the settings search index check. All pass.
- [ ] **Step 5: Commit.**

### Task 12: Map entry, docs, App Review note

**Files:**
- Modify: `docs/FEATURE_MAP.md` ("## Guest access": Code paths for every file above, the rulings this plan made (one identity per owner; Paste on the phone too; avatars at stage 3; text-only stage 2), the open gaps narrowed to stages 3-7, Desktop app line = the desktop PR, Checked line naming this PR), `README.md` (a short "Share a bot with a guest" section), a new `docs/APP_REVIEW.md` (the repo has no review notes file yet: a guest has no account to delete, Leave ends it, and the reviewers get a standing guest invite to the review host `dshtest`).
- Test: `python3 scripts/check-feature-map.py --repo-root .`

- [ ] **Step 1:** Update the entry and docs.
- [ ] **Step 2: Run** the four Linux checks from CONTRIBUTING.md. All pass.
- [ ] **Step 3: Commit**, push, and open the PR (Siblings: each sibling in the entry done or stage N; Desktop: Done, the desktop PR).

---

**Builder's calls in this plan** (each one is the builder's to change if the code shows a better way):
- The guest app is a separate root, not a mode of the full app. With a dashboard too, it opens from Multiplayer > Shared with you.
- One key set and inbox per owner, so leaving or being revoked by one owner touches nothing of another's.
- The phone gets Paste invite beside the scanner, for invites sent over a messaging app.
- Times: 15 s for a request's answer, 20 s of silence before a sync, 60 s for a join, 4 s before "taking a moment", 30 s refresh of an open Shared chat.
