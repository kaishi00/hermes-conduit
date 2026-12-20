# Code on iPhone and iPad

Code is an optional tab for the Hermes host's terminals, the same ones Conduit for desktop's Workbench and Code show. It's off by default. Use it to pick up a shell you left running on the host, such as a Claude Code or Codex session in tmux: see its output, answer a prompt or stop a command. It's a terminal only: Changes, Files, Browser tabs and the timeline are on the desktop.

1. In Settings → Appearance → Tabs, turn on **Code**. If five tabs already show, hide an optional tab first.
2. Open a chat with a working folder on the selected dashboard. Code follows that chat’s folder and workspace profile. A chat docked from another dashboard or a group room is ineligible.
3. Tap **Code** and check the address, profile and folder. Pick a running shell or tap **New Terminal**. Run Claude Code or tmux yourself if it is already installed on that host.
4. Tap **+** to pick another shell or create one. Tap a tab to return to its output. Only the selected terminal receives input or holds a socket. Switching drops unsent keys. Conduit keeps the tabs, their order and scrollback in memory while this workspace stays open.
5. In the **…** menu, choose **Rename tab** to share a title with other clients on the host (up to 80 Unicode code points). **Reset name** uses the folder name, with a fallback if the name is blank or contains unsupported characters. Long-press a tab to move it left or right. Moving a tab only changes the order on this device.
6. The keyboard button shows or hides the keyboard. Use Esc, Ctrl, Tab and the arrows on the accessory row. Line start and Line end send navigation keys to the live terminal. The **chevron up** and **chevron down** buttons at the right of the header page the terminal a screen at a time: in normal scrollback they move the view without sending terminal input, and in a full-screen program they send Page Up or Page Down to the selected live terminal. Adjust the text size in **…**.
7. **Find in scrollback** takes a snapshot of the terminal buffer. You can find a word that wraps onto the next screen row. Search without changing the shell input, step through matches, or select text to copy. Close and reopen Find to include newer output. Use **Jump to bottom** to return to the latest output.
8. Paste requires confirmation for multiple lines. It uses bracketed paste when enabled by the shell. Otherwise line breaks become spaces. The limit is 16 KiB of pasted UTF-8 text before any bracket markers. Drag down on the terminal to read older output, then drag up or use **Jump to bottom** to return. New output follows only when you are at the bottom. A full-screen program can use an alternate screen without terminal scrollback; use its own controls or the header’s Page up/down buttons when the program supports them. Legacy mouse reports are disabled because the dashboard accepts text input.

## Leave a terminal or end it

- Switch app tabs and come back to reattach to the same shell from the last received byte. Tap **Reconnect** after a network failure. After a disconnection or shell exit, you can still scroll through the output while the same workspace remains selected. Input resumes only on a live connection.
- **Detach** closes this tab and its local scrollback and leaves the shell running. Choose it from the list to attach again.
- **End terminal** asks first, then stops that host shell and its running commands for every attached client and closes the tab. Typing stops while the request is out. If Hermes refuses, the tab stays and Code says so, or says so when you come back to Code if you'd left it meanwhile; it never retries on its own.

The notifier must already report `terminals`, and the host must allow terminals. Hosted installs, Windows hosts and SSH profiles can refuse them. This client never changes those settings. It uses the selected dashboard’s existing sign-in, proxy headers, single-use ticket, origin checks and redirect policy. The server owns shell lifetime and scrollback. If the app restarts, select a still-running shell again. Starting or attaching to a shell requires an eligible chat and a connection.

Conduit pins the MIT-licensed SwiftTerm iOS renderer at 5c83a9d214e7354697624c11deb4e488bdcfabad. The app bundles its license. No additional terminal server, credential store or shell startup command is required.
