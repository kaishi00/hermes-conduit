# App Review notes

What App Review needs to know about features that don't follow from signing
in to a Hermes dashboard. The review host is Eric's second Hermes
(`dshtest`); its sign-in goes in App Store Connect's review information,
never in this repo.

## Guest access

A guest uses Conduit without a Hermes of their own: someone who runs Hermes
shares one or more bots with them (docs/FEATURE_MAP.md, Guest access).

- **No account.** A guest makes no account and gives no email or password.
  Joining saves a key set for that one owner in the Keychain; Settings >
  Leave removes it from the device and tells the owner's Hermes, and the
  owner's Revoke does the same from their side. There is nothing else to
  delete, so account deletion doesn't apply.
- **What a guest can reach.** Only the bots in their invite, through the
  owner's Hermes. The join card says the bots run on the owner's computer, so
  the owner can read what the guest sends, even in a private chat.
- **Trying it.** An invite is good for one join within 24 hours, so there's
  no standing code to put here. When a build that changes guest access goes
  to review, make an invite on `dshtest` (Bots > a bot's menu > Share with a
  guest, or Settings > Multiplayer > Guests) and put the invite link in the
  review notes with these steps: delete Conduit if it's installed, open it,
  tap Join as guest on the first screen, then Paste invite (or scan the code
  from a second device), and Join.
