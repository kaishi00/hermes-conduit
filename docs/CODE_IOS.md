# Code on iPhone and iPad

Code is an optional tab for the Hermes host's terminals, the same ones Conduit for desktop's Workbench and Code show. It's off by default. Use it to pick up a shell you left running on the host, such as a Claude Code or Codex session in tmux: see its output, answer a prompt or stop a command. It's a terminal only: Changes, Files, Browser tabs and the timeline are on the desktop.

1. In Settings → Appearance → Tabs, turn on **Code**. If five tabs already show, hide an optional tab first.
2. Open a chat with a working folder on the selected dashboard. Code follows that chat’s folder and workspace profile. A chat docked from another dashboard or a group room is ineligible.
3. Tap **Code** and check the address, profile and folder. Pick a running shell or tap **New Terminal**. Run Claude Code or tmux yourself if it is already installed on that host.
4. Tap **+** to pick another shell or create one. Tap a tab to return to its output. Only the selected terminal receives input or holds a socket. Switching drops unsent keys. Conduit keeps the tabs, their order and scrollback in memory while this workspace stays open.
5. In the **…** menu, choose **Rename tab** to share a title with other clients on the host (up to 80 Unicode code points). **Reset name** uses the folder name, with a fallback if the name is blank or contains unsupported characters. Long-press a tab to move it left or right. Moving a tab only changes the order on this device.
6. The keyboard button shows or hides the keyboard. Use Esc, Ctrl, Tab and the arrows on the accessory row. Line start, Line end and Page up/down send navigation keys to the live terminal. Adjust the text size in **…**.
7. **Find in scrollback** takes a snapshot of the terminal buffer. You can find a word that wraps onto the next screen row. Search without changing the shell input, step through matches, or select text to copy. Close and reopen Find to include newer output. Use **Jump to bottom** to return to the latest output.
8. Paste requires confirmation for multiple lines. It uses bracketed paste when enabled by the shell. Otherwise line breaks become spaces. The limit is 16 KiB of pasted UTF-8 text before any bracket markers. Touch gestures default to scrolling and selection. Legacy mouse reports are disabled because the dashboard accepts text input.

## Leave a terminal or end it

- Switch app tabs and come back to reattach to the same shell from the last received byte. Tap **Reconnect** after a network failure. After a disconnection or shell exit, you can still scroll through the output while the same workspace remains selected. Input resumes only on a live connection.
- **Detach** removes this tab and its local scrollback. Detaching sends no stop request and cannot cancel an earlier one. Choose a running shell from the list to reattach.
- **End terminal** asks for confirmation before stopping that host shell and its running commands for all attached clients. Check the name, dashboard, profile and folder first. Keep Code open while it waits for the last output. If the terminal ends before Code receives all of it, the tab warns that some output may be missing.
- If Code can’t confirm whether a terminal ended, keep the tab open to receive any remaining output. Switching terminals can interrupt that stream. **Reconnect** is available after the stream disconnects. It checks the same shell without sending another stop request. A connection alone can’t tell you whether a previous stop is still pending. Check the host before typing again. If you’ve verified the shell is still running, save any output you need, tap **Detach**, then attach to it again to restore input.

The notifier must already report `terminals`, and the host must allow terminals. Hosted installs, Windows hosts and SSH profiles can refuse them. This client never changes those settings. It uses the selected dashboard’s existing sign-in, proxy headers, single-use ticket, origin checks and redirect policy. The server owns shell lifetime and scrollback. If the app restarts, select a still-running shell again. Starting or attaching to a shell requires an eligible chat and a connection.

Conduit pins the MIT-licensed SwiftTerm iOS renderer at 5c83a9d214e7354697624c11deb4e488bdcfabad. The app bundles its license. No additional terminal server, credential store or shell startup command is required.
