# Feature guides

One file for each way Conduit introduces a feature: what it's for, where
people meet it, what it needs, and how they know it worked. A guide describes
an introduction; the apps don't read these files. A feature map entry links
its guides on its **Discovery** line, and `scripts/check-guides.py` checks
that what a guide calls available is really there.

## Which level

| Level | For | Example |
|---|---|---|
| None | A fix, a refactor, something internal, or a change to a feature people already have | no guide |
| Hint | A gesture, a shortcut or a small control | [arrange-bots](arrange-bots.json) |
| Showcase | Something worth seeing before trying | [group-chat-demo](group-chat-demo.json) (planned) |
| Guided | Something that needs setup or learning | [helper-model](helper-model.json), [finish-setup](finish-setup.json) |

Use a guide that exists before writing a new one. Pick the lightest level
that gets someone to the first success.

## Fields

- `title`, `level`, `feature` (the map entry's name)
- `benefit`: what the person gets, in their words, not how it works
- `discover`: where and when they meet it
- `needs`: what has to be there first (a provider, a permission, a plugin version); `[]` for nothing
- `success`: the first thing that shows it worked
- Guided also has `ready` (how it tells what is already set up, so those steps are skipped), `setup` (the steps) and `resume` (the way back after leaving)
- `apps`: `ios` and `desktop`, each with a `status`:
  - `available`: in that app's main now. Names its `code` (at least one), and where they apply its `tip`, the screen it `opens`, its `strings` and its `assets`
  - `planned`: wanted, and not in the app. A plan isn't a promise
  - `gap`: the other app has it and this one doesn't; `note` says what's missing
  - `not applicable`: `note` says why

A path may name something in the file after a `#`:
`Conduit/Views/BotFaceShape.swift#struct AvatarShapeTip`. Desktop paths start
with `desktop/`, as in the map. `opens` is such a path or a
`conduit://settings/` link. `strings` are the English texts as the app's
catalogs spell them.

## Checking

    python3 scripts/check-guides.py
    python3 scripts/check-guides.py --coverage

The first is what CI runs. The second lists what has no guide; Nightly puts
it in its summary, and it never fails.
