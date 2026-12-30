# Voice background jobs

Phase 1 of issue #163. A Voice conversation can hand longer work to Hermes and
keep talking while it runs. GPT-Live is not involved yet: this phase uses the
existing Voice pipeline (speech-to-text, Hermes, text-to-speech).

## Spoken commands

Recognized on a finished utterance, after End Conversation and Stop.

| Say | Effect |
|---|---|
| "background job, …" / "start a background job …" / "run in the background …" / 「后台任务…」 / 「在后台运行…」 | Starts a job with the rest of the utterance as its task. |
| "job status" / "background jobs" / 「后台任务状态」 | Speaks the state of each job. |
| "cancel background jobs" / 「取消后台任务」 | Interrupts every running job. |

Status and cancel match the whole utterance only. A start needs the leading
phrase plus a task; a sentence that merely mentions a background never starts
a job. At most three jobs run at once.

## How a job runs

- Each job is a new, ordinary Hermes session (`session.create` +
  `prompt.submit`), titled from the task. It shows up in the session list
  with a waveform badge and can be opened like any chat. Once Hermes has
  answered it, the plugin archives it with Hermes' auto-archive stamp, so
  Hermes Desktop's list doesn't fill up with voice jobs; Conduit keeps
  listing it under its call. That holds while only voice has used it (its
  prompt, and corrections sent as `(voice) <words>`): typing into it brings
  it back for good, and a failed, stopped or pinned job stays listed.
- A host whose plugin keeps bot work
  (`work-adopt`) is also told of each job once Hermes takes its request, so
  the job shows in its bot's Work panel as a call's ("From a voice call" or
  "From a Watch call"), journaled, and waiting for the user after a Hermes
  restart. It's a write to the host during the call, one small request off
  the job's path beside the session the job makes anyway; how results come
  back is unchanged. Eric ruled (2026-11-02) that the "no writes to the
  host mid-call" ruling allows it (feature map, "Job results during
  calls"). A start that fails
  or is abandoned isn't kept. Watch relay jobs are kept by the plugin itself
  as they start. A Watch start with no receipt keeps its slot and is checked,
  never sent again (feature map, "Job results during calls").
- Eric 2026-11-02: a call kept with the Bot Chat
  runs its jobs on that bot, as the coordinator's own workstreams, and the
  coordinator reports each in the Bot Chat once the call is saved. A call
  kept with a workstream's chat makes no jobs at all: every request goes to
  the workstream through its plugin, interrupting it while it works. While
  the workstream waits on its question, the request answers it; while it
  waits on an approval, the request waits until that's answered. That
  includes what would be the chat's next turn elsewhere: `ask_thread`, a
  `start_job` kept in the chat, and GPT-Live's delegations. Until the
  bot's work has loaded, the app can't tell the chat is a workstream's: it
  first waits for that read, as a job does, and a chat turn then goes into
  the chat as before. Classic and Local Live's Hermes turns talk in the
  chat itself, so their words answer its question or approval card as a tap
  would (`answerWaitingBySpeech`), never as a turn behind it.
- During a live call, the call screen shows each job the call started: the
  latest above the captions, and every one in the transcript panel where it
  started (`VoiceJobCallAnchor`). Tapping one shows its status and, once it
  finishes, its full final reply over the call, with **Open chat** to leave
  for the job's chat. The reply is already on the phone, so showing it
  saves nothing to the host mid-call (mid-call saves stalled Gemini Live, PR #281).
- Gemini Live and Grok Live also have a `show_on_screen` tool (title and
  Markdown) for anything better seen than heard: tables, Mermaid charts
  (`xychart-beta`, `pie`), steps, image and web links. The card opens over
  the call as it arrives, rendered like a chat reply, and stays in the
  transcript panel where it was shown; the model says it's on screen and
  gives the gist. Cards live only on the phone, for the call (the last 20,
  each up to 20,000 characters), and are not part of the saved call.
  Pictures depend on the model finding a direct image URL. When the phone's
  call screen isn't up (a call only CarPlay shows, a minimised call, the app
  in the background) the tool refuses and the model says it instead.
  GPT-Live has no screen tool yet.
- A phone call can also find one of the user's earlier chats and open it
  ("find the chat where we discussed the GPU setup and open it"). Gemini
  Live and Grok Live call `find_chat` (a few words from the topic) and then
  `open_chat` (the match's number); GPT-Live delegates `Find chat: <words>`
  and `Open chat: <number>`, which Conduit answers itself. The search is
  Hermes' own `GET /api/sessions/search` on the profile in use (ids, message
  text, then titles); a query that matches nothing as a whole is tried a word
  at a time, and a Hermes without the route is searched by the titles of the
  chats Conduit lists. Up to five matches go to the model, numbered, with
  title, age and a line from the chat; it opens one that clearly fits or
  asks which. Opening minimises the call sheet, as **Open chat** does, and
  the call goes on. A call CarPlay shows has nowhere to open a chat, so
  `open_chat` refuses there and the model says so. A found chat can also be
  read into the call so the user can talk about it, opened or not, CarPlay
  included: `read_chat` (the match's number; NON_BLOCKING) or
  `Read chat: <number>` on GPT-Live. It gets the chat's user and Hermes text
  the way a resumed call gets a saved call's: word for word when short, else
  a summary of the older part (a saved call's stored one, else made for the
  read) plus the latest turns, fenced as data. A Watch call (Gemini, Grok,
  GPT-Live) finds and reads chats but can't open one. With conduit_push 0.18 on the host (capability
  `watch-chats`) both tools run through the call's relay grant, wrist up or
  down, and the host keeps the numbered matches `read_chat` names; the
  plugin reads the chat in process and trims the answer to 16 KB. With an
  older plugin a Gemini or Grok Watch call asks the phone instead, wrist up
  only.
- A saved live call gets a line where it started the job ("Started a
  background job: <title>.") with an **Open job** link to the job's chat, so
  the full result is a tap away even when the voice model only summarized it.
  The link is `conduit://session/<id>`, handled in-app by the root view's
  `openURL` action (no URL scheme is registered); other clients show it as an
  inert link. It is stripped from resumed-call context and title prompts. A
  job on another profile gets the line without a link. The link holds only
  the session id and opens on the profile in use, which is the call's own
  profile whenever its transcript is open.
- `VoiceBackgroundJobSupervisor` follows the job through gateway events
  (observed before AppState's active-session filter). `session.active_list`
  is polled as a fallback for a completion event that never arrived; while a
  live call that speaks job results is up (Gemini, Qwen, Grok, GPT-Live, Local
  Live agent mode, or Watch), a job the poll settles has its saved reply read
  from its chat first so the call hears the outcome instead of a pointer to
  open Conduit. A job
  in another profile that the registry has never listed is checked directly
  after two successful reads omit it. If Hermes confirms it ended or its
  session is gone, Conduit reads any saved reply and releases the job slot.
  A gone session without a reply shows as unavailable; a connection error
  or an answer that cannot confirm its state leaves the job supervised, as
  does a gone session whose history couldn't be read. A check that keeps
  getting no answer waits 1, 3, 7 and then 8 polls before the next, and any
  sign of life (an event, a listing, a running answer) starts it over and
  overrides a check already on its way. A reply read from a chat other
  turns share (a call's chat turn, a continued chat, the request whose chat a call took, a Watch call's first request) is the job's only when
  it answers a message the job sent there. A read that doesn't reach the
  reply's message (a page with the reply but not what it answers) is still
  taken, unchecked, as before; and one answering another message after a
  read of the chat's other id failed counts as a failed read. Matching is
  by the message's words, so a request said twice in the same chat can't
  be told from its earlier copy.
  Cancelling a session Hermes no longer knows removes the stale job too.
- Approvals and clarifications stay where they are today: the job's chat and
  the push notification. Voice only says that the job is waiting. Voice
  approvals will be a per-user setting in a later phase.

## Hand-back

Updates are delivered only in a quiet listening window (nobody speaking, no
reply pending or playing). On a new live call (Gemini, Qwen, Grok, GPT-Live,
or Local Live agent mode), leftover background job notices from earlier calls
wait until the user has spoken and the conversation goes quiet, rather than
speaking unprompted before the user says anything. A tool call is the model's,
not the user's: it may report the job it started on this call before the user
speaks, never an earlier call's. A reconnect during a call where the user
already spoke still delivers mid-call job notices as soon as it is back and
quiet; one during a call where they haven't keeps them waiting until they do,
unless the reconnect audio passed the gap recorder's threshold. That counts as
speaking even when it cannot be transcribed, so the notices follow once quiet:

- A finished job's final message is submitted to the voice conversation's own
  session with a request to summarize it aloud, so follow-up questions have the
  context. If that submission fails, Voice says the job finished and to open
  its chat.
- Failures, cancellations from elsewhere, and "waiting for input" are spoken
  as short local notices without a Hermes turn.
- GPT-Live (#379): a delegation's result (a job's or the chat's reply) waits
  for the same quiet window instead of going out the moment it arrives. A
  pause mid-sentence doesn't count while the user's words are still coming
  in, and the model answers what the user just said first. When the user kept
  talking after asking, the result tells the model to deal with anything they
  said since (passing it on to Hermes if needed) and then say it has the
  answer to the earlier request. Hanging up returns an unsaid result to
  the job, as for other notices, and so does a reconnect that replaces the
  conversation while a result is still on its way (#1223). A quiet result
  the conversation couldn't take yet waits for the next quiet window instead
  of being dropped.
- Gemini Live: a job that finishes while the model is answering something
  else no longer has its result sent on its call straight away (Gemini could
  take it without saying it). The answer waits for the same quiet window; if
  the model still says nothing within 6 seconds, the result is sent again as
  a text turn. A result whose call is withdrawn goes out as a text update,
  and hanging up returns an unsaid one to the job. Grok Live already reported
  results as text turns sent only while quiet.
- A result is checked for being said (#1210). A text update with a job's
  result, the only way Grok Live and Local Live hear one, counts as told once
  the model has said something since; if it hasn't within 6 seconds, the
  result goes out once more and then counts as told, never sent a third
  time. The same goes for Gemini's
  text updates, GPT-Live's delegation results and job notices, and job news
  on Apple Watch calls, whether the job runs on the push relay or on the
  iPhone. A result already sent when the call ends counts as told, as
  before: it isn't carried into the next call.
- `list_jobs` (and Classic's job status, GPT-Live's status note and the
  Watch's job list) names a finished job until its result counts as told: a
  result waiting for a quiet moment, or sent and not yet said or sent again,
  keeps the job listed as finished. Before, a job left the list as soon as its result was
  queued, so a call that never got to say it showed no job and no result.

## Limits of this phase

- Jobs keep running on the server across app restarts, sign-out, and
  profile switches. The phone keeps
  its job list for each workspace and profile. After a relaunch, or when it
  comes back to that profile, it follows the jobs again and reads the
  replies of any that finished meanwhile. Only a later call kept with the
  same chat as the job's own call says those results. A finished job that
  nobody heard, or one still running, is no longer taken back a day after it started. Thread turns and the
  request whose chat a call took aren't kept.
- Voice still suspends when the app goes to the background. Background audio
  and a GPT-Live transport are later phases.

## Live Voice attached to a chat (issue #290)

Live Voice (Gemini, Grok or GPT-Live) started from a chat's mic is attached to that chat for the whole call. So is a call started in CarPlay after picking a chat from its chat list, including one started with CarPlay's Listen button after that pick. A Bot Chat counts: its turns, liveness reads and saved history are addressed to the bot's profile, and its links open the bot's chat (`conduit://bot/<profile>`). Starting it anywhere else (Siri, a wake phrase, CarPlay without a picked chat, a saved call, a room, or the sidebar's New voice call button) leaves it unattached until its first ordinary request. So does starting it from a new chat with no messages yet: there is nothing to continue yet. A wake phrase for the profile already open, with Start a new conversation turned off for it (Settings > Voice > Wake phrase), is the exception: it attaches the call to the chat open last, as the chat's mic does, and in a saved call's chat it resumes that call. A phrase for another profile switches to that profile and starts an unattached call.

**An unattached call takes its first request's chat (#1250).** In Gemini, Qwen, Grok, GPT-Live and Local Live agent mode, on the phone and in CarPlay, the call's first ordinary request runs as a job on the Voice Jobs model, and once Hermes takes it, that job's chat becomes the call's: everything below applies to it from then on, as if the call had started there. Later requests are its next turns, so Hermes has the earlier ones, and wait while the first one still runs; a correction while it runs goes into it, as into the only running job (#472). Background, "quick" and other-profile work still runs as jobs of its own, and a first request of that kind leaves the call unattached. A request said while the first one is still making its chat waits and joins that chat. A first request that finishes starting after the hang-up attaches nothing, and the next call makes its own chat. The chat is the call's, not one of its jobs: it gets no job badge and isn't filed under the call, the call is kept with it when it ends, and Resume Call goes back to it. The saved call notes the first request as "Asked the chat". At hang-up the first request is let go of like the call's other turns there: if it still runs, its reply lands in the chat and no later call announces it. The live model's instructions are written when the call starts, so they don't gain the attached-chat block; `start_job`'s description (Gemini, Qwen, Grok, Local Live) and GPT-Live's delegation rules say how the first request's chat is used. An Apple Watch call has no attached chat, so it keeps its jobs as they are: each ordinary one is still a job of the call, with its own news and number, but runs as the next turn of the bot's Bot Chat, once nothing else runs there, a turn typed there included (Eric, 2026-12-10, issue 4309: a Watch call to a bot goes into that bot's Bot Chat). The Bot Chat is found as the Bots screen finds it, never made by the call: for a bot with none yet, the first request makes a chat of the call's own and the later ones run there, as before. The Watch marks a `start_job` that isn't kept apart with `joins_call` for the relay (notifier 0.78; an older plugin gives each job its own chat, and one before 0.250 makes the call's chat instead of using the Bot Chat), and the iPhone does the same for the jobs it runs for the call (`continueJob`). A Watch call on Local Live runs its turns in the Bot Chat too. With Fresh chat picked on the Watch's Home (Eric, 2026-12-29, #5624), the call never looks for the Bot Chat: its first request makes a chat of its own on the same bot, as for a bot with none, and a call with jobs, or on Local Live, is refused when the plugin is too old to do that (one with only lookups goes on, since the host opens no chat for it).

**A call from a long chat runs its requests in a side chat (notifier issue 1247).** A long chat compresses often, and a call joined to it went silent for a minute or more each time. So a new live call started from the open chat (its voice button, a screenshot question, a wake phrase set to continue, or CarPlay's chat list) starts unattached when the chat is long: it has compressed at least once (the usage route's `compressions`, waited for at most 1.5 s), or its context reading is at least a quarter of the model's window (half of Hermes' default compression point). A short chat is joined as before, and so is a call from Hermes answered in its chat, a reconnect in the same chat decides afresh, and a host whose plugin can't recap the call (`voice-side-chat-recap`, 0.224.0) keeps the call in the chat. The chat stays the call's home: the call is seeded from it, speaks as its bot, is kept with it at hang-up and carded there. Its first ordinary request makes the side chat on the home's bot, as an unattached call's does above, carrying the home's latest turns (the seed's) after the request in a "for context only" block; later requests are its next turns. The side chat stays one of the call's jobs, filed under the home (a Bot Chat's in its bot's profile) and archived once Hermes answered it while only voice used it. The call's save names it (`side_chat_id`), and the plugin hands the home a recap of the call as a hidden turn, which answers `[SILENT]`, through the same sender a placed call's words use. Local Live's turns run in its own chat the same way: that chat is the side chat, made on the home's bot, its first turn carrying the context block.

- **The call starts knowing the chat (issue 1983).** A call started from the open chat, or a call from Hermes answered in it, is seeded with the chat's latest user and assistant text: up to 24 turns when they fit in 6,000 characters, else the newest 10 that do, each clipped to 1,200, with the files a clipped turn named listed after the cut (as many as the limit holds). Tool steps, approvals, questions, cards and notes stay out, job links go, a file (in a reply, or attached to a user's message) is named rather than given by its path, and a question still waiting for its reply, or one Hermes is still answering with its progress notes, steers and any message queued behind it, is left off the end so the model doesn't answer it in Hermes' place. A turn typed on another device has no row on the phone until a sync brings it, so while it runs its progress notes go (and its question, once synced) and the answered exchange before it stays; while the phone is still reading the chat's state back after a foreground or reconnect, the running turn is left off the same way. GPT-Live gets the turns as the session's history (`initial_items`, or the API's `input`); Gemini, Qwen, Grok and Local Live agent mode get them in their instructions, fenced as data, in place of the chat's latest reply alone. Resume Call is seeded with the saved call instead, and a reconnect with the call so far.
- **Requests become the chat's next turn.** Gemini and Grok get `ask_thread`, and GPT-Live delegations go to the chat. No new session is created. The turn is sent as `(voice) <request>`. Hermes' reply comes back to the live model, which summarizes it unless asked to read it out. The full reply stays in the chat.
- **Web lookups stay lookups.** Gemini and Grok still answer quick facts from the web (weather, news, prices) with their web search, not through the chat. GPT-Live does the same with a `Look up: <query>` delegation when the host has a web search backend (and Web lookups isn't off): Conduit runs the host's search and answers on the delegation, with no Hermes job.
- **Background work is still a job.** A request that asks for work "in the background" or "in a separate chat", or that names another profile, still creates its own Voice Jobs session. The same rule routes Gemini's and Grok's `start_job` in an attached call: the models reach for it out of habit, so a `start_job` without those words goes to the chat like `ask_thread` and is answered with the chat's reply.
- **Hermes gets the user's own words (issue 3236).** Gemini, Qwen, Grok and Local Live's agent write the request themselves, and a model can turn a remark into steps or a go-ahead nobody said. So `start_job`, `ask_thread` and `interrupt_job` send what the user said since their last request after the model's words, under a line that says these are the user's own words and that Hermes goes by them where the two differ. The newest things they said go, whole, up to about 1,000 characters (the newest alone is cut to its end), and a bare no to a request that was waiting for their OK isn't one of them. Nothing is added when the model passed their words on as they were. A Watch call adds the line it answers. GPT-Live's delegations carry what both sides said since the last request Hermes took in their recent conversation block (whole lines, the newest first, up to 24,000 characters, 15,000 bytes for a workstream, or 2,600 bytes with the request on the Watch; words Hermes should have got and didn't go first, and past the 24,000; what has no room waits for the next request, except that on the Watch one long unsent line alone goes as its start and the rest of it isn't sent later; a workstream waiting on the user gets the answer alone), and Classic sends the user's words as they are. The chat shows the request without what goes with it for Hermes: those words, the recent conversation block, a job's brief and a side chat's context (`VoicePromptText`).
- **"Quick, …" runs fast.** A request the user starts with "quick" (or 「快，」) stays out of the chat. Gemini and Grok answer a quick fact with a web search and send quick work that needs Hermes' tools to `start_job`. GPT-Live is told to start the delegation with "Quick:", which Conduit routes to a job. Jobs run on the Voice Jobs model, up to three at once. "Quick question, …" is a figure of speech and still goes to the chat. The call sheet mentions this the first three times a call is attached.
- **"Read the last reply"** (`read_last_reply`, or a GPT-Live delegation asking to read or repeat the last reply) returns the chat's latest assistant message without a new turn. When the chat isn't open, it is read from the chat's saved history. Natural requests count too ("repeat that", "say that again", "read the last message"), and hesitations like "uh" are ignored. On GPT-Live, Conduit also checks the user's own words: if they ask to hear the last reply, Hermes' reply is sent to be read out even when the model answers from memory instead of delegating. A delegation for the same request within 10 seconds is told the reply is already on its way, so it is read once.
- **One voice turn at a time per chat, in order.** Up to three are in flight; a fourth is refused. Each waits for anything already running in the chat (a typed message) to finish. When the chat is open, voice never steers or interrupts typed work, and a typed message that starts just as a voice turn is sent is waited for too. When it isn't, the check and the send are separate round trips: if Hermes reports that it added the voice request to a turn that started in between, or queued it, the voice turn ends and says so rather than sending it again. A gateway that doesn't report this can't be told apart from a new turn. Typing while a voice turn runs follows the composer's Steer/Interrupt setting, as for any running turn.
- **On screen or not.** When the attached chat is open, the turn goes through the composer's own send path, so it shows and streams like a typed message. Otherwise the chat is resumed if it isn't live, and the turn is tied to that runtime before the prompt is submitted, so none of its events are missed. The supervisor follows the turn by its session events, plus the liveness poll as a fallback.
- **Typed turns reach the call quietly (#363).** When a turn the call didn't start finishes in the attached chat (the user typed it, in Conduit or on another device), the live model gets a note with what was typed and Hermes' reply, fenced as data, with the reply clipped to 3,000 characters and the typed text to 2,000. The typed message is included only when the open chat shows it as the one message since the last reply (not one typed on another device, nor one queued behind it), with its attachments named (`[Attached: board.jpg (image)]`): the live models can't see pictures, but Hermes looks at them with its own or its vision helper model, and its reply arrives as text. The note is context, not a turn: Gemini gets it as `clientContent` with `turnComplete: false`, Grok as a conversation item with no `response.create`, and GPT-Live on the `commentary` channel. It goes out only while the call is quiet, and the model is told to stay quiet about it until the user brings it up. Up to three wait at once; older ones are dropped (the chat still has them), and hanging up drops any not yet sent. A typed message that steers a running voice turn is part of that turn and comes back with its reply, not as a note.
- **Hanging up** sends a request still waiting its turn once the chat is free (issue 3185): you asked for it, so it isn't dropped with the call. It waits up to 10 minutes for a busy chat, while Conduit stays running, and its reply is in the chat, never announced to a later call. A turn already sent keeps running in the chat.
- **A deleted chat lets go of the call (issue 1797).** When the call's chat is deleted mid-call, in Conduit's list or another profile's row, the call lets go of it but stays on: its next ordinary request makes a new chat, which becomes the call's as an unattached call's first request's does. Deleted in Hermes Desktop, the turn that finds the chat gone (Hermes has no session for it) fails and says so, and the next request makes the new chat. A request already in the deleted chat is let go of, as at a hang-up: its end, approval or question isn't said to the call. A Local Live call whose turns go to Hermes makes the new chat in that same turn, on the deleted chat's bot, and a Watch call's next request does the same for the chat its first job made when the iPhone runs its jobs (the relay keeps its chat's live runtime, see the feature map's open gap).
- **The call's own transcript is saved separately, under Voice.** The chat gets a "Voice call" marker where the call started, with its length; tapping it opens the saved transcript. The transcript gets a "Started from <chat>" card that opens the chat, and each request the call sent to the chat is noted there as "Asked the chat: … [Open chat]". The chat's card matches on the chat's stored id (a runtime id only names it while open), and only on the open chat's own ids: its row's ids and the durable id Hermes confirmed for its runtime. The chat scroll identity's aliases are not used, since a new chat (or one opened from another) keeps the previous chat's ids there. Resume Call matches a saved call the same way. The work the call handed to Hermes is already in the chat as ordinary turns, so the rest of the spoken back-and-forth isn't added to the chat (Hermes has what a GPT-Live request brought of it) (the host also refuses to write a call into an ordinary chat). The link is kept on the device (up to 300 calls), and the host lists every chat's kept calls with the voice tags, so another device adopts the ones it lacks and shows their markers too. Voice lists every chat a call was kept with or started from, beside the call rows.
- **Resume Call goes back to the chat.** Resuming a saved call that was attached to a chat attaches the new call to the same chat, which gets a "Voice call resumed" marker. If that home chat is long and the host recaps a resumed call (`voice-resume-side-chat-recap`, 0.242.0), the resumed call runs its new requests in a new side chat instead, as a new call from the chat would: the home stays the call's home, the side chat's first request carries the home's latest turns when the read finishes in its own brief wait, after the usage read's (else it starts without them; its own seed is the saved call), its row keeps the resuming turns, and its saves name the home and, once the side chat exists, the new side chat so the host hands the home a recap of those turns, under the same rules as a new call's side chat. The home is read by its usage (its context ring isn't on screen), so only a chat that has compressed counts as long there. A home on another profile (a Bot Chat's) joins it, and so does one with no stored id or a host without the capability. A reconnect decides its side chat afresh and doesn't name the earlier call's.
