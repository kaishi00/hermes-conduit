# Code on iPhone and iPad

Code is an optional tab for the Hermes host's terminals, the same ones Conduit for desktop's Workbench and Code show. It's off by default. Use it to pick up a shell you left running on the host, such as a Claude Code or Codex session in tmux: see its output, answer a prompt or stop a command. It's a terminal only: Changes, Files, Browser tabs and the timeline are on the desktop.

1. In Settings → Appearance → Tabs, turn on **Code**. If five tabs already show, hide an optional tab first.
2. Open a chat with a working folder on the selected dashboard. Code follows that chat’s folder and workspace profile. A chat docked from another dashboard or a group room is ineligible.
3. Tap **Code** and check the address, profile and folder. Pick a running shell or tap **New Terminal**. Run Claude Code or tmux yourself if it is already installed on that host.
4. The accessory row includes Esc, Ctrl, Tab and arrows. The keyboard button shows or hides the keyboard. Paste uses bracketed paste when enabled by the shell. Otherwise line breaks become spaces. The limit is 16 KiB of pasted UTF-8 text before any bracket markers. Touch gestures default to scrolling and selection. Legacy mouse reports are disabled because the dashboard accepts text input.
5. Switch tabs and come back to reattach to the same shell from the last received byte. Tap **Reconnect** after a network failure. After a disconnection or shell exit, you can still scroll through the output while the same workspace remains selected. Input resumes only on a live connection. Detaching clears the display and leaves a running host shell intact. Use the shell’s own exit action when you are done.

The notifier must already report `terminals`, and the host must allow terminals. Hosted installs, Windows hosts and SSH profiles can refuse them. This client never changes those settings. It uses the selected dashboard’s existing sign-in, proxy headers, single-use ticket, origin checks and redirect policy. The server owns shell lifetime and scrollback. If the app restarts, select a still-running shell again. Starting or attaching to a shell requires an eligible chat and a connection.

Conduit pins the MIT-licensed SwiftTerm iOS renderer at 5c83a9d214e7354697624c11deb4e488bdcfabad. The app bundles its license. No additional terminal server, credential store or shell startup command is required.
