# Voice settings & provider configuration

How Conduit's Voice settings map onto the Hermes profile configuration, and
what the provider endpoint overrides do and do not change.

## The Voice page

Settings > Voice opens with its status: the switch that turns voice on, and
either "Ready to talk." or only the steps that still need a fix. Then come
Voice mode and the chosen mode's own settings. In Classic those are
**Listens with** and **Speaks with**, each a page of its own that lists every
choice by where it runs (On this iPhone, On Hermes, Your own service) with
the chosen one's setup under it, then Push to talk, Pause before sending (how
long a pause ends a hands-free turn: about 1 second, 3.5 or 5; one turn,
hands-free or held, can last 5 minutes),
Continuous Conversation and Keep listening when locked. After the mode come the cards every mode
shares: Read Aloud (its voice row opens Speaks with), Microphone and output,
Calls (talking over Hermes, keeping the phone awake, the call orb), the wake
phrase, spoken controls and the voice models. Each setting has one place;
the page has no Advanced fold. Conduit for desktop has the same sections in
the same order, leaving out what a computer doesn't have.

## Speaking with an OpenAI-compatible service

Speaks with's **OpenAI-compatible service** sends Classic's and Read Aloud's
speech to any server that speaks OpenAI's speech API: fish.audio,
Chatterbox, Kokoro and the like. It is Hermes' OpenAI speech provider
pointed at another address, so the speech still goes through your Hermes
host. Pick a service (fish.audio fills in its address) or Other and type the
address and the service's key, then Save and use. The key is saved before
the address, so the address never stands without it (Hermes would send the
profile's OpenAI key to the service otherwise); a server that ignores keys
takes any text. Conduit only picks the provider once the address is saved,
so no reply goes to OpenAI on the way. Then set:

- **Voice ID**, `tts.openai.voice`: the service's ID for the voice. Without
  one Hermes asks for OpenAI's `alloy`, which most services don't have
  (fish.audio picks an unrelated voice).
- **Model**, `tts.openai.model`: blank for the service's default.
- **API key**, `tts.openai.api_key`: Hermes reads it before
  `VOICE_TOOLS_OPENAI_KEY` and `OPENAI_API_KEY`, so the service's key never
  replaces the OpenAI key chat uses. With it set, Voice counts the speech as
  ready even though Hermes' readiness row only checks the env keys. It can
  be replaced but not removed on its own, since a service with no key of its
  own would get the OpenAI key; going back to OpenAI takes it out.
- **Sample rate**, `tts.openai.pcm_sample_rate`: the rate the service
  streams PCM at. Hermes assumes OpenAI's 24 kHz; fish.audio streams at
  44.1 kHz without saying so, so the fish.audio preset sets 44100. A wrong
  rate plays replies slow and deep, or fast and high.

Typing a preset's address into Address brings its rate too, unless you
picked one by hand.

Picking OpenAI itself under On Hermes, clearing the Address, or typing
OpenAI's own address there takes the
service's address, sample rate, key, voice ID and model out again, so
replies go to OpenAI's own API with the profile's OpenAI key and Hermes'
default voice. The voice ID and model are the same keys OpenAI reads, so a
voice or model you'd set for OpenAI before goes too. Hermes forwards
`tts.openai.instructions` if it's set, which fish.audio refuses, so leave it
unset for these services.

To keep your voice on your own machines (a speech server for Classic voice
or Local Live), see [Use your own voice server](OWN_VOICE_SERVER.md).

## Where TTS requests run

Speech from a Hermes voice provider is relayed through the user's Hermes host: Conduit calls
`/api/audio/speak-stream` (streamed PCM) on the Hermes server and falls back
to `/api/audio/speak` (whole-file) when streaming is unavailable. Conduit
never talks to TTS providers directly, and it never uses Hermes'
`voice.client_direct` credential hand-off — provider API keys remain on the
Hermes host, where Conduit can only see whether each key is set.

## Speaking on this iPhone

With Speaks with set to On this iPhone (the default without a working
Hermes voice), Classic voice and Read Aloud speak with iOS's own voices, on
the device. Conduit uses the best voice installed for the reply's language:
Premium, then Enhanced, then iOS's default voice. Screen-reader voices
(Eddy, Flo and the like) are used only when nothing else is installed, and
Settings says so then, since they're why a reply sounds robotic;
novelty voices and Personal Voice never. Under
Speaks with you can pick the voice for each language instead; the pick
is kept on this device for every profile. Cantonese voices are listed under
Traditional Chinese, marked Cantonese: written Cantonese and Traditional
Chinese replies look the same, so picking one there speaks those replies in
Cantonese. Siri's own voices can't be used:
iOS doesn't offer them to apps. Premium voices are the closest: search iPhone Settings for "Voices" to
download them (Accessibility > Read & Speak > Voices on iOS 26, Spoken
Content before it). On an iPad Conduit says iPad Settings, and on a Mac
System Settings, where searching for "Voices" finds the downloads on every
macOS version.
A voice downloaded while Conduit runs is used from the next sentence.

## Custom OpenAI-compatible endpoints

The OpenAI TTS provider accepts two endpoint overrides:

- `tts.openai.base_url` — the OpenAI-compatible service's Address. Points
  Hermes at any OpenAI-compatible speech endpoint (for example `https://your-host/v1`). This configures the provider
  **Hermes** calls; it does not change the server Conduit connects to, and it
  is not the Hermes dashboard URL. Clearing the field removes the override
  key from the profile config, returning the provider to its default. The
  Conduit plugin takes the key out (plugin 0.195.8 or newer), since Hermes'
  own save keeps a key that's left out; on an older plugin Conduit asks you
  to update it.
- `tts.openai.speed` — speech rate multiplier. Upstream clamps values into
  0.25–4.0; Conduit validates and refuses out-of-range or malformed input
  rather than saving something upstream would silently rewrite, and accepts
  comma decimals (`1,5` is stored as `1.5`). Clearing the field removes the
  override key, restoring the upstream/global default. Note: this setting
  applies to Hermes' whole-file OpenAI synthesis — upstream's current PCM
  streaming implementation does not consume it.

The ElevenLabs provider exposes the analogous `tts.elevenlabs.base_url`
(applied by Hermes to both whole-file and streaming synthesis); its
`voice_id`/`model_id` editors write the keys upstream actually reads.
Clearing any text override removes the key from the profile config — Hermes
falls back to the provider default when a key is absent. Its
`wss_url` key is intentionally not offered: Hermes derives it from
`base_url` when unset.

`tts.openai.instruction` is deliberately **not** editable: upstream Hermes
resolves speaking style through the per-request TTS tool parameter and never
reads that config key.

## The settings each provider shows

Conduit offers only the settings Hermes reads for its own voices, so none
saves and does nothing:

| Provider | Settings, under `tts.<provider>` |
| --- | --- |
| Edge TTS, Piper | `voice` |
| xAI | `voice_id`, `language` (blank speaks English, `auto` detects) |
| Mistral, MiniMax | `model`, `voice_id` |
| Gemini, DeepInfra, KittenTTS | `model`, `voice` |
| NeuTTS | `model` |

A provider that runs your own command (`tts.providers.<name>` with a
`command`) shows the model and voice Hermes hands it, saved there. The
Conduit plugin's upstream tests check these keys against new Hermes builds.

## Streaming vs fallback

OpenAI-compatible does not guarantee streaming compatibility. Hermes decides
streaming per provider: when its configured provider has a chunked-PCM
implementation, `/api/audio/speak-stream` returns streamed PCM; otherwise the
server explicitly signals `fallback` and Conduit fetches whole-file audio
from `/api/audio/speak`. A provider selected for streaming whose streaming
request fails before producing audio also falls back client-side. Conduit's
provider test therefore reports success only when audible speech data was
actually delivered — a silent stream is a failed test, not a pass.

## What Conduit does not expose

Local-engine and server-administration knobs (Whisper device/compute
settings, Piper paths and tuning, command-provider command definitions,
warm/release commands, process environment) remain Hermes-host
administration concerns and are intentionally not mirrored here. Unknown or
plugin providers discovered by Hermes still appear in the pickers with the
generic model/language/voice/delivery instruction fields, saved in the
provider's own section. Which of them do anything is up to the plugin.

## Microphone and output

Settings > Voice > Microphone and output, and two buttons under every call
screen's title (Classic, Gemini, Qwen, Grok, GPT-Live, Local Live, and calls
from Hermes), show the microphone and the output the voice uses now and open
iOS's own pickers (issue 2389):

- **Microphone**: on iOS 26 and later, iOS's input picker, which lists the
  microphones on offer (the iPhone's, a wired headset, Bluetooth), the Mic
  Mode (Voice Isolation, Wide Spectrum and the standard one) and a level
  meter. iOS remembers the choice for Conduit. Outside a call the picker
  holds the voice session open while it's up, since iOS lists inputs only
  for a session that records. Settings' row names the choice: the
  microphone picked, or Same as System, and the Mic Mode when it isn't
  the standard one; the call buttons name the microphone in use. The
  picker opens from the row's value, as a menu does. Before iOS 26 the
  call screen's button opens Control Center's Mic Mode. Apps can't set a
  Mic Mode themselves.
- **Output**: iOS's route picker (speaker, earpiece, headsets, the car).
  Calls play on what's connected, otherwise on the speaker; calls from
  Hermes start on the earpiece (on the speaker when they answer
  automatically, or with Calls from Hermes' "Start on the speaker" on),
  and the call screen's Speaker button still moves them. On the
  phone's own speaker a call's speech is raised (Classic and the live
  modes' default audio), since the call's voice-chat audio plays it far
  quieter there than a phone call.
- **When the microphone opens**: there is no level to set. Classic voice
  learns the room's noise and listens for speech above it; the live modes'
  providers detect speech themselves. Settings says so.

Wake listening on CarPlay and the built-in microphone fallback for a
Bluetooth headset that won't record put the user's chosen microphone back
when they finish, instead of clearing it.

## Keep listening when locked

Classic Voice normally suspends when Conduit leaves the foreground and is
restored, not listening, when the user returns. "Keep listening when locked"
(per profile, off by default) keeps a conversation that is already listening
running instead, through the same path that keeps Voice live while CarPlay
presents it: the capture gate stays open, the transport is recovered in the
background, and no suspension descriptor is recorded. While the phone is
locked, idle silence drops the silent audio and keeps listening instead of
pausing the microphone, and every reply opens the next listening turn even
with Continuous Conversation off, since nobody can tap Listen. The live
voice modes keep running in the background regardless of this setting.

## Unsaved voice calls

Live calls that end before the host has stored them stay in an on-device
outbox (20 calls, 7 days) and are retried whenever the session list loads.
A host that answers that it can't store calls (no notifier plugin route, or
no session store) no longer drops them: Voice settings shows an "Unsaved
voice calls" section saying why, with Save Now to retry at once.

## Minimising a live call

Swiping down the Gemini Live, Grok Live or GPT-Live sheet minimises the call instead of ending it. The call keeps running, and a bar above the composer shows its state, with mute and end controls. When the call is attached to a chat, the bar also names that chat. Tapping the bar or swiping it up, or the composer's voice button, brings the sheet back. On a wide iPad or Mac window with the chat list beside a chat or room, the bar shows once, by that conversation's composer, not under the list too. End (in the sheet or on the bar), a spoken goodbye, signing out of the call's dashboard and a switch to a dashboard outside your combined group still end the call. A switch to another profile on the same dashboard doesn't, for a call you started or one from Hermes you answered: the call goes on, on the profile it started on (its jobs, its chat and what it reads stay there), and the bar names that profile while another one is on screen. Nor does a switch to another combined dashboard: the call goes on through its own dashboard's connection, and the bar names its profile and its dashboard. Opening its chat from the call switches back to it. While minimised the screen can lock as usual; only the full sheet keeps the phone awake. Classic Voice is unchanged: swiping its sheet away still closes it.

## Gemini Live's thinking

Gemini Live calls run on Gemini 4 Live unless your Hermes host sets `CONDUIT_GEMINI_LIVE_MODEL`. Its **Thinking** setting (Gemini Live's section of Voice settings, per profile, from the next call, for calls on the phone, in CarPlay and on the Apple Watch) sets how much it thinks before it answers. Without thinking, Gemini 4 Live answers most requests itself instead of handing them to Hermes, so it's High by default, the level that hands the most to Hermes and handles tasks with several steps best. Medium and Low think less, so replies start sooner; Off answers fastest. With thinking on, Gemini can say a short "let me check" and keep working; Conduit holds job news and other updates until it finishes, so nothing cuts that work off, and it answers `start_job` once the job is running, with the result following as an update, as Grok does. Hermes can change it with `conduit_settings` (`voice.gemini.thinking`). On some Google API keys (Google has it on Free Tier ones) Gemini 4 Live's thinking never calls a tool: it keeps saying it's checking and nothing reaches Hermes. Conduit notices when it says that twice without calling one, carries the call on without thinking and has it run what you asked, and starts calls on that model without thinking for the next day, on the phone, the Watch, CarPlay and the computer.

## GPT-Live billing: ChatGPT plan, API key or Nous credits

GPT-Live's settings have a **Billing** choice, per profile:

- **ChatGPT plan** (the default): the call bills the ChatGPT subscription the Hermes server is signed in to (`hermes auth`, OpenAI Codex), with ChatGPT's voices. Haetsal and Hanul are ChatGPT's Korean voices; like the others they speak the call's language, not only Korean. A call with a voice your plan doesn't offer doesn't start; when you picked the voice in Conduit, it says which one to change. It never switches to another voice or to the API key.
- **API key · billed per minute**: the call uses the public GPT-Live API (`gpt-live-1`, the same one Hermes desktop's voice mode uses) on the server's OpenAI API key. OpenAI bills that key per minute of call time, separately from any ChatGPT plan. It has its own voices (marin, cedar, …) and needs the Hermes notifier plugin 0.22 or newer.
- **Nous credits · billed per second**: the call uses the same GPT-Live API through the Nous tool gateway, on the Nous credits of the account the Hermes server is signed in to (`hermes auth add nous`, with a paid plan or purchased credits). It has the API key's voices, without custom ones, runs on `gpt-live-1.2` unless the profile's config sets a model, and needs a Hermes with GPT-Live on Nous credits and a notifier plugin that reports `gpt-live-nous`. Billing runs until the call is closed on the gateway: Conduit does that as you hang up, also when the call never finished connecting, and the gateway closes one Conduit couldn't (a crash, no network) a few minutes later.

On the ChatGPT plan and the API key, Custom voice… in the Voice picker takes the ID of a voice you made in your OpenAI account (`voice_…`). An API-key call with one runs on `gpt-live-1.1`, the model OpenAI names for custom voices, unless the profile's config sets a model. Your ChatGPT plan may not offer it. Custom voices need plugin 0.338.0 or newer.

They are kept apart so nobody pays for one they didn't pick:

- Choosing the API key or Nous credits asks first and says what it costs. Anything Conduit can't read back from an older or newer build counts as the ChatGPT plan.
- The server has to allow it too: `voice.gpt_live.conduit_api_billing: true` in the profile's config. An OpenAI key that is there for speech-to-text or TTS is not enough on its own. The server also caps API-key calls per day (`voice.gpt_live.conduit_api_daily_calls`, 20 by default). Nous credits need `voice.gpt_live.conduit_nous_billing: true`, or `voice.gpt_live.auth: nous`, which already names them for GPT-Live in Hermes, and have a daily count of their own (`voice.gpt_live.conduit_nous_daily_calls`, 20 by default). `auth: nous` alone never moves a ChatGPT-plan call to them.
- Every call asks the server for one path by name, and the server answers with the path it used. If they differ, Conduit hangs up before any audio, and no path ever falls back to another.
- The call screen shows which path a call is on, under its title ("ChatGPT plan", or "API key · billed per minute" or "Nous credits · billed per second" in orange), and the minimised bar says "GPT-Live · API key" or "GPT-Live · Nous credits". CarPlay's own screen doesn't name it; the phone's does.
- An API-key or Nous-credits call has a time limit (20 minutes by default, or none): when it's reached, the model says goodbye and the call ends.
- When Hermes calls you, the call uses the ChatGPT plan unless "Calls from Hermes on the API key", or the same switch for Nous credits, is on. The two are separate: a yes for one is never a yes for the other. Conduit for desktop has no such switch: a call you answer there uses the billing picked there.
- Apple Watch GPT-Live calls use Nous credits when the profile does, and otherwise the ChatGPT plan, never the API key. The Watch's call screen names the one the server confirmed, and the server ends a call on Nous credits at the time limit.
- Guests' Live calls run on the API key only.

### Automatic Hermes memory in GPT-Live

With **Use Hermes memory** on and a memory provider available, phone and iPad
GPT-Live calls can look up relevant memory from completed user turns without
waiting for a model delegation. The same controller covers CarPlay and calls
Hermes places to this phone. It reads the called bot's profile when the call
speaks as a bot; the initiating profile's sharing choice still controls it.
The call keeps that source when you switch profiles in the UI. If the Dashboard
signs in again during the same call, new reads use the renewed connection and
old replies are dropped.

Turning on memory during an iPhone or iPad call takes effect on your next
new call. A reconnect continues the same call. Transcript events can arrive
late, even several turns at a time, so a switch cannot safely separate old
speech from new. Turning memory off stops searches immediately, discards
pending results and removes memory from unsent briefing text without changing
the call rules or language. It cannot retract facts already sent. Turning it
back on does not restore memory for the rest of this call.

On iPhone, iPad and desktop, resuming a saved call after hang-up opens a new
microphone session. The model receives the saved conversation as history,
but only new speech can trigger a memory search. Reconnecting an active
call or retrying on its call sheet does not grant new permission.

Reads are optional context and never hold the voice conversation. Conduit
keeps the user's fragments together when the assistant speaks mid-turn. With GA
events, a question can continue across assistant speech until the user's own
quiet timer ends it, the service completes it, or the model delegates. Local
commands such as asking to read the last reply stay in Conduit. Recall keeps
one lookup in flight and limits requests below the host's shared quota. It checks
sharing and the current turn just before sending and discards replies from an
older utterance, session or source. No generic lookup runs
when a call starts, and this path does not write memory. Existing saved-call
archival is unchanged.

A result is sent quietly as reference data only when its entire text and
framing fit one 500-UTF-8-byte GPT-Live append. Longer results are omitted whole,
not cut at a line or character that could remove a condition or negation.
The optional bounded recall fields are compatible with older plugins; an older
plugin or provider's answer must still fit whole. A provider with bounded voice
recall support, such as the companion Nyx implementation, can choose complete
source evidence within the smaller budget instead of returning a large block.

With a compatible notifier and Nyx, a follow-up such as “What was that again?”
can retrieve the complete source from the preceding turn. This requires a
trusted result that the phone queued for the turn just before it, in this
call: a turn in between that queued nothing (no match, a timeout, a result too
large, a read-back or a hang-up Conduit handled itself) ends the reference.
Reconnecting, turning off memory (at once, even when it is turned back on
before the next words), or a change of the call's own profile, speaker or
dashboard clears it too; switching the profile on screen while the call goes
on does not, since the call keeps the profile it started with, and neither
does turning memory off for the bot then on screen, which isn't the call's. A forgotten
source stays out of the follow-up.

Both ChatGPT-plan event sets (GA and frameless) use their existing quiet-context
encoding; an API-key GPT-Live call uses the same transcript path. This adds no
new billing path and does not rely on a `Recall:` marker or function tools.
Queued context is not confirmation that the model used it. GPT-Live cannot be
reliably paused before every answer, so a late lookup may help a later part of
the conversation rather than its first words.

On desktop, choose **Settings → Voice → GPT-Live → Use Hermes memory** for
this dashboard and profile. **Off** shares no memory. **At start only** keeps
the previous startup behavior. **Automatic** also uses new speech to search
Hermes memory during a call and sends matching facts to OpenAI. An existing
startup preference never opts you into those searches.

Switching away from Automatic stops searches and discards pending results;
it cannot retract context already sent. Switching to Automatic, including
turning it back on, starts searches only on the next new call. A reconnect
resets the reference but never grants permission. Changes for another profile
do not affect this call.

On Apple Watch, Gemini, Qwen, Grok and GPT-Live use the bot’s memory setting
when a new call starts. The iPhone still helps start the call. With a notifier
that supports Watch memory controls, the Watch then gets fresh context over
Wi-Fi or cellular without needing the phone nearby. Gemini, Qwen and Grok
can also look up memories. Watch GPT-Live does not search transcripts. Local
Live has no memory note and still uses the previous call link.

Tap the brain on the Watch to stop sharing immediately for this call only.
Turning memory off on your iPhone stops sharing there immediately. If either
device is offline, a pending change can take time to reach the other device.
Turning it back on applies to the next new call, not a reconnect. Facts already
sent can’t be withdrawn. Audio and jobs continue. With a confirmed older plugin,
memory requires a reachable phone; an unconfirmed or denied permission skips
memory rather than stopping the call.
Update the Watch and iPhone apps together for this version of the call link.
Apple device audio, ASR accuracy and actual model memory use require separate
validation; portable coordinator tests do not establish those outcomes.

### Ending a live call by voice

Gemini Live, Grok Live and GPT-Live end hands-free. One of your goodbye phrases ends the call even with courtesies around it or several in a row ("Cool. Okay, goodbye.", "Bye. Goodbye."). Asking it to "hang up" or "end the call" works too (English only), unless you've emptied the End Conversation phrases. On Grok Live the transcript needn't end in punctuation, so a lone "bye" ends the call too. When the goodbye is part of a longer sentence, the model decides: it says a short goodbye, then ends the call. Gemini and Grok do this with their end_conversation tool. GPT-Live has no tools, so it delegates an "End call:" marker instead; with the End Conversation phrases emptied, GPT-Live doesn't end the call that way either. Background jobs keep running on Hermes after the call ends.

## Talking over the agent (barge-in)

Every voice mode lets you cut in by speaking when you wear headphones, AirPods or a wired headset: the microphone stays open while the agent talks, and the agent stops when you start. With Classic push to talk the button interrupts instead. GPT-Live also allows it on the phone's speaker and in the car, because WebRTC cancels the speaker's echo.

Grok Live sometimes speaks a tool call as text ("<tool_call>…") instead of calling it. Conduit stops the speech at the markup, keeps it out of the transcript, and tells Grok after its turn that nothing ran, so it can call the tool properly. Grok is told to say a job has started only once start_job answers. A call whose arguments aren't valid JSON runs nothing and gets an error saying so. Diagnostics & logs (Last connection) shows the last Grok Live, Qwen Live or Local Live call's steps: the setup, the microphone in use and the turn detection the server applied, when the server heard you start and stop talking with the microphone's loudest and quietest levels in between, which functions xAI took, each call's name and how it was answered (started, error…), and any markup that was cut. If Grok doesn't notice you've stopped talking, copy it from there into your issue. It never shows what was said or a call's arguments. GPT-Live calls show there too, with their setup: how long Conduit's briefing was and whether it had a persona and memory, whether it was a call from Hermes, whether Hermes or the plugin built the session and put the briefing and opening into it ("applied" means sent to OpenAI, not that the model followed it; on a ChatGPT plan the briefing goes in as the call's first message and, when it's long, the plugin shortens what Hermes remembers, then the persona, to fit what the plan allows, shown as "cut to fit"), session.started, a briefing or opening Conduit had to send after the start, which side spoke first, and connection drops and error codes. A Classic conversation shows there too: the microphone in use, whether echo cancelling was on, and for each reply whether the microphone stayed open over it, with the loudest level it heard, the level it kept up for the 0.3 s that talking over takes, and the loudest while talking over was off, as in the silent gaps of the reply. If talking over a Classic reply didn't stop it, copy that into your issue. Diagnostics & logs keeps only the last call, until the app restarts, so copy it right after the call. The same steps also go to the iPhone's system log, which keeps them longer; they hold no text there either.

Classic Voice and every live mode but GPT-Live (Gemini, Qwen, Grok and Local Live) close the microphone while the agent talks on the speaker, in the car or over AirPlay (plus a short echo tail), because their microphone would hear the agent and it would keep interrupting itself. Use the Interrupt button there instead (it stays until the reply has finished playing, even when the reply arrived well before); on the CarPlay screen it's Stop, which stops the reply and listens in one tap. In Local Live, Interrupt (CarPlay's Stop and the Watch's orb included) also tells your speech server to stop the reply, so a server that shuts its own microphone while it speaks listens again.

In Classic Voice, when Hermes says it's on something ("Checking your calendar now") before its tools finish, you hear that right away, and the conversation goes back to waiting for the answer. Talking over that line, Interrupt, CarPlay's Stop, or a press of the push to talk button on the phone's voice screen stops it and opens the microphone to add to the request; the work goes on. Talking over the answer itself starts a new turn, as before.

In the car, a phone call, Siri or another app that takes the audio ends a Classic Voice conversation; once the audio comes back, CarPlay listens again on its own.

"Talk over it on the speaker" (in the Gemini Live, Qwen Live, Grok Live and Local sections, and in Settings > Voice > Calls as "Talk over Hermes on the speaker", which is where Classic Voice has it; one setting shared by all of them, off by default) is the experimental way out: the call runs its microphone and speaker on one iOS voice-processing engine, so the agent's own voice is cancelled out of the microphone, and the microphone stays open on every route. If the agent keeps cutting itself off, turn it off. It applies from the next call. Calls from Hermes don't use it: under the phone call iOS kept restarting that engine, which held up the call's voice, so those calls use the default audio and close the microphone while the agent talks on the speaker or in the car.

## Live call style

"Live call style" in Voice settings (shown once a live mode is on, shared by Gemini Live, Qwen Live, Grok Live, GPT-Live and Local Live's agent mode) sets how calls sound, per profile, from the next call:

- **Greet me when a call connects**: the model greets you as soon as the call is live, in one short sentence, then waits. Leave the greeting text empty for one in its own words (Local Live's speech server says a short fixed line, "Hi, I'm listening."), or type your own (one line, up to 200 characters). Off by default: the call stays silent until you speak. Every live mode gets it once per call, never again on a reconnect, on the iPhone and the Apple Watch alike: as the first turn of the call, except in Local Live, where your speech server says it as its answer to the readiness check. GPT-Live needs it: it doesn't speak first from its instructions, so the notifier plugin (0.130.4 and later) leaves the opening to that turn.
- **Tone**: Model default, Relaxed, Neutral or Professional. Model default leaves the model's tone and your Hermes server's voice persona alone; the others add a short style block after the persona that replaces its tone and pace guidance.
- **Backchannels**: on by default. Off tells the model not to say "mm-hmm", "right" and the like while you talk.
- **Your instructions**: your own text for the voice model (its personality, how it words things, what it should know about you), up to 2,000 characters. It is added after Conduit's own instructions in every live mode. Conduit's instructions can't be shortened or replaced, because jobs, approvals and the call's tools depend on them, so where yours disagree, Conduit's come first.
- **What Conduit sends** shows the text Conduit adds to the current live mode's instructions, with the style applied. Memory and personality are shown as placeholders, since they are read when a call starts. With the greeting on, it shows the call's first turn too; for Local Live, the greeting its speech server says when the call connects.

Live calls talk as one assistant with Hermes: Gemini, Qwen, Grok and Local Live say "I'm checking on that" rather than "I'll ask Hermes", and name Hermes only when you ask who's doing the work. GPT-Live still mentions Hermes at most once a call. Each live mode's "Use Hermes personality" makes it talk with this profile's SOUL.md; for Local Live it's under Local > 3. Your fast model, and SOUL.md goes to your fast model's server.

A call in a Bot Chat talks as that bot. Classic speaks with the bot's Hermes voice. A live call uses the bot's profile for its keys, its voice on the host (GPT-Live's and Grok's), its SOUL.md and its memory, and the voice you picked for Gemini, Qwen or GPT-Live while that bot's profile was open, if you picked one; otherwise it uses this profile's pick. Your switches (memory, personality, look-ups, style, billing) stay this profile's, and the call's jobs go to the bot as before. A bot that can't start the call's voice mode, for example one with no key for it, talks as this profile instead, so the call still starts.

Live calls speak your language: the App Language you picked in Settings, or else your iPhone's first language. Every live mode (Gemini, Qwen, Grok, GPT-Live and Local Live's agent mode, on the iPhone, CarPlay, the Apple Watch and calls from Hermes) is told to use it from its first words, a call from Hermes' opening and job results included. Speak another language to it, or ask it to switch, and it keeps to that one for the rest of the call.

## Read replies aloud

The speaker button under a reply reads it aloud. An open Inbox report and a scheduled job's report card in a bot's chat have the same button: it reads the title and the text, not the links. To hear every reply without tapping, turn on Read replies aloud in Settings > Voice > Read Aloud: each reply in the open chat is read as it arrives, whether you typed the message or dictated it, the way a Classic voice turn's reply is spoken, and in the group room you have open each new message from its bots is read in turn, in that bot's voice. A Bot Chat's replies, and a bot workstream's, from the speaker button or as they arrive, are read in its bot's voice too, whichever profile is active. Stop it from the player or the speaker button; the next reply is read again. A reading starts only while Conduit is on screen, then carries on with the phone locked. It never plays during a call or while the microphone is in use. Hermes is told the answer is heard, so it doesn't send a sound file of its own. The speed is Read Aloud's. Its voice is the profile's Speaks with, the one Classic voice speaks with: Read Aloud's Speaking voice row opens that page in any voice mode (On this iPhone, a Hermes speech provider such as OpenAI or ElevenLabs, an OpenAI-compatible service such as fish.audio, or your speech server), with the voice, its model and its key.

If a reading skips part of a reply, Diagnostics & logs (Last connection) shows the last reading's steps under the calls': which voice read it (the iPhone voice with its quality, Hermes speech or a speech server), how many sentences it was split into and how long each was, why each sentence ended (its end of speech, finished without one, or quiet for 8 seconds), route changes, speed changes, interruptions and how playback ended. Copy it right after the reading and paste it into your issue. It never holds the reply's words, and only the last reading is kept, until the app restarts.

## Dictate into the composer

The composer has two buttons on the right of its bottom row: its one mic, and the waveform or Send. The mic does what Chat voice button says, the same with the keyboard up or down (issue 4082). Set to Dictation, the default, it dictates: tap it and the words appear in the draft as you speak, after anything already typed. Nothing is sent until you send it: while you dictate, a wide Stop takes Send's place (and the mic's); tap it to stop. Send comes back once the words are in the draft, so you can read them over or fix them first. With Return sends on, Return stops the dictation too. To talk and send in one go, use Voice message or Voice instead. The waveform button (in the same spot Send takes) opens Voice, and with the keyboard down the round button beside the composer does: a live call is always at the bottom right. On an iPad whose chat has the room, the composer stays expanded and the round call button stays beside it instead, and the row leaves out the waveform button. On a Mac a live call is always in the chat's top bar, where a minimised call shows in gold, and no round button stands beside the composer. Recognition uses Apple's speech recognizer, on the device when the language supports it. Settings > Voice > Dictation picks the engine (Apple, Apple's new model, or Hermes). Voice messages use the same one unless you pick another on the Voice message row there, so dictation can stay on the iPhone while the transcript Hermes reads with each voice message comes from Hermes, or the other way round. In a Bot Chat the mic is that bot's, whichever profile is in use: it does what the bot's profile has under Chat voice button, and with Hermes as the engine the bot's own profile transcribes (dictation and voice messages). Dictation is unavailable while a voice conversation has the microphone. A phone call, Siri, an audio route change or a voice conversation taking the microphone ends dictation, keeping the words so far. With Hermes as the dictation engine, the recording stays on the iPhone until its words are in the draft: an upload that fails on a dropped connection is tried again a few times over about two minutes, and one that still can't go is offered above the composer (in chats and group rooms) with Retry and Delete, after Conduit restarts too. Retry puts the words in the draft of the chat or room you tapped it in. Kept recordings are deleted once two weeks old (the next time Conduit opens or a recording is delivered or deleted), and never backed up.

### Your words and corrections

Settings > Voice > Dictation has your own words (names, product codes, terms, up to 100) and corrections (what speech to text heard, and what you meant, up to 100). Every engine is told your words and each correction's meaning to expect them: Apple's recognizers, Apple's new model, and Hermes' own speech to text, whose provider gets them as its prompt. Then the corrections fix what comes back, whichever engine wrote it: dictation, voice messages' transcripts, Classic voice turns and what live calls write down of what you said. Every live call (Gemini, Qwen, Grok, GPT-Live and Local Live) is told both, so it says and writes your words your way in the jobs it starts. A correction matches whole words, ignoring case; in Chinese, Japanese and Thai it matches anywhere.

When you dictate a message and fix a few words before sending it, "Remember for dictation?" offers those fixes above the composer (in chats and group rooms). Remember keeps them; nothing is learned unless you say yes, and the offer goes away by itself after 20 seconds. Capitalizing a sentence's first word, adding words or punctuation, and rewriting most of the message aren't offered.

With the Conduit plugin on your Hermes (it says so under the lists), the list is kept by that Hermes, one for all its profiles and bots: your iPhone, your iPad and Conduit for desktop share it, and Hermes' own speech to text reads it on every recording and live transcription, from Telegram and the dashboard too. This device keeps a copy for dictating without a connection, and the first time it reaches such a Hermes, what it had on its own is added to that Hermes' list. Without the plugin, each device keeps its own.

## Record a voice message

With Chat voice button set to Voice message (Settings > Appearance, or per profile in Settings > Voice), the mic in a chat's message box records voice messages, with the keyboard up or down; set to Dictation, the default, it types what you say into the message. A chat beside the one on screen (the beside pane, a workstream, a chat window) always dictates, as a voice message goes to the chat on screen. The composer has that one mic, and a live call is always the round button beside it (the waveform at the bottom right while you type; a Mac's is in the chat's top bar). Hold the mic to record and let go to send; slide away from it before letting go to throw the recording away. To keep recording without holding on, slide up onto the lock above the mic: the recording is locked, and lifting your finger no longer sends it. While it's locked the mic is Send, the round button above it pauses the recording (the microphone stops and the time stands still) and resumes it into the same message, and Cancel throws it away. Send works while recording or paused and sends once; the message's length and transcript leave the pauses out. Tapping the mic instead of holding it records until Stop, then lets you listen back before Send, as before. A locked recording ends as any other does when a phone call or Siri takes the microphone or you leave the chat; it isn't a way to record with the phone locked or Conduit in the background.

While Hermes is still replying, a voice message follows the chat's During a response (Settings > Chat), as a typed message does: with Steer or Interrupt what you said goes into the reply as text, without the audio, and with Queue the recording waits its turn. One Conduit heard no words in, or only some of them, always waits its turn with its audio, and so does one with photos or files attached in the message box, which go with it. If you had already opened another chat, it waits its turn in its own chat. The desktop app does the same.

With Hermes as the voice message engine (Settings > Voice > Dictation) and an up-to-date Conduit plugin, a voice message goes as soon as you send it, the way a voice note does in Telegram: the recording goes up once, and Hermes writes the words when it arrives and starts on the reply. The bubble shows the recording right away and its words a moment later. If Hermes can't, the message goes the way it always did. The desktop app does the same.

Once you tap Send you can lock the phone or switch apps: the last words and the send keep going for a while in the background (iOS allows about 30 seconds), and Hermes dictation's upload does too. If Conduit is stopped before the message went (iOS ends it in the background, or you close it), the recording isn't lost: the next time you open that chat it's back, ready to send or throw away, with a line saying why. It's never sent on its own; if the send had already started, the line says to check the chat first, since the message may have gone.

Once you tap Send the message belongs to the chat you recorded it in: opening another chat before it has gone doesn't stop it or move it, and it finishes sending in its own chat. If it can't get there (that chat is on another server or profile than the one now on screen, or the send fails), the message box says so (that it may already have gone, that it wasn't sent, or why it couldn't go when Conduit knows) and the recording waits in its chat, ready to send. If the microphone never started before you left the chat, nothing was recorded and there's nothing to send. On the desktop app the same holds: the message goes to its chat as you click Send, with what Hermes heard in it.
