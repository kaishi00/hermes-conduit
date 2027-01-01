# Understanding Bot Mode

What Conduit's workstreams are, how they differ from Hermes' own delegation, and when to use something else.

*Checked on 26 December 2026 against Hermes Agent 1.1.1, the Conduit plugin 0.349.2, Conduit 2.8.0 for iPhone and iPad, and Conduit for desktop 1.2.5.*

## The short answer

**A workstream isn't a second agent harness.** It's an ordinary Hermes session on the same bot (a bot is a Hermes profile). Hermes runs the model, the tools, the approvals and the context compression, as in any other chat. The [Conduit plugin](https://github.com/kaishi00/hermes-conduit-notifier) [asks Hermes to create the session and sends it a prompt](https://github.com/kaishi00/hermes-conduit-notifier/blob/e231f7ba9190e60733e90b463adb6bcea144d608/work_broker.py#L403-L430).

**What Conduit adds is the bookkeeping around those sessions.** It remembers which session is doing which job, shows them in a Work panel, brings results and questions back to one main chat, sends your follow-ups to the right job, and sorts out what was interrupted by a restart.

**Delegation is a different tool, and workstreams use it too.** A delegated helper works for the conversation that started it. A workstream is a conversation of its own, which you can open, talk to and come back to. If you only want a few things looked up in parallel for one answer, delegation is enough.

## An example

You have a bot called Furina.

**Monday.** In her Bot Chat you write: "Find a venue for Mum's 60th. About 30 people, under $2,000." That's more than a quick lookup, so she starts a workstream, **W1 · Party venue**, and the Bot Chat is free again. You ask her about tomorrow's weather and she answers right there.

**Inside W1.** There are three parts of town to check, so W1 *delegates*: three helpers each search one area and return a summary. W1 compares them, drops two venues that are too small and reports a shortlist. The helpers' job is over. W1 still has the shortlist and the reasons.

**Tuesday.** You ask for invitations, and she starts **W2 · Invitations**.

**Thursday.** You write: "Two guests use wheelchairs. Does the shortlist still work?" That's the next step of the same job, so it goes to W1, which already knows the venues, the prices and what it ruled out. You could also open W1 and ask it there.

W1 now finds that the best venue closes at 9 pm, and W2 has written "until late" on the invitation. W1's finding is noted for Furina, so on her next turn in the Bot Chat she can spot the clash and raise it with you. With Coordination set to **Automatic**, W2 can hear about the closing time directly (see [the new way of working](#the-new-way-of-working-beta)).

Delegation did the parallel searching. The workstream kept the job.

## Workstream or delegation?

Both start with a fresh conversation, and both can run while you keep chatting. The difference is who the work belongs to.

| | [Hermes delegation](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation) (`delegate_task`) | Conduit workstream |
| --- | --- | --- |
| **What it is** | A helper working for one conversation | A session of its own on the same bot, with a name and a number (W1) |
| **Who talks to it** | The conversation that started it, which can steer it, stop it or continue it later. It can't ask you questions | You, in its own chat, and the bot from its Bot Chat |
| **What it's told** | The goal and context the parent writes | The instructions the bot writes, the bot's work notes and the message of yours it was answering. Not the whole Bot Chat |
| **What comes back** | A summary, to the parent conversation | A report in its own chat, with a short update to the Bot Chat, or to the group chat the work was sent from |
| **Where you follow it** | In the conversation that started it | The Work panel: status, checklist, last result, and approvals or questions waiting on you |
| **A follow-up days later** | Through the parent, if it continues that helper | Send it to the same workstream, finished or not |
| **After a Hermes restart** | A running helper isn't resumed unless you turn on `delegation.auto_resume`. The parent can continue it by hand, for 48 hours by default | Sorted for you: see [restarts](#how-long-a-workstream-lasts) |
| **Good for** | Parallel research, a second opinion, keeping bulky reading out of a chat | A job you'll come back to, or several jobs at once |

They combine. A workstream can delegate, and it isn't reported as finished until its helpers' results are in. In a Bot Chat with the default setting, delegating always goes through a workstream: the bot starts one, and that one uses the helpers. An ordinary chat delegates by itself, and so does a Bot Chat set to *Everything Here* or with workstreams off.

## The other ways to run work

| You want to | Use |
| --- | --- |
| Have one self-contained conversation | An ordinary chat |
| Keep one ongoing conversation with a bot and hand it jobs | Its Bot Chat, with workstreams |
| Split one task into parallel parts | Delegation, from an ordinary chat or inside a workstream |
| Get another bot's knowledge, accounts or tools | Ask that bot: see below |
| Run something at a set time or on a schedule | [Hermes cron](https://hermes-agent.nousresearch.com/docs/user-guide/features/cron). Each run is a fresh session |
| Pass tasks between several bots, with a lasting record, retries and review | [Hermes Kanban](https://hermes-agent.nousresearch.com/docs/user-guide/features/kanban). Conduit shows the board under Tasks |

**An ordinary chat and a Bot Chat are both Hermes sessions.** The [Bot Chat](https://hermes-agent.nousresearch.com/docs/user-guide/bot-mode) is the one permanent conversation Hermes keeps per bot. With the plugin installed, it's also where that bot coordinates its workstreams.

**Workstreams stay on one bot. Asking crosses to another.** Furina's W1 and W2 both run as Furina, with her setup. If she needs something only Nahida has, her Bot Chat asks Nahida's. Nahida does that work with her own tools and her own approvals, and the answer comes back. Only the question and the answer cross over: neither bot gets the other's conversation, and a request from a bot never counts as your permission. Both bots need workstreams on; otherwise Hermes' own `message_agent` is used.

## How long a workstream lasts

- **It stays when it's finished.** Its chat is kept, and a new message continues it. Putting it away (Resolve) deletes nothing, and you can reopen it.
- **Its memory of the job isn't unlimited.** A long workstream is compressed like any Hermes chat, so keep important results in files.
- **A restart does interrupt it.** Work running at that moment is marked interrupted. If it was only looking things up, it continues once by itself. If a step that can change something was cut off (a command, a file write, a message), it waits for you, because nobody can tell whether that step took effect. You can choose to be asked every time.
- **Don't count on background programs surviving a restart**, such as a build or a test run. The workstream is told which ones it was waiting for, so it can check where things stand and start again only what's still needed.

For something that must happen at a certain time, use cron. For a queue of tasks that is retried after a crash, use Kanban.

## What wakes the coordinator

The Bot Chat isn't watching all the time. It runs a turn when something needs it:

- you write to it;
- another bot asks it something or answers;
- a workstream fails, or gets stuck on something the coordinator has to sort out.

What else wakes it depends on [the new way of working](#the-new-way-of-working-beta), which Conduit 2.8.0 for iPhone and iPad turns on:

| | With it | Without it |
| --- | --- | --- |
| **A workstream finishes** | The result is normally put in the Bot Chat without a turn. If the bot planned a next step for when it's done, it takes a turn to go on | Takes a turn |
| **A workstream has a question for you** | It asks in its own chat and notifies you | Takes a turn |
| **A finding may matter to another workstream** | On Automatic, it can be passed to that workstream. The Bot Chat takes a turn only if the helper model sees a conflict between the two | On Ask Me First or Automatic, a helper model that spots it wakes the Bot Chat |

Checklist steps don't wake it. Findings nobody flagged are quiet notes: they're added to its next turn, whenever that is.

If an update holds nothing for you, the bot can stay silent and you see nothing. That turn still used tokens.

How independently it acts is up to you, in **Edit Bot > Work > Coordination > Between Workstreams**:

- **Ask Me First** (the default): it may pass information on, but asks you before it starts, stops or redirects a workstream on its own.
- **Automatic**: it may do those itself, and tells you when it did.
- **Off**: it only passes on reports.

## Permissions, context and models

- **Same access as the bot.** A workstream isn't a sandbox. It has the bot's tools, files and accounts on the same computer. For code, the bot can give it a git worktree of its own, so that two jobs don't edit the same files.
- **Approvals follow the bot's chats** unless you change that for workstreams. When the bot is set to ask you, only your own words count as permission, not the coordinator's instructions.
- **Workstreams can read each other's results** on the same bot, but can't change each other. They don't write to the bot's built-in memory: they report, and the Bot Chat decides what to keep.
- **The model is yours to pick.** Workstreams use the Bot Chat's model until you set a Workstream Model. Helpers use Hermes' own [`delegation.model`](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation#model-override) setting, or else the model of the chat that started them.

## Keeping the cost down

Workstreams aren't free. Each is a full conversation with its own history, whatever wakes the Bot Chat costs it a turn, and the helper model reads findings while several are open, if it's in use. Several small jobs can cost more as workstreams than in one chat.

These are in **Edit Bot > Work**:

| Setting | What it does |
| --- | --- |
| **Coordinate Work** | Turns workstreams off for this bot. Work already running carries on |
| **What It Does Itself** | *Quick Things Here* (the default) does up to 5 steps in the Bot Chat, or about a minute of them running, before handing over. *Everything Here* starts a workstream only when the work is long or you ask. *Only Coordinates* hands over the work itself and keeps what has to happen in the chat, such as questions to you, cards, maps and memory |
| **Steps in One Turn** | Raises those 5 steps to 10 or 20, with more time to match, so fewer small jobs become workstreams |
| **Running at Once** | 4 by default, from 1 to 12 |
| **Workstream Model** | Runs workstreams on a cheaper model than the Bot Chat |
| **Between Workstreams** | *Off* stops the helper model. With the new way of working, so does *Ask Me First* |
| **Let a Model Pass On Findings** | With the new way of working and Automatic. *On* (the default): the helper model picks who hears about a finding. *Off*: workstreams only tell each other things themselves |
| **Watch Model** or **Decision Model** | The helper model. It only judges findings and never does the work, so a small one is enough. With none picked, Hermes chooses, normally the bot's own model. What it reads goes to that model's provider |
| **Automatic Updates per Hour** | Limits how many messages the Bot Chat can send each workstream on its own in a rolling hour: 4, 8 (default), 16 or 32. Higher limits can use more tokens and let loops run longer. Your messages don’t count. The next automatic message is blocked, not retried. Subject to your notification settings, you’ll get at most one phone alert per workstream per rolling hour. Tap it to open that workstream. The control needs a supporting plugin and Coordination on. |
| **Watch Budget** | Limits the helper's reads and the wakeups it causes per hour: 30 and 12 by default. Not shown while Coordination is Off, or with an older plugin. It isn't a cap on total spending |

## When not to use a workstream

- A quick question, or a task of a few quick steps. The Bot Chat does those itself.
- One conversation about one thing. Use an ordinary chat.
- Parallel lookups for a single answer. Ask in an ordinary chat, where the bot can delegate directly.
- Anything on a schedule. Use cron.
- Keeping risky work away from your files or accounts. A workstream doesn't isolate anything.

## What you need

Workstreams need the free [Conduit plugin](https://github.com/kaishi00/hermes-conduit-notifier#install) on the computer that runs Hermes. They're on by default, for each bot, until you turn them off. Ordinary chats and Hermes' own delegation, cron and Kanban work without the plugin.

## The new way of working (beta)

Separate workstreams aren't what's new here: everything above works without the beta. The beta changes how much has to pass through the Bot Chat.

- **A workstream can ask another bot itself.** If W2 needs something from Nahida, it asks her, and the answer comes back into W2. Without the beta, W2 reports what it needs, the Bot Chat asks, and the answer is passed on. Nahida has to be on the same Hermes, with workstreams on. She gets the question, not W2's conversation, and her answer is information, not permission to do anything.
- **A workstream says for itself when it's waiting or done**, and its result reaches the Bot Chat without an extra turn to retell it. When there's more to do after it, such as passing a review's fixes on, the bot can plan that step as it hands the work out, or add it while the work runs, and the finished work wakes it to go on (needs a plugin newer than 0.363.0).
- **Workstreams can pass each other findings directly, if you set Coordination to Automatic.** One names who should hear a finding, or a helper model picks (unless you turn that model off), and it goes to that workstream while it's still open. The model can miss things. A passed finding is information too, never permission. On Ask Me First, the default, findings go to the Bot Chat as notes for its next turn instead.

**Who has it.** Conduit 2.8.0 for iPhone and iPad, on the App Store since 26 December 2026, turns it on for the Hermes it connects to. That covers every bot there that hasn't chosen for itself, unless it was already turned off for that whole Hermes. It needs plugin 0.341.0 or newer. Updating only the plugin changes nothing. Conduit for desktop 1.2.5 shows the same switch, but doesn't turn it on by itself.

**To turn it off**, or on, for one bot: **Edit Bot > Work > New Way of Working (Beta)**. That choice always wins. It's still a beta: if something breaks, [tell us](https://github.com/kaishi00/hermes-conduit/issues).

## More detail

- [Bot workstreams](https://github.com/kaishi00/hermes-conduit-notifier#bot-workstreams) in the plugin's README: every rule, limit, command and route
- [Subagent delegation](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation), including [what survives a restart](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation#lifetime-and-durability), in the Hermes docs
- [Kanban compared with `delegate_task`](https://hermes-agent.nousresearch.com/docs/user-guide/features/kanban#kanban-vs-delegate_task) in the Hermes docs
- [Profiles, bots and subagents](https://hermes-agent.nousresearch.com/docs/user-guide/profiles#profiles-agents-and-bots) in the Hermes docs
