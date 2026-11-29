# Localization

Conduit's UI languages are data, not code. Adding a language means adding
its translations to the String Catalogs and passing CI; no Swift or tooling
change is needed.

## Where the languages come from

- **Source language**: `en`, the catalogs' `sourceLanguage` and the app's
  development region. Catalog keys are the English source strings, and any
  key a language lacks falls back to them.
- **Shipped languages**: every other language that appears in
  `Conduit/Localizable.xcstrings`, a feature table in `Conduit/Strings/`,
  `AppShortcuts.xcstrings` or `InfoPlist.xcstrings`, except drafts. At runtime `AppLocalizations` reads
  them from the built app's lproj folders, and the App language picker
  offers System Default plus each one, labelled by its own translation of
  the `Name of this language` entry.
- **Draft languages**: identifiers listed in `Conduit/Info.plist` under
  `ConduitDraftLanguages`. A draft can be partial. The last build phase
  (`scripts/strip-draft-localizations.py`) removes its lproj from the app,
  so it is not listed on the App Store, not offered in iOS Settings or the
  picker, and never shown under System Default.

## Adding a language

1. Add the language to `Localizable.xcstrings` in Xcode's catalog editor.
   Use the identifier Xcode offers: the bare language code (`ja`, `fr`)
   unless a regional or script variant is deliberate (`pt-BR`, `zh-Hant`).
2. While the translation is incomplete, add the identifier to
   `ConduitDraftLanguages`. Drafts can land on `main` in small pieces.
3. Translate every entry in every catalog (Localizable, the feature
   tables, AppShortcuts and InfoPlist). Translate
   `Name of this language` as the language's own name (for example 日本語).
   `Built-in stop phrases` and `Built-in end conversation phrases` are the
   spoken Stop and goodbye phrases Voice listens for in that language:
   write what a speaker would actually say, lowercase, separated by `|`
   (English: `stop|stop talking|be quiet`).
4. Run `python3 scripts/check-l10n-coverage.py --repo-root .`. It lists
   what is missing or malformed and says when a draft is complete.
5. Remove the identifier from `ConduitDraftLanguages`. The language now
   ships. If a local build doesn't show it in the picker, clean the build
   folder once: the strip phase deleted its lproj from the earlier build.

To preview a draft in the simulator, remove it from `ConduitDraftLanguages`
in your working copy only.

## Feature tables

The app's strings are split into feature String Catalogs (issue 823), so
pull requests in different features add keys to different files and stop
conflicting in one huge catalog:

| Table | Holds the strings of |
|---|---|
| `Conduit/Strings/Bots.xcstrings` | Bots, Bot Chat, delegation, capabilities, skills, tools and plugins pages, helper models |
| `Chat.xcstrings` | Chats list, the chat screen, composer, transcript, cards, sidebar, workspace and artifacts |
| `Connection.xcstrings` | sign-in, connection setup and repair, dashboards, gateway restart, credentials, custom headers, certificates |
| `Notifications.xcstrings` | the Conduit plugin, push notifications, reply sources, crash reports |
| `Phone.xcstrings` | phone sync, Health, location, Shortcuts and App Intents, Ask Hermes about the screen |
| `Pulse.xcstrings` | Pulse, its settings and looks |
| `Rooms.xcstrings` | rooms, group chats, Multiplayer people, links and invites |
| `Settings.xcstrings` | Settings pages that belong to no other feature: models, providers, usage, appearance, app language |
| `Tasks.xcstrings` | Kanban and scheduled jobs |
| `Voice.xcstrings` | voice modes, live calls, dictation, read aloud, wake phrase |
| `WatchCarPlay.xcstrings` | the iPhone side of the Apple Watch and CarPlay |
| `Conduit/Localizable.xcstrings` | the shared table: keys more than one feature uses, SwiftUI literal keys, and everything Shared/ and the extensions read |

`LocalizationTable` (`Conduit/Services/AppLanguage.swift`) has a case for
each, and a call names one:

```swift
AppLocalization.string("Voice replies", table: .voice)
AppLocalization.string("Cancel")   // no table: Localizable
```

- **A file belongs to one feature.** Its calls name that feature's table,
  or none for a shared key. A new string goes where the file's other
  calls go; a new file takes its feature's table.
- **A key lives in one table.** When a second feature starts using a key,
  move it to Localizable and drop `table:` from its calls:
  `python3 scripts/l10n.py move "Voice replies" --catalog Conduit/Strings/Voice.xcstrings --to Conduit/Localizable.xcstrings`.
  The checker names the table a key is in when a call looks in the wrong one.
- **Only the app's own sources name a table.** `Shared/`, the extensions
  and the files the Watch compiles too carry only Localizable, so their
  keys stay there. So do SwiftUI literal keys (`Text("…")`,
  `Button("…")`), which always look in Localizable.
- A new feature table is a new `LocalizationTable` case and its catalog
  in `Conduit/Strings/`, in the same change.

Xcode's string extraction stays off (`SWIFT_EMIT_LOC_STRINGS: NO` in
`project.yml`): the compiler can't see which table a call names, so it
would copy every feature key back into Localizable. New keys go in with
worksheets, below.

## Translating with worksheets

The catalogs are large JSON files, so translate through
`scripts/l10n.py` rather than editing them by hand. Each worksheet entry
names its `catalog`, a feature table included, and a new key's entry
names the table its call site does:

```sh
python3 scripts/l10n.py export de -o de.json   # what German still lacks
# fill in each entry's "translation", then:
python3 scripts/l10n.py import de.json
python3 scripts/check-l10n-coverage.py --repo-root .
```

Each worksheet entry carries the English `source`, the plural `forms` the
language needs when the source varies by plural, and `where` the app uses
the string. A plural translation is an object with one value per form
(`{"one": "%lld Datei", "other": "%lld Dateien"}`). `export --all`
includes what is already translated, which is the easy way to hand a
whole language to a reviewer. A new UI string needs every shipped
language: write a worksheet per language with the new key and
`import --create` them together. `rename` and `remove` keep translations
in step when a call site's wording or placeholder types change.

## Counts and plurals

A number the text counts goes into the key as an `Int` (`%lld`) and the
English source varies it by plural, even when both English forms read
the same: other languages need their own forms (Russian and Polish have
four). One plural drives a whole string, so a key holds at most one
count. Everything else stays out of plural rules:

- A number that isn't counted (an HTTP status, a process id, a
  position) goes in as `String(x)`, a `%@`.
- A key that varies by plural holds the count and nothing else: a
  whole-string plural is defined for one argument. Put a name or a second
  number in its own string and join them in code ("Show %lld more rows"
  then "(%@ of %@ left)"; "%lld active" · "%lld inactive").
- A number shown as a label needs no plural forms: alone in parentheses
  at the end ("Runs (%lld)") or ending the string after a colon
  ("Jobs: %lld").

Never build the singular in code (`count == 1 ? "1 task" : "…tasks"`):
put both forms in the catalog. The checker reads an interpolation as an
`Int` from its shape (`.count`, a name ending in `Count`, `Int(…)`), so
write counts that way; a plain `\(remaining)` is read as `%@` and never
finds its key at runtime.

Durations and lists Conduit formats itself use
`AppLocalization.formattingLocale`, so they follow the UI language
(`DateComponentsFormatter`, `.formatted(.list(…))`).

## Whole sentences

Give each sentence its own key. A verb or a name dropped into a shared
sentence ("Could not %@ this conversation" with "archive", "open in %@"
with "a Hermes terminal") can't be translated well: most languages
change the inserted word's form for each sentence it lands in. Write one
key per case and pick it in code (`ChatTakeoverState.openElsewhereMessage`).
`%@` is for names and values the user or server supplies.

One key has one translation, so a word used in two unrelated places
needs two wordings: the "Clear" voice style is an adjective, so the
Watch call log's button says "Clear Log".

A conditional label wraps each branch: `Text(active ? "Responding" :
"Finishing")` binds SwiftUI's verbatim `String` initializer, so neither
literal is looked up. Write `Text(active ? AppLocalization.string("Responding")
: AppLocalization.string("Finishing"))` (`String(localized:)` in the Watch
app).

The same holds for any `String` that ends up on screen: a custom view's
`title: String`, a helper's `_ title: String`, a `?? "Fallback"`, an
error's `errorDescription`, a state variable shown with `Text(error)`.
Wrap the literal where it is written, and compare enum cases or other
language-independent values, never displayed text (`if case .ready =
availability`, not `availability.title == "Ready"`).

## Notifications

The Notification Service Extension writes every encrypted push's words in
the App Language (#1144), from the app's catalog (`NotificationCopy`,
`ConduitNotificationService/NotificationLocalization.swift`). The app
mirrors its App Language into the notifications App Group for it. The
phone writes the chrome and the host sends the content: the title comes
from the event type, or from the `title_label` the notifier plugin sends,
joined with the chat's `session_title` and where the chat lives
(`place`: its scheduled job, workstream or project, which the host sends
as written), and the subtitle names the profile. How much of that shows is Show in notifications (Chat names until the
user picks one): Generic keeps
the generic title and body for the type; Chat names shows the title
Conduit writes and the profile over the generic body; Full previews adds
the host's own text as the body. A plaintext
push from a pairing without encryption still shows the relay's English
copy.

## Hermes' approval texts

Hermes writes an approval's explanation in English. The texts it is known
to write (a flagged command's pattern, the protected-file warning, the
consent prompts) are keys in both `Conduit/Localizable.xcstrings` and
`ConduitWatch/Localizable.xcstrings`, and `HermesApprovalText`
(`Shared/Approvals/`) shows them in the App Language on every card, voice
line, notification and the Watch (#1589). A text it doesn't know shows as
Hermes sent it. When Hermes adds or rewords one, add its English as Hermes
writes it to `HermesApprovalText` and translate it in both catalogs.

## What CI checks

`check-l10n-coverage.py` runs in CI's `Validate & self-test` job:

- every localizable call site resolves to a key in the table it names
  (Localizable when it names none) whose placeholder types (`%@` vs
  `%lld`) match what the code passes;
- each `LocalizationTable` case has its catalog in `Conduit/Strings/` and
  each catalog there its case; a key lives in one of the app's tables; a
  Swift file names at most one feature table; only the app's own
  sources under `Conduit/` name one; and no feature-table key is spelled
  as a literal in `Shared/` or an extension, whose own lookup helpers
  (`WidgetLocalization`) read only Localizable;
- every shipped language translates every key in every catalog, with
  state `translated` and a non-empty value;
- every integer placeholder is a count with English plural forms, one per
  key (labels excepted, see above), and no count is passed as
  `String(count)` in front of a plural noun;
- no SwiftUI title gets a raw string literal as a ternary branch;
- no raw string literal reaches one of Conduit's own String display
  parameters (`STRING_DISPLAY_PARAMETERS` in the checker:
  `SettingsMetricRow(label:value:)`, `ConduitSettingsSection(title:)`,
  `homeSection(_:)` and other views and helpers that show a `String` with
  `Text(title)`), directly, as a ternary branch, as an operand of a `??`
  chain or in an array; no display property (`STRING_DISPLAY_PROPERTIES`:
  `displayName`, `label`, `errorDescription`, …) returns one or joins one
  on with `+`; and no ternary or `??`
  inside an interpolation of a localized string produces one
  (`"\(isUser ? "You" : name): \(text)"`). Brand names are allowed
  (`DISPLAY_BRAND_NAMES`). A new view or helper that shows a `String`
  parameter belongs in the list, and a computed string only written to
  logs takes a name outside it (`logLabel`, not `label`);
- where the English source varies a key by plural, every shipped language
  provides each plural form its own rules use (French: one, many, other;
  Japanese: other). The table is `PLURAL_CATEGORIES` in the checker,
  generated from CLDR; a language CLDR doesn't know only needs `other`, and
  the checker says so;
- every permission prompt (`NS…UsageDescription`) in the app's and the
  Watch's `Info.plist` has an entry in the `InfoPlist.xcstrings` beside it;
- each language is spelled the same way in every catalog;
- every value in every language, drafts included, keeps the key's
  placeholders in the same order, or reorders all of them with positional
  ones (`%2$lld … %1$@`; mixing `%1$@` with a bare `%lld` fails), and has no
  literal `\uXXXX` escapes;
- no catalog repeats a key.

The unit tests in `AppLanguageTests` run over whatever languages the build
ships, so a new language is covered without editing them.

## What never localizes

Protocol and configuration values stay byte-identical in every language:
slash command names, config option values such as `auto`, `native`,
`manual` and `smart`, and speech, transcription and provider language
settings. Only their display labels go through the catalog (for config
values, `ProfileConfigValueDisplay`). `ConfigFieldLocalizationTests` and
`AppLanguageTests` check this under every shipped language.
