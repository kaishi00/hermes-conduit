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

## Resume a running terminal from another device

On the same dashboard and profile, open **Code → Resume Terminal**. Pick the existing terminal by name and folder. You do not need to find the chat that opened it. You'll see the shell's retained output and can continue typing after it reconnects. This attaches to the original shell on the host, not a copy and not a new terminal. If it already ended it won't appear after a refresh. Open the original chat to create a new terminal in its folder. The chat's own terminal page is kept while a resumed terminal is shown: **Back to Chat Terminal** returns to its tabs, order and local scrollback. Picking the target already on screen keeps its viewer; a different target starts its viewer from the host's retained output.

For example, if Conduit on your laptop starts a shell on your always-on Mac, use that Mac's dashboard and the same profile on your phone. There is nothing to copy between devices. A separate local Terminal or iTerm window is not a Conduit terminal; tab order, pane layout, and font size remain local.

**Resume Terminal** shows only while the shell's dashboard is on screen and its profile is selected. It hides while a group room or a docked chat is on screen, a profile switch or another chat is opening, or the sign-in screen shows; a resumed terminal that is already open stays with a short notice and returns when its dashboard is back. While a terminal's End, rename or New Terminal is still being answered, **Resume Terminal** and **Back to Chat Terminal** wait for that answer, so its outcome isn't lost.

## Leave a terminal or end it

- Switch app tabs and come back to reattach to the same shell from the last received byte. Tap **Reconnect** after a network failure. After a disconnection or shell exit, you can still scroll through the output while the same workspace remains selected. Input resumes only on a live connection.
- **Detach** closes this tab and its local scrollback and leaves the shell running. Choose it from the list to attach again.
- **End terminal** asks first, then stops that host shell and its running commands for every attached client and closes the tab. Typing stops while the request is out. If Hermes refuses, the tab stays and Code says so, or says so when you come back to Code if you'd left it meanwhile; it never retries on its own.

The notifier must already report `terminals`, and the host must allow terminals. Hosted installs, Windows hosts and SSH profiles can refuse them. This client never changes those settings. It uses the selected dashboard’s existing sign-in, proxy headers, single-use ticket, origin checks and redirect policy. The server owns shell lifetime and scrollback. If the app restarts, select a still-running shell again. A new shell requires an eligible chat and a connection. Resume needs only a connection to the shell's dashboard and profile, with that dashboard on screen.

Conduit pins the MIT-licensed SwiftTerm iOS renderer at 5c83a9d214e7354697624c11deb4e488bdcfabad. The app bundles its license. No additional terminal server, credential store or shell startup command is required.
