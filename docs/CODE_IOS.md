# Code on iPhone and iPad

Code is an optional tab for the Hermes host's terminals, the same ones Conduit for desktop's Workbench and Code show. It's off by default. Use it to pick up a shell you left running on the host, such as a Claude Code or Codex session in tmux: see its output, answer a prompt or stop a command. It's a terminal only: Changes, Files, Browser tabs and the timeline are on the desktop.

1. In Settings → Appearance → Tabs, turn on **Code**. If five tabs already show, hide an optional tab first.
2. Open a chat with a working folder on the selected dashboard. If no eligible chat is selected, **New Session** first takes you to Chats to choose one. Return to Code and check the folder before starting the shell. Code follows that chat’s folder and workspace profile. A chat docked from another dashboard or a group room is ineligible.
3. Tap **Code** and check the address, profile and folder. Pick a running shell or tap **New Session**. Run Claude Code or tmux yourself if it is already installed on that host.
4. Tap **Switch terminal** to pick another shell in this folder or **New Session** to open another tab. Tap a tab to return to its output. Only the selected terminal receives input or holds a socket. Switching drops unsent keys. After relaunch, Conduit restores the tab order for shells the host still lists in this workspace. Select a tab to reconnect. Only host-retained output can replay.
5. In the **…** menu, choose **Rename tab** to share a title with other clients on the host (up to 80 Unicode code points). **Reset name** uses the folder name, with a fallback if the name is blank or contains unsupported characters. Long-press a tab to move it left or right. Moving a tab only changes the order on this device.
6. The keyboard button shows or hides the keyboard. Use Esc, Ctrl, Tab and the arrows on the accessory row. Line start and Line end send navigation keys to the live terminal. The **chevron up** and **chevron down** buttons at the right of the header page the terminal a screen at a time: in normal scrollback they move the view without sending terminal input, and in a full-screen program they send Page Up or Page Down to the selected live terminal. Adjust the text size in **…**.
7. **Find in scrollback** takes a snapshot of the terminal buffer. You can find a word that wraps onto the next screen row. Search without changing the shell input, step through matches, or select text to copy. Close and reopen Find to include newer output. Use **Jump to bottom** to return to the latest output.
8. Paste requires confirmation for multiple lines. It uses bracketed paste when enabled by the shell. Otherwise line breaks become spaces. The limit is 16 KiB of pasted UTF-8 text before any bracket markers. Drag down on the terminal to read older output, then drag up or use **Jump to bottom** to return. New output follows only when you are at the bottom. A full-screen program can use an alternate screen without terminal scrollback; use its own controls or the header’s Page up/down buttons when the program supports them. Legacy mouse reports are disabled because the dashboard accepts text input.

## Resume a running terminal from another device

On the same dashboard and profile, open **Code → Sessions**. Pick the existing terminal by name and folder. You do not need to find the chat that opened it. You'll see the shell's retained output and can continue typing after it reconnects. This attaches to the original shell on the host, not a copy and not a new terminal. If it already ended it won't appear after a refresh. Open the original chat to create a new terminal in its folder. The chat's own terminal page is kept while a resumed terminal is shown: **Back to Chat Terminal** returns to its tabs, order and local scrollback. Picking the target already on screen keeps its viewer; a different target starts its viewer from the host's retained output.

For example, if Conduit on your laptop starts a shell on your always-on Mac, use that Mac's dashboard and the same profile on your phone. There is nothing to copy between devices. A separate local Terminal or iTerm window is not a Conduit terminal; tab order, pane layout, and font size remain local.

**Sessions** shows only while the shell's dashboard is on screen and its profile is selected. It hides while a group room or a docked chat is on screen, a profile switch or another chat is opening, or the sign-in screen shows. A resumed terminal that is open is kept through those fences (a group room or docked chat on screen, a pending profile switch, another chat opening or a disconnect) with a short notice, and returns when the fence lifts; a profile switch, another dashboard, another account or the sign-in screen clears it, so pick the shell again from Sessions and only the host's retained output replays. If the notifier stops reporting terminals for a moment, an open terminal waits without input until it reports again. **Back to Chat Terminal** stays while a resumed terminal is open. While a terminal's End, rename or New Session is still being answered, **Sessions** and **Back to Chat Terminal** wait for that answer, so its outcome isn't lost.

Resume matches the desktop's resume screen for the controls it offers: both show a running shell's retained output with scrollback search and text size, and desktop's resume screen draws the same **Scroll up** and **Scroll down** buttons as folder Code. The phone's resumed page draws the same **chevron up** / **chevron down** header buttons as every Code terminal (and touch scrolling), with **Find in scrollback** and text size in its **…** menu. The phone's resumed page is its existing Code terminal page with **New Session** turned off, so **Rename tab**, **Close tab** and **End terminal** come with it; desktop's resume screen attaches one shell and detaches without ending it, and keeps tabs, splits, Rename and End in folder Code, whose tab bar owns them for a chat's folder.

## When Hermes restarts

A Hermes restart or update may end its shells. Conduit cannot recover a process the host lost. To keep work separate from the dashboard process, start a shell and choose **Command shortcuts** → **tmux new-session -A -s <name>** → **Insert**. Type a simple name such as `review` using letters, digits or underscores, check the line and press Return yourself. Run Claude inside that tmux session. If the dashboard restarts, open **New Session** in the same folder and repeat with the same name. This attaches if tmux is still running or creates a fresh session otherwise. A host reboot may also stop tmux. Use `claude --resume` if Claude still has a saved conversation.

## Resume a session

Open **Code** or tap **Switch terminal** to see the terminal picker. Choose **Resume last terminal** (⇧⌘T on a hardware keyboard) or search by name. Conduit checks the running terminals for this dashboard, profile and folder. It never starts a replacement shell when a session is gone.

- **Pin terminal** keeps a frequently used shell near the top. **Recent** remembers up to ten sessions on this device.
- **Hide terminal** closes the local tab and skips it in the current folder’s picker. It remains available through **Sessions**. Open **Hidden terminals** and choose **Restore terminal** to bring it back.
- **Forget shortcut** clears the saved pin, history and hidden status for that shell. A running shell can still appear in the host list.

## Which shortcuts survive sign-in?

Saved commands, tabs and pins belong to this dashboard, profile, folder and signed-in account. They stay through a reconnect, a relaunch, Repair and a switch to another dashboard and back. Signing in again with the same username and password, or the same browser account when Hermes names it, finds them again. Another account never sees them. Some sign-ins don’t say whose they are, such as a plain browser session or a deployment token. Those keep their shortcuts until the next sign-in, which starts empty. Removing the dashboard deletes its shortcuts from this device.

## Save a command

In **Command shortcuts**, choose **Add shortcut**, give it a name and save a single line such as `tmux attach -t build`. Search by name or command, then use **Copy** or **Insert**. You can still open the list and copy without a connection. Insert types into the active terminal without pressing Return. Check the prompt and folder first. Save only commands you want stored on this device. Keep passwords and tokens out of shortcuts.

Use `tmux ls` to find a running tmux session, then insert `tmux attach -t ` and add the session name at a shell prompt. For Claude Code, `claude --resume` opens the conversation picker and `claude --continue` continues the latest conversation in the directory. These commands require the respective tools on your host. They are separate from resuming a running Hermes terminal.

## Leave a terminal or end it

- Switch app tabs or leave Conduit and come back to reattach to the same shell from the last received byte. While the same workspace remains open, your retained output stays visible as the dashboard connection returns. Tap **Reconnect** after a network failure. After a disconnection or shell exit, you can still scroll through the output while the same workspace remains selected. Input resumes only on a live connection.
- **Close tab** closes this tab and its local scrollback and leaves the shell running. Choose it from the list to attach again.
- **End terminal** asks first, then stops that host shell and its running commands for every attached client and closes the tab. Typing stops while the request is out, and a confirmed End outlives its page: while the host answers, any Code page that shows that shell pauses input and leaves the request out of a fresh page. If Hermes refuses, the tab stays and Code says so once — on this page, or when you come back to Code, even after a dashboard, profile or account change; it never retries on its own.

The notifier must already report `terminals`, and the host must allow terminals. Hosted installs, Windows hosts and SSH profiles can refuse them. This client never changes those settings. It uses the selected dashboard’s existing sign-in, proxy headers, single-use ticket, origin checks and redirect policy. The server owns shell lifetime and scrollback. If the app restarts, select a still-running shell again. A new shell requires an eligible chat and a connection. Resume needs only a connection to the shell's dashboard and profile, with that dashboard on screen.

Conduit pins the MIT-licensed SwiftTerm iOS renderer at 5c83a9d214e7354697624c11deb4e488bdcfabad. The app bundles its license. No additional terminal server, credential store or shell startup command is required.
