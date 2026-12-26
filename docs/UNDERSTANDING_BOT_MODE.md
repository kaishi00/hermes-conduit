# Understanding Bot Mode

What Conduit's workstreams are, how they differ from Hermes' own delegation, and when to use something else.

*Checked on 26 December 2026 against Hermes Agent 1.1.1, the Conduit plugin 0.348.0, Conduit 2.7 for iPhone and iPad, and Conduit for desktop 1.2.5.*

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

W1 now finds that the best venue closes at 9 pm, and W2 has written "until late" on the invitation. With coordination on, a helper model compares what the open workstreams report, so Furina can be told about the clash and raise it with you.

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
- a workstream finishes, fails, waits on you or has something to review;
- another bot asks it something or answers;
- the helper model flags that one workstream's finding may affect another. This runs only with coordination on and more than one workstream open.

Checklist steps don't wake it. Findings nobody flagged are quiet notes: they're added to its next turn, whenever that is.

If an update holds nothing for you, the bot can stay silent and you see nothing. That turn still used tokens.

By default the bot may pass information between workstreams, but asks you before it starts, stops or redirects one on its own. Choose **Automatic** to let it, or **Off** to have it only pass on reports.

## Permissions, context and models

- **Same access as the bot.** A workstream isn't a sandbox. It has the bot's tools, files and accounts on the same computer. For code, the bot can give it a git worktree of its own, so that two jobs don't edit the same files.
- **Approvals follow the bot's chats** unless you change that for workstreams. When the bot is set to ask you, only your own words count as permission, not the coordinator's instructions.
- **Workstreams can read each other's results** on the same bot, but can't change each other. They don't write to the bot's built-in memory: they report, and the Bot Chat decides what to keep.
- **The model is yours to pick.** Workstreams use the Bot Chat's model until you set a Workstream Model. Helpers use Hermes' own [`delegation.model`](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation#model-override) setting, or else the model of the chat that started them.

## Keeping the cost down

Workstreams aren't free. Each is a full conversation with its own history, results cost the Bot Chat a turn, and the helper model reads findings while several are open. Several small jobs can cost more as workstreams than in one chat.

These are in **Edit Bot > Work**:

| Setting | What it does |
| --- | --- |
| **Coordinate Work** | Turns workstreams off for this bot. Work already running carries on |
| **What It Does Itself** | *Quick Things Here* (the default) does up to 5 steps in the Bot Chat, or about a minute of them running, before handing over. *Everything Here* starts a workstream only when the work is long or you ask. *Only Coordinates* hands over the work itself and keeps what has to happen in the chat, such as questions to you, cards, maps and memory |
| **Steps in One Turn** | Raises those 5 steps to 10 or 20, with more time to match, so fewer small jobs become workstreams |
| **Running at Once** | 4 by default, from 1 to 12 |
| **Workstream Model** | Runs workstreams on a cheaper model than the Bot Chat |
| **Between Workstreams** | *Off* stops the helper model |
| **Watch Model** | The helper model. It's the bot's own model until you pick another, and a small one is enough |
| **Watch Budget** | Limits the helper's reads and the wakeups it causes per hour, where your version of Conduit shows it. It isn't a cap on total spending |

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
- **Workstreams can pass each other findings directly**, on the same terms.
- **A workstream says for itself when it's waiting or done**, and its result reaches the Bot Chat without an extra turn to retell it.

Conduit 2.8.0 and later for iPhone and iPad turns this on for the Hermes it connects to. That version wasn't on the App Store when this was written. Each bot has its own switch in Edit Bot > Work, which always wins. Conduit for desktop 1.2.5 has the same switch, but doesn't turn the beta on by itself.

## More detail

- [Bot workstreams](https://github.com/kaishi00/hermes-conduit-notifier#bot-workstreams) in the plugin's README: every rule, limit, command and route
- [Subagent delegation](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation), including [what survives a restart](https://hermes-agent.nousresearch.com/docs/user-guide/features/delegation#lifetime-and-durability), in the Hermes docs
- [Kanban compared with `delegate_task`](https://hermes-agent.nousresearch.com/docs/user-guide/features/kanban#kanban-vs-delegate_task) in the Hermes docs
- [Profiles, bots and subagents](https://hermes-agent.nousresearch.com/docs/user-guide/profiles#profiles-agents-and-bots) in the Hermes docs
