# App Review notes

What App Review needs to know about features that don't follow from signing
in to a Hermes dashboard. The review host is Eric's second Hermes
(`dshtest`); its sign-in goes in App Store Connect's review information,
never in this repo.

## Guest access

A guest uses Conduit without a Hermes of their own: someone who runs Hermes
shares one or more bots with them (docs/FEATURE_MAP.md, Guest access).

- **No account.** A guest makes no account and gives no email or password.
  Joining saves a key set for that one owner in the Keychain (iOS keeps it
  across reinstalling Conduit unless the device is erased); Settings > Leave
  removes it from the device and tells the owner's Hermes, and the owner's
  Revoke does the same from their side. If the saved sign-in can't be read
  (damaged, or a failed Keychain read), Join as guest offers Reset guest
  access, with a confirmation, to remove it and join again. The owner keeps
  the chats a guest had with their bots; revoking can delete a Private guest's chats too.
  There is nothing else to delete, so account deletion doesn't apply.
- **What a guest can reach.** Only the bots in their invite, through the
  owner's Hermes. The join card says to join only if you trust who runs
  Hermes, that the host administrator can still read messages and files their
  machine processes, even in Private chats, and that a hosted AI model's
  provider may also process what the guest sends.
- **Classic calls.** Select a shared bot, tap Call, then confirm. Microphone
  and speech permissions are for local recognition. Only the resulting text
  goes to the shared bot, like a guest chat. Replies are spoken locally.
  A compatible host and on-device speech support are required. End call
  stops audio; Stop cancels a running reply. No provider account is needed.
- **Live calls.** Shown only for a bot whose owner turned on Live calls. Before
  each call the guest reads that OpenAI hears them and speaks, on the owner's
  OpenAI account, and that what they ask goes into the chat the owner can
  read; nothing is recorded or sent until they tap Call. The owner's Hermes
  makes the call and can end it; no key reaches the guest's device. What the
  voice passes to the bot runs as the guest's own chat message, and anything needing an OK shows
  buttons in the chat. End call, leaving the chat or the app going to the
  background stops the microphone at once. Conduit keeps no recording. The
  owner reads the price, and OpenAI's rules on minors, before turning it on.
- **Pictures, files and voice messages.** A guest can send pictures,
  documents and voice messages (up to 10 a message, 16 MB each) and see what
  the bot sends back. Everything goes to the owner's own Hermes through its
  plugin, end to end encrypted over the rooms mailbox; Conduit keeps no copy
  on a server. Conduit's copies of files a guest picked expire after a day
  and are deleted the next time the app starts (the originals in Photos or
  Files are never touched), and everything is deleted on Leave or Revoke.
- **Siri and the share sheet.** "Ask <bot> in Conduit" and the Ask a Shared
  Bot shortcut send the words to that shared bot in a new chat, as typing
  them does; approvals are still answered in the app. A photo, link or text
  shared to a bot waits in Conduit for the guest to read over and send. The
  share sheet and Siri are given the bots' and owners' names only.
- **Notifications.** Off until the guest turns them on in Settings >
  Notifications; each push is sealed for that device only.
- **Reminders.** A guest can ask a shared bot to remind them of something. The
  owner's plugin keeps the words and the time and sends them to that guest's
  own devices; the guest sees, pauses and deletes them in Reminders. Leave or
  Revoke deletes them. The app sends its time zone with a message for this,
  and never its location.
- **Calendar, reminders and location.** Off until the guest turns one on for a
  bot in Guest settings > What bots can see; that screen first says what is
  sent, and that it goes to the bot's owner's computer and the AI model used
  there. It's read only when the guest asks the bot something that needs it,
  in the app or through Siri, and nothing is written. If they switch to
  another app before the answer, their own calendar or reminders can still
  answer that question in a private chat for about a minute while the phone
  is unlocked. Location, and anything in a chat others can see, is refused
  then, and the bot asks them to open Conduit and ask again. Both ask each
  time in the app too, unless the guest allows it. Conduit's developer gets
  none of it.
- **Trying it.** An invite is good for one join within 24 hours, so there's
  no standing code to put here. When a build that changes guest access goes
  to review, make an invite on `dshtest` (Bots > a bot's menu > Share with a
  guest, or Settings > Multiplayer > Guests) and put its link in the review
  notes with these steps: delete Conduit if it's installed, open it, and
  open the invite link (or tap Join as guest on the first screen, or in
  Settings > Multiplayer > Shared with you, and paste it; the Camera scans
  the QR code). Check the card names the bots and tap Join.
