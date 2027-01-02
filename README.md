# Hermes Conduit

Qwen Live is an independently selectable provider alongside Gemini Live.
See [setup and validation limits](docs/QWEN_LIVE.md).

A native iPhone, iPad and Apple Watch app for [Hermes Agent](https://github.com/NousResearch/hermes-agent). Free, no ads, no tracking.

[![App Store](https://img.shields.io/badge/App_Store-Hermes_Conduit-blue)](https://apps.apple.com/us/app/hermes-conduit/id6790977764)
[![TestFlight](https://img.shields.io/badge/TestFlight-Beta-blue)](https://testflight.apple.com/join/gcF9BBJ3)
[![Website](https://img.shields.io/badge/Website-hermesconduit.app-blue)](https://hermesconduit.app)
[![Desktop](https://img.shields.io/badge/Desktop-Mac_%C2%B7_Windows_%C2%B7_Linux-blue)](https://github.com/kaishi00/hermes-conduit-desktop)
[![Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/agrias)

## See it in action

<table>
  <tr>
    <td align="center" valign="top"><img src="docs/media/voice.webp" width="200" alt="A live voice call: Hermes answers, its waveform moving"></td>
    <td align="center" valign="top"><img src="docs/media/watch-speaking.webp" width="200" alt="A live voice call on Apple Watch while Hermes speaks"></td>
    <td align="center" valign="top"><img src="docs/media/watch-approval.webp" width="200" alt="The Watch asking to approve a command, with Approve once"></td>
  </tr>
  <tr>
    <td align="center">Talk to Hermes live, and talk over it</td>
    <td align="center">Call from your wrist</td>
    <td align="center">Approve a command on the Watch</td>
  </tr>
</table>

More on [hermesconduit.app](https://hermesconduit.app): [live voice](https://hermesconduit.app/voice/), [Apple Watch](https://hermesconduit.app/watch/), [CarPlay](https://hermesconduit.app/carplay/), [Multiplayer](https://hermesconduit.app/multiplayer/) (your bots and a friend's in one room, set up in Settings > Multiplayer) and [privacy](https://hermesconduit.app/privacy/).

On a computer? [Conduit for desktop](https://github.com/kaishi00/hermes-conduit-desktop) brings the same chats, bots and group chats to Mac, Windows and Linux, on its own or paired with this app.

Want new features sooner? The [TestFlight beta](https://testflight.apple.com/join/gcF9BBJ3) gets newer builds before they reach the App Store.

## What it does

Conduit is a touch-first app for your own Hermes agent on iPhone, iPad and Apple Watch, with CarPlay, widgets and Live Activities. It signs in to the Hermes dashboard you run, so your sessions, profiles, bots, tools and scheduled jobs are the same ones you use on desktop. Start a conversation on desktop and pick it up on your phone: the session list is the same because it is the same database.

The app works with any Hermes dashboard on its own. The free [Hermes Conduit Notifier](https://github.com/kaishi00/hermes-conduit-notifier) plugin on your host adds notifications, live voice, Apple Watch calls, rich cards and the phone features below.

**New to workstreams?** [Understanding Bot Mode](docs/UNDERSTANDING_BOT_MODE.md) explains what they are, how they differ from Hermes' own delegation, and when to use which.

## Features

**Chat**

- Streaming replies with Markdown, highlighted code, math (inline `$…$` and `\(…\)`, blocks `$$…$$` and `\[…\]`), Mermaid diagrams and task lists
- Thinking, tool calls and each turn's steps, shown live or folded away; delegated-agent progress
- Map, place, travel, media, contact and info cards that Hermes draws in the chat, and diff cards for the changes it shows you (a review, a commit, a config): files with their +added −removed counts in the chat, and a sheet with every file's colored lines, line numbers and changed words, and review cards for options easier to see than describe: tap one in the chat, or mark several Approve, Change or Skip with notes, at phone, tablet or desktop width, round after round
- HTML pages Hermes draws with `::preview` (charts, small dashboards) show in the reply up to 900 points tall, their foot fading when there's more; tap one to open it full screen, where you can touch and scroll it, or tap Interact to use its controls in the reply; while it is interactive the page takes touches and scrolls itself, and Done returns it to a static card. A page's `window.hermes.send` answers `undelivered`: Conduit doesn't send prompts from a page
- HTML Hermes writes in a reply draws too: a page (a chart, a small mockup) shows as a card like a `::preview` page, a `<details>` folds its text away behind its summary, and `<mark>`, `<kbd>`, `<sub>`, `<sup>` and a colored `<span>` style the words; HTML in a code block stays code
- Answer Hermes' questions with a tap, or in a short form when it needs several details: fill in what you know and leave the rest blank
- Attach photos, camera shots, videos recorded on the spot and any file, or drag them onto a chat (Finder on a Mac, Files on an iPad), and tap one to preview it before you send; audio files and videos reach a model that hears and sees them, such as GPT-6.3 Astra, as the clip itself (Hermes 1.0.4+); a long paste becomes a text attachment you can open, edit or put back as text (one over 50,000 characters stays an attachment); quote a message, react to it, copy it
- Several pictures in one message show as one mosaic (two side by side, three as one wide over two, four as 2 × 2, "+N" past four); open a picture full screen and swipe through the chat's pictures (or Artifacts' or a folder's), or jump with the strip of thumbnails along the bottom or the grid of all of them: pinch or double-tap to zoom, swipe down to close, share or save
- Steer, queue or stop a running turn; context meter with each chat's tokens and cost, whether its prompt cache is still warm, a Compress Now button, and your providers' plan limits (a dot on the ring when the chat's provider runs low); each reply's speed in tokens per second, and which provider OpenRouter or another router sent it to, if you turn them on; slash commands
- Branch, pin (in the order you set), archive and delete sessions; mark a chat Done (or ask your agent to) so it dims with a check, with In progress and Done filters in Chats, and sources such as Telegram or iMessage hidden from Chats per profile (Filter > Sources > Show in Chats), the same marks on every device (plugin 0.183+); a chat read on one device reads as read on your others and on Conduit for desktop; chat categories you make (Home, Work), across every bot on a dashboard and, with Combine Dashboards and All, every combined dashboard (each chat filed on its own): once a chat is filed, each category is a heading under Pinned, its chats newest first, a folded one still showing an unread reply or an approval waiting, every chat active today, filed or not, above the headings, and older chats in none by day under them, synced across your devices and Conduit for desktop; project chats, with a dot on a project that holds an unread reply, and a project's page gathering every profile's chats in its folder with a filter by profile; pin notes, files (Camera, Photo Library or Files) and links to a project's page, kept on the Hermes host in the project's folder and shown on Conduit for desktop too, so every new chat in the project starts with your notes and a list of the rest (plugin with the `project-pins` capability); make a project from the Projects heading's +, from a new or an existing folder on the Hermes host; order projects by recent activity, by name or in your own order (drag one, or Move Earlier or Later) from the Projects heading's sort button, synced across your devices and Conduit for desktop; Artifacts browser for every file and page Hermes made, with a video's first frame and a PDF's first page in the list (up to 16 MB; larger or unreadable files keep their glyph), Markdown files opening in the app's reader with their source a tap away, eligible original text files editable there and from chat file cards (with the workspace plugin), a Markdown file with a formatting bar (headings, bold, italic, links, lists, tables) and a live preview, and config contents hidden until revealed with confirmation before replacement, Save to Files on a long-press of a file there or of a file in a chat (and in the reader's menu), and Saved for the ones worth keeping, each with an optional note, kept on the Hermes host, most files with a copy so they still open after their chat is gone (not one over 200 MB, past the 2 GB of copies, a secret the Folder hides, a file on an SSH profile, or one outside a hosted install's folder) (plugin 0.177+)
- Browse the chat's folder and your projects' folders beside Artifacts: preview and edit files (a CSV or TSV opens as a table to filter and sort, there, in Artifacts and from a chat's files), search names and contents, make, rename, move and delete files, upload from the phone, and tap a file or folder path, or a link to a file, in a reply to open it (the folder's search and changes need the plugin); move a chat, a Bot Chat included, to another folder on the host from its ⋯ menu (Change Folder…), and set the folder a bot's chats and workstreams start in with Edit Bot's Default working directory
- Tidy Artifacts one at a time or several at once: Remove from Artifacts takes a file, page or link out of the lists and leaves the file alone (Show Removed lists it again, with Put Back), and Delete from Host deletes the files themselves after listing each one; copies you saved stay (needs the plugin)
- Live Pages: small apps Hermes publishes and keeps updating on the host, like Claude's artifacts (a habit tracker, a checklist, a calculator). A reply shows one as a card you can touch in place or open full screen; Artifacts' Live Pages chip, or a Live Pages tab (Settings > Appearance > Tabs), lists them as a gallery or a compact list (the switch is kept on the phone) with search and Delete on a long-press; full screen has every version (an older one, or the one a reply named, read-only), Share for the HTML file and Reload; a page Hermes made as a deck plays as slides with Present slides (what you enter while it plays isn't kept), and Create presentation drafts the request for one ([how](docs/LIVE_PRESENTATIONS.md)). A page can save entries on the Hermes host through `window.hermes.storage` so they’re available on your other devices. A page that doesn’t use storage won’t remember your entries. Pages can’t send Hermes a prompt (plugin with `pages`). A tap in a page can open a file from your Artifacts in Conduit's viewer, to read, save or share; the page never sees what's in it (plugin with `artifact-file`). Keep as Live Page under a card Hermes wrote in a reply keeps that card as one: its live values are asked again when you open it, and what you set in it stays (plugin with `card-pages`)
- Saved chats open instantly, and you can type while Conduit reconnects

**Voice**

- Live voice calls with Gemini Live, Qwen Live, GPT-Live (ChatGPT subscription, API key or Nous credits), Grok Live, or Local Live on your own speech server, with echo cancellation and talking over Hermes
- Start, check and cancel Hermes jobs by voice; results come back into the call
- Ask a call what's new in your Inbox feeds, in the car too, or on the Watch with Gemini, Qwen or Grok: it lists the unread reports, critical first, and reads the one you pick, which then counts as read
- Phone GPT-Live can read relevant Hermes memory automatically after a user turn when memory sharing is on. See [automatic memory and its limits](docs/VOICE_SETTINGS.md#automatic-hermes-memory-in-gpt-live).
- Show a call what you're looking at: take a photo mid-call and it joins the call's chat for Hermes; Gemini Live and Qwen Live see it themselves (except Qwen on a Bailian Token Plan, which hears it's on the chat), and the other modes pass your questions about it to Hermes
- Calls stay with their chat, keep going with the screen locked, shrink to a bar while you read, and are saved as chats you can resume
- Hermes calls you: a CallKit call when a job is done, Hermes needs you, or a check you scheduled is due, on the phone or the Watch, with a ringtone you pick for every bot or for each one, an Answer automatically option per bot for hands-free calls, and a Start on the speaker switch; you can call a bot too, by saying "Call Furina in Conduit" to Siri (locked as well) or from the Phone app's Recents
- Classic voice and dictation with on-device, Apple, Hermes or your own speech-to-text, spoken Stop and End, wake phrases, and Read Aloud for any reply, Inbox report or scheduled job's report, or for every reply as it arrives
- Apple Watch app that calls on its own, CarPlay, Siri and the Action Button; New Chat, in Shortcuts, Control Center, the Lock Screen and for the Action Button, opens Conduit on a fresh chat with the keyboard up (Voice Message opens one with a voice message already recording, and Talk starts a voice conversation), and a `conduit://new?text=…` link from another app or automation opens one with text ready (with `send=1`, Conduit shows the text and sends it on one tap; text over 2,000 characters waits in the composer instead); Watch and Siri calls can start on a profile you pick, whichever one the iPhone has open, the Watch lists up to eight bots with their pictures, the dashboard open on the iPhone's and, with Combine Dashboards, those of the other combined dashboards (connected beside it, or able to sign in on their own, with Conduit in your pocket too), and calls any of those where they are, with no switch, and with Combine Dashboards Siri's calls reach every combined dashboard's profiles, starting in place on one kept connected for live voice and switching there otherwise
- Your chats in Spotlight and Siri: search a chat or Bot Chat by title from the Home Screen, say "Open Trip planning in Conduit" or "Ask Furina in Conduit", and pick a chat in the Send to Hermes action (only titles of the pinned and recent chats the widget offers are indexed, on the phone)

**Tasks, bots and groups**

- Tasks board for Hermes' Kanban tasks
- Dots on the tabs: gold on Bots, Sessions and Pinned Bot while something there is unread, amber while a chat (or the pinned bot's chat or workstreams), or in Tasks a blocked task, waits on you. They stay until you've read the reply, answered, or moved the task out of Blocked. A chat read on one device reads on your others and in Conduit for desktop too, and so do a Bot Chat and a group chat your Hermes hosts, with plugin 0.358+
- Places, a tab that's always there: Studio's newest film as a poster with what it waits on, Pulse's newest cards, your newest pictures and files in Artifacts, the Inbox and Live Pages, each opening with a tap (a place your Hermes doesn't have stays out, and an empty one is a single row)
- Bots Home, the first tab (Settings > Appearance > Tabs reorders the tabs, hides Bots or Tasks, adds Pinned Bot, Pulse, Artifacts, Inbox, Live Pages, Studio or [Code](docs/CODE_IOS.md) as tabs of their own, up to five, and Conduit opens on whichever comes first; Pinned Bot opens a bot you pick per dashboard—or from its menu on Bots Home—straight into its Bot Chat): your bots as portraits on a grid, four across from five bots, with their whole names (one with no picture of its own wears one of twelve starter faces, in its own color), or as a list (the switch beside search, kept on the phone: each bot's face, name, when it last talked and what it's doing now or its newest message, with a count when something needs you, and a lone bot's work under its row, what needs you first), the pinned ones, when only some are, in a row of their own above the rest, each opening its Bot Chat, a gold dot on a bot's face while its Bot Chat has a reply you haven't seen, and on a group chat's with messages since you last looked (touch and hold one for Info, its overview, and the rest of its menu) (one bot gets a large portrait, a field to message it, its last reply and its work; two sit large side by side with their last replies), dragged into your own order or dropped on each other to start a room, their faces flying into it, filed under categories you make (Home, Business: a heading each that folds, still showing what waits on you, and the same categories Hermes Desktop shows), the group chats as small portraits under them (and in Chats under Pinned and Today, where one with new messages wears a dot, unless hidden in Settings > Appearance > Group Chats), each with its own menu and dragged into your own order too (a room linked with other people's Conduits wears a two-people mark and draws their agents as they do; one someone else hosts sits after yours, with Delete once it's over), with an overview of its chat, work, artifacts and Holds (what it told the bot directory it has, keeps or can get, so your other bots know to ask it; titles and places only, never contents, with who can find each entry, set per category in Settings > Bot directory, plugin 0.219+), and its screen on a Linux host (watch the bot's desktop, pinch to zoom in or open it full screen and turn the phone sideways, take over for a sign-in, install it from the phone), also from the ⋯ menu of any chat on that profile; Bots and their Bot Chats, with each bot's model, skills, tools and MCP servers, pictures Hermes or Apple's Image Playground can generate or a GIF, a short video or a still brought to life that moves on its portrait, and @mentions that bring another bot in; gateway-hosted group chats with @mentions, files (sent as Hermes' own room attachments on Hermes 0.22.6 or later, so a bot without vision still sees a picture, or else through the plugin, as in a room linked with other people's Conduits; pictures shown and files opened as in a chat, with plugin pictures from 0.142 and other plugin files from 0.143, and in a room someone else hosts with 0.149, which carries them to your host) and approvals, a purpose and shared notes, bots added to a room or taken out of it in Group Settings (Hermes 1.0 or later; one added reads the purpose, notes and recent messages first, and the room says who joined or left), who answers a message that names nobody (everyone, a lead bot, or picked automatically, with the model that picks) and Continue at the turn limit, bots that start work from the room and bring the result back there, and a pill per bot under the title saying whether it replied, passed or is responding, with a crown on the lead's
- Workstreams: a bot's longer jobs run in chats of their own. A bar over the message box in the bot's chat lists them by name, what needs you and what's running first, then the last finished, so you open one and talk in it directly. The Chats search finds them too, by name or by what was said. [How they work, and how they differ from delegation](docs/UNDERSTANDING_BOT_MODE.md)
- Guest Classic calls: pick a shared bot, tap Call and confirm. With a compatible plugin and local speech support, speech stays on the device. The bot gets the words as chat messages, which the person running it can read even in Private chats.
- Guest Live calls: where the owner turns them on for a bot, a guest can talk to it live with GPT-Live. The owner's Hermes makes the call on its own OpenAI API key, which never reaches the guest, and ends it when access is taken back.
- Phone data for guests: with a compatible plugin, a guest can let a bot shared with them read their own calendar, Apple Reminders and location, to answer what they ask it. Off until they turn it on, read only, and it says first where the data goes.
- Guests: share bots with people who have no Hermes of their own (family, friends). Share with a guest, in a bot's menu or Settings > Multiplayer > Guests, shows a code good for one join in the next 24 hours; on their phone, a fresh Conduit's Join as guest scans it and opens only those bots, with chats, pictures, files, voice messages, the bot's cards and pictures, notifications they turn on in Settings, reminders they ask a bot for (theirs alone, on their own devices; plugin with `reminders`), "Ask Furina in Conduit" to Siri, sharing a photo, link or text to a bot from another app, approvals of what they started, and Retry or Check again when a reply is cut off. Each guest is Shared (one bot for you both: you see each other's chats) or Private (their own chats, kept out of your Chats list), with a daily limit, Always allowed answers you can clear, their devices, and Can run commands and schedule jobs, off by default. Revoke signs their devices out at once. Both ends reach the rooms mailbox outward, so your Hermes stays closed (plugin with the `guests` capability)
- Scheduled jobs: review runs, run now, edit (scripts, script-only runs, change monitors, skills and continuity included), pin a model and reasoning, mute their notifications, delete
- Pulse (beta): once you turn it on, Hermes brings things up on its own (a morning brief, follow-ups on what you said you'd do, deadlines and birthdays) as cards you can act on, rate or put off, and learns what's worth raising

**Your phone, if you allow it**

Each is off until you turn it on, and goes only to your own Hermes host, encrypted end to end. The keys are agreed over your dashboard connection, so use HTTPS or a private tunnel such as Tailscale to keep anyone on the network from stepping into that exchange:

- Location and place rules, travel times, directions and navigation
- Calendar and reminders, with each change asked first unless you allow adds
- Apple Health data
- Focus and phone status, alarms and timers, and contacts you pick, which Hermes can ask to add to or change
- Shortcuts you list, which Hermes can ask to run, with what each gives back
- Photos Hermes can search by descriptions made on your iPhone; a photo itself goes only when you tap Send on its card, and pictures from a chat save to a Hermes album
- Ask Hermes about what's on your screen, or send anything from Shortcuts or the share sheet; from the share sheet (a note, a page, a picture), chat about it, have Hermes sort it out into calendar events and reminders, or have it remember what matters

**Notifications and control**

- Approve tools and answer questions straight from a notification, end-to-end encrypted between your host and your phone: touch and hold an approval to see the command, then Approve (after unlocking) or Reject without opening Conduit (notifier 0.216 or later; Approve needs end-to-end encryption and Full previews, Reject only otherwise). With end-to-end encryption, a confirmation Hermes shows has Approve and Reject too (the newest notifier; Approve needs Full previews), and both also work from the notification on a paired Apple Watch
- Notifications say where they come from: the chat, and the project, scheduled job or workstream it belongs to (Chat names, the default, and Full previews)
- Conduit Mark is the new black-and-gold app icon. On iPhone and iPad, iOS treats the previous default and an explicit choice of Dark alike, so both switch to Mark. To bring back the original artwork, choose **Settings > Appearance > App icon > Dark**. Light stays selected if you chose it. Desktop keeps saved icon choices; Apple Watch uses Mark.
- A number on the app icon for the chats waiting on you, the ones Unread in Chats and Needs you list and the bots and group chats with a dot on Bots Home: unread replies and approvals or questions, or in Settings > Notifications > Badge only the approvals and questions, or those and what Pulse brought up that's urgent, due today or overdue (plugin 0.356+), kept current while Conduit is closed
- Live Activities on the Lock Screen and in the Dynamic Island while a reply runs
- A configurable [Live Pages widget](docs/WIDGETS.md#live-pages) in three sizes. Pin a page or follow recent updates, choose a color and which details to show, and tap to open the interactive page.
- Home Screen widgets in three sizes to resume a chat, start one or talk in one tap, a Bots widget with your bots' faces (up to sixteen), each opening its Bot Chat in one tap, and a Pulse widget whose cards you can mark done, put off or send to Hermes without opening Conduit (its small size, with Done and Not now, is made for Apple HomeView too, not yet tried on one), a Plan limits widget with how much of your subscription's limits you've used and when they reset, an Inbox widget with your feeds' unread reports, newest first, each opening its report, and a Needs you widget with how many approvals, questions and workstreams wait on you, opening the Needs you list
- Provider, model and reasoning effort switching mid-conversation (a model that declares its reasoning levels to Hermes offers only those)
- Connect model providers in Settings > Models & providers: sign in, paste an API key once for every profile (or give one profile its own), or add your own OpenAI-compatible server. Keys stay on your Hermes host and are never shown again. Each provider shows its logo, and one that reports a quota (a subscription sign-in, OpenRouter, OpenCode Go) shows how much is left and when it resets, there and in every model list
- Pick the helper models Hermes runs smaller jobs on (chat titles, compaction, reading images, the background review Hermes runs every few turns, with its switch and the memory and skill intervals that decide when, the group router that picks who answers in group chats set to pick automatically, set on the main bot and linked from Group Settings, Conduit predictions and the rest) in Settings > Models & providers > Helper models, and the order a provider's keys take turns in on its page
- Multiple dashboards and profiles, each with its own credentials and settings (touch and hold one in Settings > Saved Dashboards to rename it; one reached by an IP address takes its Hermes' name, its main bot's or else its computer's, until you do, and keeps its address until its plugin says that name. Saved Dashboards can ask which dashboard to open each time Conduit launches, and Combine Dashboards connects the ones you switch on when Conduit opens, up to four at a time, and keeps them connected while you use another, so switching between them is quick (one that needs you to sign in waits until you open it, and Saved Dashboards and the dashboard menu say how each one is, trying one that can't connect again; if the one you open can't be reached, Conduit opens another of them that can, and Needs you, the Chats list and Bots Home show what waits on you, the newest chats (Filter > Dashboards narrows them to one or several, and tapping another dashboard's profile in Chats' profile row lists that profile's chats there without switching, and in Tasks' shows its board and that profile's scheduled jobs) and the bots in each of them, marked with its name's first letter on its color (a number where two names start alike, and every badge its number should one of those match another's first character), Artifacts lists each one's with a chip per dashboard, and Pulse has a chip for each); the launch list shows them as one choice); rename a profile or change its photo (a GIF, a short video or a still brought to life moves, or make one with Image Playground) and glow in Settings > Profiles; touch and hold a profile in the profile row for its name and model, its overview and Move Earlier or Move Later, or drag it to another place in the row (the order Settings > Profiles keeps, or the group's when dashboards are combined); edit a profile's personality, its SOUL.md, in Settings > Edit profile, on the same page Edit Bot opens; All in the profile row lists every profile's chats together, newest first with each row's profile picture, or grouped by profile with each profile's pinned chats and five newest until Show more, and Projects then lists every profile's projects, each naming the profiles that have it
- Skills & tools: skills (each one's switch and its lock, which keeps Hermes from changing it, and Hermes' skill hub to search and install from, with its security scan), tools, connectors (apps such as Gmail or Slack signed in through Nous Portal, and MCP servers you can add from Hermes' catalog or by hand, with an address or a command and a token or an OAuth sign-in, then test and edit, by form or as JSON) and plugins (Hermes' plugin catalog to browse by tier and category, with pictures, and each plugin's own settings), with one Check for Updates for hub skills (updated together) and plugins (you pick which), plus Hermes settings and gateway logs
- Native OAuth sign-in through your dashboard, QR code and setup links, Cloudflare Access service tokens
- Pair a Computer (Settings > Connection): scan the code Conduit for desktop (Mac, Windows or Linux) shows, and the phone sends that computer its saved passwords or session tokens, with a Cloudflare Access service token or extra headers a dashboard needs, sealed so only that computer can read them; both screens then show the same four words to check. A sign-in through a browser stays on the phone, so that computer signs in itself
- Conduit for desktop (Settings > Server & help): what it is, whether it has used this Hermes, its download link to send to your computer, and Pair a Computer. Chats offers it once, under the last chat, only where it hasn't used this Hermes and this phone never paired a computer, after Conduit has been used on three days (plugin 0.207, which notes which Conduit apps reach a host); sharing the link or closing the card retires it
- Sign In from Your Computer: on a new phone, scan the code Conduit for desktop shows under Settings > Conduit on iPhone (with the Camera, or Scan Code on the sign-in screen). Once both screens show the same four words, the computer sends the dashboards you pick, sealed so only this phone can read them, and each one asks before it signs in
- Two chats side by side in a wide window on an iPad or a Mac: touch and hold a chat in the list and pick Open Beside, and the chat you were in stays in a pane next to it, its reply still streaming; Swap in the pane's header trades the two, so either is one tap from the message box, and Open in New Window there gives the chat a window of its own, which opens on its chat again after you quit and reopen Conduit; you can write a quick message in either without swapping
- Keyboard shortcuts on an iPad or a Mac: ⌘N for a new chat, ⌘1 to ⌘5 for the tabs, in the order you gave them, ⌘, for Settings, ⌘F to search, ⌘Return to send, ⌘. to stop a reply, ⌘+ and ⌘− for the chat's text size, and ⌘/ for the full list. On a Mac a chat or room opens ready to type, and ⌘V pastes into its message box after a click in the conversation
- Face ID or Touch ID lock, credentials in the Keychain
- Available in English, French, German, Indonesian, Italian, Japanese, Korean, Polish, Portuguese (Brazil), Russian, Simplified Chinese, Spanish, Traditional Chinese and Turkish

## Requirements

- iPhone or iPad on iOS 18 or later; Apple Watch app on watchOS 10 or later (calls from the Watch need watchOS 11 or later, and some other features need newer versions)
- A running Hermes Agent with its web app on: the gateway's Webapp, or the older `hermes dashboard` (Conduit uses port 9119 in the examples below)

## Connecting

**If Hermes is already running, that's all you need.** Conduit talks to the web app that comes with Hermes: the gateway's own Webapp, which Hermes Desktop's browser version also uses, or the older standalone `hermes dashboard` (port 9119), which still works. Nous is retiring the standalone dashboard: `hermes gateway migrate --backends --apply` moves one onto the gateway at the same address (`--apply --dry-run` shows the plan first), so nothing changes in Conduit. In Docker it changes nothing: follow [Hermes' Docker guide](https://hermes-agent.nousresearch.com/docs/user-guide/docker) instead. There is no Conduit server or container to install. The [companion plugin](#notifications-voice-and-phone-features) is optional but unlocks notifications, live voice and the phone features, and it installs with one command.

You need three things from your Hermes host: the dashboard running with a username and password, a way for your phone to reach it, and the address to type into Conduit. Your Hermes agent can set all of that up for you.

### The easy way: ask Hermes

1. Install [Tailscale](https://tailscale.com/download) on your iPhone or iPad and sign in. It's free, and it lets your phone reach Hermes securely from anywhere without opening anything to the internet.
2. Copy the prompt below and send it to your Hermes agent wherever you normally talk to it: Telegram, Discord, the terminal, or the Chat page of the Hermes dashboard.
3. Hermes replies with an address, a username and a password, plus a sign-in link. Tap the link on your phone, or open Conduit and type the details in. If Hermes shows a QR code, tap **Scan Code** on Conduit's sign-in screen.

```text
I want to use the Hermes Conduit app on my iPhone to talk to you. Conduit signs in to Hermes' web app, which the gateway serves itself when `webapp.enabled` is on in config.yaml (an older standalone `hermes dashboard` works too). Please set everything up and then tell me what to enter in the app.

1. Check whether the gateway already serves its web app (`hermes webapp --status`) or a standalone `hermes dashboard` is running, and which port it uses. If neither, turn the web app on in the gateway (`hermes config set webapp.enabled true`, `webapp.host` 127.0.0.1 and `webapp.port` 9119, then restart the gateway), and make sure the gateway starts again after a reboot. Don't start a separate `hermes dashboard` beside it.
2. Make sure the dashboard requires a sign-in. Never turn authentication off. If no username and password are set up yet, create them (HERMES_DASHBOARD_BASIC_AUTH_USERNAME and HERMES_DASHBOARD_BASIC_AUTH_PASSWORD in the Hermes .env file), and set HERMES_DASHBOARD_BASIC_AUTH_SECRET to a long random value so I stay signed in when the dashboard restarts.
3. Set up remote access with Tailscale Serve: check that Tailscale is installed and signed in on this machine, then run `tailscale serve --bg 9119` (with the web app's real port) and set webapp.public_url in config.yaml (dashboard.public_url for a standalone `hermes dashboard`) to the https://<machine>.<tailnet>.ts.net address that Serve gives you. If it only listens on 127.0.0.1, leave it that way. Never open its port to the internet.
4. Install the Conduit companion plugin: `hermes plugins install kaishi00/hermes-conduit-notifier --enable`
5. If something needs me (installing or signing in to Tailscale, turning on HTTPS certificates for my tailnet, or a step on the host because you run inside a Docker container or on a NAS and can't make the change yourself), stop and tell me exactly what to do or which commands to run, then continue once I've done it.
6. When it's ready, tell me the address to enter in Conduit, the username and the password. Also make me a sign-in link: conduit://connect?url=ADDRESS&username=USERNAME&password=PASSWORD with each value percent-encoded and the full https:// address, never localhost. If we're talking in a terminal, show the link as a QR code there so the password stays out of chat history.
7. Last, restart the gateway (and a standalone dashboard, if there is one) so the plugin and the new settings load. Do this only after you've sent me everything from step 6, because the restart may end this conversation.
```

Only using Conduit at home on the same Wi-Fi? You can skip Tailscale: replace step 3 with "Make the dashboard reachable from other devices on my local network and tell me this machine's local IP address and the dashboard port." That address only works at home.

Conduit also has this built in: on the sign-in screen, **Need help connecting?** walks through the same questions and gives you a ready-to-copy prompt for each step.

### Hermes in Docker or on a NAS

Conduit works the same when Hermes runs in a container: all it needs is the web app. The differences:

- **Turn the web app on.** The image ships it built: set `webapp.enabled: true`, `webapp.host: 0.0.0.0` and `webapp.port: 9119` in the mounted `config.yaml` (or `docker exec hermes hermes config set webapp.enabled true` and so on), publish the port (`-p 9119:9119`) and restart the container. An older setup that runs the image's dashboard (`HERMES_DASHBOARD=1`, or a Compose `dashboard` service) still works; Hermes' Docker guide has the steps to move it onto the gateway. If you can open Hermes in a browser already, this part is done.
- **Sign-in comes from the container's environment.** Inside a container the web app listens on all interfaces, so Hermes refuses to start it without a sign-in. Set `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`, `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` and `HERMES_DASHBOARD_BASIC_AUTH_SECRET` on the container (or in the `.env` file in its data folder).
- **Tailscale goes on the NAS, not in the container.** Synology, QNAP, Unraid and TrueNAS all have a Tailscale app. Install it, sign in, then run `tailscale serve --bg 9119` on the NAS and set `webapp.public_url` in the mounted `config.yaml` to the `https://….ts.net` address it prints (`dashboard.public_url` instead, if the container still runs the standalone dashboard). The agent inside the container can't do this part, so the prompt above asks it to tell you the steps.
- **Install the plugin from the host.** `docker exec -it hermes hermes plugins install kaishi00/hermes-conduit-notifier --enable`, then `docker restart hermes`. Plugins live in the data volume (`/opt/data`), so they survive image updates.

A minimal example. First turn the web app on in `~/.hermes/config.yaml`, the folder the container mounts:

```yaml
webapp:
  enabled: true
  host: 0.0.0.0
  port: 9119
```

Then start the container (pick your own username and password; the secret can be any long random string, such as the output of `openssl rand -base64 32`):

```sh
docker run -d --name hermes --restart unless-stopped \
  -v ~/.hermes:/opt/data \
  -p 9119:9119 \
  -e HERMES_DASHBOARD_BASIC_AUTH_USERNAME=me \
  -e HERMES_DASHBOARD_BASIC_AUTH_PASSWORD='a-strong-password' \
  -e HERMES_DASHBOARD_BASIC_AUTH_SECRET='a-long-random-string' \
  nousresearch/hermes-agent gateway run
```

On your home network the address is then `http://<nas-ip>:9119`; through Tailscale Serve it is the `https://….ts.net` address. See Hermes' [Docker guide](https://hermes-agent.nousresearch.com/docs/user-guide/docker) for the full set of options.

### Setting it up by hand

1. **Give the web app a sign-in.** Add these to `~/.hermes/.env` (the secret keeps you signed in across restarts):
   ```sh
   HERMES_DASHBOARD_BASIC_AUTH_USERNAME=me
   HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=a-strong-password
   HERMES_DASHBOARD_BASIC_AUTH_SECRET=a-long-random-string
   ```
2. **Turn on the gateway's web app** on port 9119: `hermes config set webapp.enabled true` and `hermes config set webapp.port 9119`.
3. **Choose how your phone reaches it.**
   - **Tailscale Serve (recommended).** Keep the web app on this machine only (`hermes config set webapp.host 127.0.0.1`), run `tailscale serve --bg 9119`, and set `webapp.public_url` to the `https://<machine>.<tailnet>.ts.net` address Serve prints (Hermes needs this to keep the sign-in on for Tailscale visitors). Install Tailscale on the phone with the same account. The address for Conduit is that `https://….ts.net` URL.
   - **Same network only.** Set `webapp.host` to `0.0.0.0`. The address is `http://<server-ip>:9119`. The web app then listens on every network this machine is on, so on a machine with a public address block port 9119 in its firewall except for your home network.
   - **Your own domain or reverse proxy.** Keep `webapp.host` at `127.0.0.1`, point the proxy at `http://127.0.0.1:9119` and set `webapp.public_url` to your HTTPS address.
4. **Keep the gateway running** as a service (`hermes gateway install`) and restart it after these changes (`hermes gateway restart`). The web app is part of the gateway, so there's nothing else to keep running.
5. **Sign in.** Open Conduit, enter the address and sign in with the username and password from step 1.
6. **Add the plugin** as described in [Notifications, voice and phone features](#notifications-voice-and-phone-features), or from **Settings > Conduit plugin** once you're signed in.

**Note:** Conduit connects to Hermes' own web app, not the separate Hermes WebUI project. Without `webapp.port` the gateway serves it on port 9120. An older standalone `hermes dashboard` (port 9119 by default) works too, and `hermes gateway migrate --backends --apply` moves it onto the gateway at the same address. Bot Chats in other profiles need a gateway that serves several profiles (`gateway.multiplex_profiles`, on by default on recent Hermes) or the standalone dashboard.

**On Hermes Cloud?** Tap **Hermes Cloud** under the address field, sign in with your Nous account in the browser, and pick an agent from the list: there's no address to type and no sign-in per agent. Conduit signs in to Nous Portal the way Hermes Desktop does (the portal's consent page names Hermes Desktop) and asks the portal for each agent's sign-in; **Sign out of Hermes Cloud** is on the same list. A typed Cloud address works too, and signs in with Hermes Cloud when it's one of your agents. Nous replaced each Cloud agent's dashboard with its web app on December 6, at a new address; if a saved agent stopped connecting, pick it from the list again, or put its new address in **Settings > Connection > Edit Connection**. Your chats, bots and settings stay as they are.

Plain HTTP works without asking on your own network: private IPv4 addresses (`10.x`, `172.16-31.x`, `192.168.x`), private and link-local IPv6 addresses (`fc00::/7`, `fe80::/10`), and Tailscale (MagicDNS `.ts.net` domains, `100.64.0.0/10` and `fd7a:115c:a1e0::/48` tailnet IPs, whose traffic is already WireGuard-encrypted). Any other IP address, or a `.local` name, can still be used over plain HTTP: the sign-in screen offers **Use HTTP Anyway…** and warns once that your password and chats would cross the network unencrypted. Other domain names need HTTPS.

Conduit only needs Tailscale Serve, which shares the web app with devices on your own tailnet. It doesn't need Tailscale SSH, so leave that off unless you use it for something else, and keep Tailscale updated on every device, including older ones like an iPad or Apple TV. Tailscale posts fixes on its [security bulletins](https://tailscale.com/security-bulletins) page.

If the dashboard is behind Cloudflare Access, enable the optional service token on the login screen or in Settings > Connection (the first row, under your profile name). Conduit stores the client secret in Keychain (scoped to the gateway origin), and injects both Access headers into native authentication requests, WebSocket handshakes, and all in-page WebKit fetches via a document-start user script. Credentials are bound to the gateway URL and cleared when switching to a different host.

If the dashboard is behind a reverse proxy that checks a header (Pangolin, Traefik forward-auth, nginx), add the header under Extra headers on the login screen or in Settings > Connection. For a proxy that needs `Authorization: Basic` on every request (Pangolin's header auth, Caddy's `basic_auth`, nginx's `auth_basic`), add it there as `Authorization` and sign in to Hermes with a password, or set `HERMES_DASHBOARD_SESSION_TOKEN` on the Hermes host and Conduit asks for that token: it goes in Hermes' own `X-Hermes-Session-Token` header, so the two don't collide. A sign-in through the system browser can't be used behind such a proxy, because Hermes takes its tokens only in `Authorization`.

If the proxy asks for a client certificate (mTLS: Caddy's or nginx's client auth, Traefik's mTLS, a company gateway), choose its `.p12` file under Client certificate on the login screen or in Settings > Connection. Conduit keeps the certificate and its password in Keychain, on this device only, and presents it only to that server.

**Native OAuth limitation:** service-token headers cannot be attached to the system Safari navigation that opens `/auth/native/authorize`. Native OAuth therefore requires that browser authorization route to be reachable through an interactive Cloudflare policy or without a service-token challenge. The token exchange, refresh, REST, and WebSocket-ticket requests still use the configured service-token headers. A service-token-only challenge in front of the authorize route cannot be bypassed by Conduit and must not silently fall back to embedded Google OAuth.

## Notifications, voice and phone features

Push notifications need a small relay because iOS does not let apps keep a background connection open. Live voice, Apple Watch calls, cards and the phone features need the notifier plugin on your Hermes host. One install covers all of it; the relay and plugin source live in [hermes-conduit-notifier](https://github.com/kaishi00/hermes-conduit-notifier).

Install the notifier plugin on your Hermes instance:

```
hermes plugins install kaishi00/hermes-conduit-notifier --enable
hermes gateway restart
```

Then turn on notifications under Settings > Notifications; Conduit pairs the signed-in profile by itself when no other iPhone receives its notifications; if one does, Settings > Notifications offers to move them to this one. With notifier 0.178 or later Conduit pairs every profile on the dashboard with each device you use it on, so your iPhone, iPad and Mac all get the notifications; calls ring one of them, and Settings > Notifications lists the devices, removes one, or picks the one calls ring. Settings > Conduit plugin shows the installed version and can update it; with combined dashboards it lists theirs too and updates them all from there, with no switch.

The app uses a shared relay by default (`push.milim.dev`) so notifications work out of the box with no extra setup.

**End-to-end encryption.** With notifier 0.5 or later, Conduit gives each pairing its own key over your dashboard connection (never through the relay) and turns encryption on by itself. Notification text, session and profile names, approval and clarify cards, and your clarify answers are then encrypted between your Hermes host and this iPhone; a Notification Service Extension decrypts them on the phone. The relay and Apple only see routing data such as the event type and timing. With notifier 0.71 or later the keys rotate, or when you tap Rotate encryption keys in Settings > Notifications; the old key still opens notifications already on their way for 7 days. With notifier 0.72 or later they rotate every 7 days through a key exchange inside the encrypted channel, so a new key normally never crosses your dashboard connection (if a rotation can't finish, Conduit falls back to handing over a new key through that connection, then replaces it through the exchange); on iOS 26 that exchange uses ML-KEM-768 with X25519 and is quantum-safe, shown with a shield instead of the padlock. Settings > Notifications shows which pairings are encrypted, and a padlock marks a saved dashboard whose hosts all confirmed they seal with this iPhone's current key.

**Running your own relay.** Apple only delivers notifications for the App Store build when they are signed with its developer's APNs key, so a relay you run yourself can't reach the App Store app, even if you enter its URL under Settings > Notifications > Push relay. A self-hosted relay works with a Conduit build you sign with your own Apple developer account and bundle id (see [Building from source](#building-from-source) and the relay's [self-hosting guide](https://github.com/kaishi00/hermes-conduit-notifier#self-hosting)). Such a build registers under its own bundle id, and can make your relay its default with the `CONDUIT_DEFAULT_RELAY_URL` build setting (an https URL, e.g. `xcodebuild CONDUIT_DEFAULT_RELAY_URL=https://push.example.com …`), so nobody has to type it into Settings. If your goal is that the relay can't read your notifications, end-to-end encryption already covers that on the shared relay.

## Building from source

```
git clone https://github.com/kaishi00/hermes-conduit.git
cd hermes-conduit
brew install xcodegen
xcodegen generate
open Conduit.xcodeproj
```

Select your team in Signing & Capabilities, then build and run on your device.

**On a Mac.** Gatekeeper refuses a Conduit that Xcode launches directly on a Mac. `scripts/mac-dev-build.sh` builds a development-signed **Conduit Dev** instead and installs it in /Applications through macOS's iOS App Installer. Conduit Dev runs beside the App Store or TestFlight Conduit, with its own bundle id, sign-in and settings. A rebuild moves the installed Conduit Dev to the Trash first, which asks for an admin password, because iOS App Installer adds a numbered copy instead of replacing it. It has no widgets, extensions, Watch app, push notifications, CarPlay voice or location push, and `conduit://` links keep opening the installed Conduit. It uses the maintainer's team; another team changes `teamID` in `scripts/mac-dev/ExportOptions.plist`, `DEVELOPMENT_TEAM` in the root `project.yml` (which every build uses), and the bundle id `com.milim.relay.dev` in `scripts/mac-dev/project.yml` and `scripts/mac-dev-build.sh`.

**Requirements:**
- Xcode 27.1 or later, with the iOS 27.1 and watchOS 27 SDKs; the iPhone Duo's fold APIs need iOS 27.1 (CI builds with the newest released Xcode on GitHub's `xcode-27` runners)
- [xcodegen](https://github.com/yonaskolb/XcodeGen)

## Releasing

See [the iOS release workflow](docs/RELEASE_WORKFLOW.md) for the TestFlight and App Store release process.

## Architecture

Conduit is SwiftUI, generated with xcodegen from `project.yml`. Targets: the iPhone and iPad app, the Watch app and its widgets, Home Screen widgets and Live Activities, a Notification Service Extension (decrypts end-to-end encrypted notifications), a Location Push extension, and a share extension.

The app connects to Hermes' WebSocket (`/api/ws`) and REST routes after signing in, as Hermes Desktop does. The gateway's own listener (the Webapp) serves them, mounting the dashboard's routes and plugins, and answers the socket with its session authority; an older standalone `hermes dashboard` answers it with its TUI gateway, which takes other shapes for the same requests. Conduit reads which one it reached from the socket's `gateway.ready` and sends each its own. Plugin features use the notifier's routes under `/api/plugins/conduit_push/`, behind the same dashboard auth.

Key places:
- `Conduit/Services/HermesClient.swift` - WebSocket client and RPC layer
- `Conduit/Services/AppState.swift` (and its `AppState+*.swift` extensions) - state and session lifecycle
- `Conduit/Views/V2/` - the app shell: Bots, Sessions, Tasks, Places, Settings
- `Conduit/Voice/` - Classic voice, dictation and the live voice engines (Gemini Live, Qwen Live, GPT-Live, Grok Live, Local Live)
- `Conduit/Health`, `Conduit/Location`, `Conduit/Phone` - opt-in phone data sync
- `ConduitWatch/` - the Apple Watch app
- `Shared/` - code shared with the extensions and the Watch
- `docs/FEATURE_MAP.md` - features that must change together, such as one behavior across the voice modes, the Watch and CarPlay ([CONTRIBUTING.md](CONTRIBUTING.md) says how to use it)

## Privacy

Conduit has no analytics, telemetry, crash-reporting or ad SDKs, and its developer never receives your conversations, voice or phone data. After a crash or freeze, Conduit asks once whether to send that report (call stacks and codes, the version, iOS version and device model, and what the chat screen did just before: scrolling, sizes and timings, never message text) to its developer, through the developer's push relay; it goes only if you tap Send. A chat trace you send from Settings > Connection > Diagnostics & logs, after a chat jumps or gets stuck, goes the same way. Chats, attachments and opt-in phone data go to your own Hermes host. Live voice calls go to the voice provider you choose (Google, Alibaba Cloud, OpenAI or xAI) or your own speech server. The optional push relay delivers notifications and calls through Apple; with end-to-end encryption on, it sees only their routing data, not their content. A crash report or chat trace you send isn't end-to-end encrypted: the developer's relay keeps what it says.

The full [privacy policy](https://kaishi00.github.io/hermes-conduit-notifier/privacy/) says what each party receives.

## Support

- Website: [hermesconduit.app](https://hermesconduit.app)
- Conduit for desktop: [hermes-conduit-desktop](https://github.com/kaishi00/hermes-conduit-desktop)
- The Conduit plugin for your Hermes host: [hermes-conduit-notifier](https://github.com/kaishi00/hermes-conduit-notifier)
- Bug reports: [GitHub issues](https://github.com/kaishi00/hermes-conduit/issues)
- Email: [developer@hermesconduit.app](mailto:developer@hermesconduit.app)

## License

MIT

The live voice orb uses the shader from [Liquid Orb Editor](https://github.com/lersent001/orb) by LerSent001 (MIT); its notice is in `Conduit/Views/LiquidOrb/LiquidOrb.metal`.

## Disclaimer

Hermes Conduit is an independent project and is not affiliated with or endorsed by Nous Research.
