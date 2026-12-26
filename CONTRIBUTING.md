# Contributing to hermes-conduit

Conduit is the iPhone, iPad and Apple Watch app for Hermes Agent, with
CarPlay. Its plugin and push relay are
[hermes-conduit-notifier](https://github.com/kaishi00/hermes-conduit-notifier).

## Connected features

Many features have siblings: the same behavior in each voice mode, on the
Watch and in CarPlay, in group rooms, or in the notifier.
[docs/FEATURE_MAP.md](docs/FEATURE_MAP.md) lists them, feature by feature.
Nobody tends it separately: each PR that changes a feature keeps its entry
current.

1. Before changing a feature, find its entry in the map and put every sibling
   on your plan before writing code.
2. Follow the entry's rulings. Changing a ruling is the maintainer's call;
   record their decision in the entry, with the date and the PR.
3. In the PR, fill in Siblings: each one done, not needed (and why), or a gap
   left open for the maintainer to decide. "No mapped feature" is only for a
   change with no siblings. A refactor that changes no behavior and no
   user-facing or model-facing text (moving code, or changing how state is
   stored or observed) has none and needs no new entry; if it moves code an
   entry's Code lists, it updates those paths and that entry's Checked line.
4. Update the entry in the same PR: its siblings, code paths, rulings, the gaps
   opened or closed, and the Checked line, which names this PR (CI fails an
   entry the PR adds or edits whose Checked line doesn't; on a PR into
   `linked-rooms` or `all-live` that merges main, an entry main changed since
   that branch last took it that matches main's copy came in with main and
   keeps main's line). A feature with siblings and no entry gets one in that
   PR. A fix that brings a sibling in line with an earlier change it missed
   adds that sibling to the entry, so the next change reaches it.
5. Text that describes a behavior is one of its siblings: Settings captions,
   the briefings and tool results models read, the notifier's tool
   descriptions, README.md and docs/. List them in Siblings with the rest.
6. Conduit for desktop
   ([hermes-conduit-desktop](https://github.com/kaishi00/hermes-conduit-desktop))
   is a sibling of every feature it draws. Each entry's Desktop app line says
   whether it has the feature: has it or partly (naming where), not applicable
   (Watch, CarPlay, widgets and other phone-only features), gap (what's
   missing) or unchecked. The PR's Desktop section says Done (the desktop PR),
   Not needed (why) or Follow-up (the desktop issue or PR, or the entry whose
   Desktop app line records the gap), and CI fails a PR without one. A change
   to a feature the desktop has makes the desktop change too, or records the
   gap; keep the desktop compatible where it's cheap, but never hold or narrow
   a Conduit feature for it (Eric, 2026-11-11). The Desktop app line is left
   out of the Checked rule, so a desktop PR catching a feature up can flip it
   from gap to has it without a Checked line.

CI lists the entries a PR likely touches, picked from its changed paths, in the
summary of the `Desktop section` check. It's a hint: it can name an entry your
change doesn't touch and miss one whose Code doesn't list the file, and it
never fails a PR. To see it before you push:

    git diff --no-renames --name-only origin/main... | python3 scripts/affected-features.py

An entry may have a **Must preserve** list: behavior a change broke, or nearly
broke, that a test or a review showed working. Check your change against it.
It's optional, and grows one case at a time: add a line when a review finds
one, with what shows it, and keep it to a few.

## How people find a feature

A feature nobody finds, or can't set up, isn't finished. A PR that adds
something people can do says in its Discovery section how they meet it:

- **None** and why: a fix, a refactor, something internal, or a change to what
  people already have. Most PRs are this.
- **Hint**: a gesture, a shortcut or a small control.
- **Showcase**: something worth seeing before trying.
- **Guided**: something that needs setup or learning. It checks what is
  already set up, skips those steps, and can be left and come back to.

Hint, Showcase and Guided name a guide in [docs/guides/](docs/guides/README.md):
the benefit, where people meet it, what it needs, the setup and the first
success. Use one that exists before adding one, and link it on the entry's
**Discovery** line in the map, between Desktop app and Code. That line is left
out of the Checked rule, as the Desktop app line is. A guide says for each app
whether it's available or only planned, and CI checks what it calls available:
the code, the tip, the screen, the texts in every language and the pictures.
Never change a setting, spend money or write to a chat's history to show a
feature. The section itself is never a gate, and a fix needs no tutorial.

## Checks

CI runs these on Linux in seconds (docs/CI.md has the rest of CI). To run
them before pushing:

    python3 scripts/check-feature-map.py --repo-root .
    python3 scripts/check-guides.py --repo-root .
    python3 scripts/check-l10n-coverage.py --repo-root .
    python3 scripts/plan-tests.py validate --repo-root . --baseline scripts/test-timings.json
    CONDUIT_CI_SKIP_BASH_WRAPPER_TESTS=1 python3 -m unittest discover -s scripts/tests -p 'test_*.py'

## VoiceOver and keyboard

Everything a tap does, VoiceOver can do, and what matters is said once.

- **Names.** Every control has one, starting with the words on it. Two that say
  the same (Approve) name what they act on. An icon alone needs
  `.accessibilityLabel`.
- **Taps.** Use a `Button`: VoiceOver and an iPad's keyboard both reach it. A
  tap gesture needs `.accessibilityAddTraits(.isButton)` at least, a drag an
  `.accessibilityAction`, and a range `.accessibilityAdjustableAction`. The one
  chosen gets `.isSelected`. `.accessibilityElement(children: .ignore)` hides the
  buttons inside: make the whole view the button, or offer each as an action.
- **Said by itself.** `Services/ChatAnnouncements.swift` says what the open chat
  waits on once, a finished reply once, and a card's error, only while that
  chat is what's on screen
  (`.announcesError`). Never announce what streams or ticks, a chat's history, a
  tool's raw output, an approval's command or a secret.
- **Headings.** A card's caption, a sheet's title and a reply's headings are
  headings, so VoiceOver can go from one to the next.
- **Focus.** Move VoiceOver only for something the user just asked for, never
  while they write.

`scripts/tests/test_accessibility_source_contract.py` checks part of this on
every PR. The app's own tests (`ChatAnnouncementsTests`,
`AccessibilityLabelAuditTests`) run nightly, not on a PR. Neither hears
anything: a PR says it was heard only if someone listened, and on which device.

## Fork PRs

Open a PR from a fork as a draft, and mark it ready when you've finished
pushing. The opencode reviews run on a trusted contributor's PR (the list in
`.github/workflows/opencode-review.yml`) once it's ready and on every push
after that, never while it's a draft. Anyone else's fork PR is reviewed after
a maintainer adds the `run-review` label. CI checks every push, once GitHub
no longer asks a maintainer to approve a first-time contributor's runs. The
Mac build waits for that same label, unless you're on the trusted list, since
all the repos share five Mac runners (Eric, 2026-12-23). Until then `CI Gate`
is red on a PR that needs that build and says so, which doesn't mean anything
is wrong with the PR. Adding the label starts the build.

## Review labels

A PR labeled `waiting on contributor` is waiting on its author. Push or comment
on the PR when you've answered it, and a workflow swaps the label for
`waiting on Eric`, so the maintainer knows it's his turn again. Putting
`waiting on contributor` back on takes `waiting on Eric` off. A reply inside a
review thread doesn't count, so also comment on the PR itself or push.
