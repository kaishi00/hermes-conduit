#!/usr/bin/env python3
"""Check the feature guides (docs/guides/*.json) and the feature map's
Discovery lines that link them. docs/guides/README.md has the format.

A guide says how people find a feature and get to a first success with it.
What one calls available has to be there: its code (and the name after a #),
its tip in the app's list of tips, the screen it opens, its texts in every
language and its pictures. A planned one claims nothing, so only its words
are checked.

This repo's side fails when it doesn't hold. The desktop's side is read from
hermes-conduit-desktop's main, as the feature map's desktop/ paths are, but a
guide the PR doesn't change (--changed) only warns there: a desktop merge
shouldn't fail every open PR here. If GitHub can't be reached it warns too.

--coverage writes the report of what has no guide yet, and never fails.
--pr-section reads a PR's description from PR_BODY and says what its
Discovery section is missing. It's a hint, and never fails either. The
description is the author's, so none of it is repeated.
--app desktop --desktop-root . is for hermes-conduit-desktop, whose PRs hear
when they move something a guide names.
"""

import argparse
import glob
import importlib.util
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GUIDES = "docs/guides"
LEVELS = ("hint", "showcase", "guided")
STATUSES = ("available", "planned", "gap", "not applicable")
APPS = {"ios": "iPhone", "desktop": "desktop"}
TEXTS = ("title", "feature", "benefit", "discover", "success")
GUIDED = ("ready", "resume")
FIELDS = {"title", "level", "feature", "benefit", "discover", "needs", "ready", "setup", "resume",
          "success", "apps"}
APP_FIELDS = {"status", "note", "tip", "opens", "code", "strings", "assets"}
DISCOVERY = "**Discovery:**"
LINK = re.compile(r"\b(Hint|Showcase|Guided)( \(planned\))?:? `docs/guides/([a-z0-9-]+)\.json`")
ANY_LINK = re.compile(r"docs/guides/([^`\s/]+)\.json")
SETTINGS_LINK = re.compile(r"^conduit://settings/([a-z]+)$")
APP_LINK = "Conduit/Services/ConduitAppLink.swift"
TIPS = {"ios": "Conduit/Views/TipQueue.swift", "desktop": "desktop/src/renderer/src/state/tips.ts"}
DESKTOP_STRINGS = "desktop/src/shared/strings.json"
DESKTOP_LANGUAGES = "desktop/src/shared/i18n.ts"


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fm = load("check_feature_map", "check-feature-map.py")
pr = load("check_pr_desktop", "check-pr-desktop.py")


class Files:
    """The app's files: this checkout's, and the desktop's from a checkout or
    its main on GitHub."""

    def __init__(self, root, desktop_root=None):
        self.root, self.desktop_root, self.kept = root, desktop_root, {}

    def read(self, path):
        """The file's bytes, or None when it isn't there. Raises
        fm.Unreachable when GitHub can't say."""
        if path not in self.kept:
            self.kept[path] = self._read(path)
        return self.kept[path]

    def _read(self, path):
        if path.startswith(fm.DESKTOP_PREFIX):
            inside = path[len(fm.DESKTOP_PREFIX):]
            if self.desktop_root is None:
                return fm.read_main(fm.SIBLING_REPOS[fm.DESKTOP_PREFIX], inside)
            return self._local(self.desktop_root, inside)
        return self._local(self.root, path)

    @staticmethod
    def _local(root, path):
        # A guide may come from a PR: never a file outside the checkout.
        full = os.path.realpath(os.path.join(root, path))
        if os.path.commonpath([full, os.path.realpath(root)]) != os.path.realpath(root) \
                or not os.path.isfile(full):
            return None
        with open(full, "rb") as fh:
            return fh.read()

    def text(self, path):
        data = self.read(path)
        return None if data is None else data.decode("utf-8", "replace")


def tips(files, app):
    """The ids in the app's list of one-time tips, in their order."""
    text = files.text(TIPS[app]) or ""
    if app == "ios":
        found = re.search(r"\border: \[String\] = \[([^\]]*)\]", text)
        return re.findall(r"(\w+)(?:\(\))?\.id\b", found.group(1)) if found else []
    found = re.search(r"\bTIPS = \[([^\]]*)\]", text)
    return re.findall(r"['\"](\w+)['\"]", found.group(1)) if found else []


def _said(localization):
    """Whether every value of a String Catalog language is there and translated."""
    if not isinstance(localization, dict):
        return False
    units = []

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("stringUnit"), dict):
                units.append(node["stringUnit"])
            for value in node.values():
                walk(value)
    walk(localization)
    return bool(units) and all(unit.get("value") and unit.get("state") == "translated" for unit in units)


def ios_strings(root):
    """{key: the shipped languages it isn't translated into}"""
    drafts = set()
    try:
        import plistlib
        with open(os.path.join(root, "Conduit", "Info.plist"), "rb") as fh:
            drafts = set(plistlib.load(fh).get("ConduitDraftLanguages", []))
    except OSError:
        pass
    catalogs = []
    for path in [os.path.join(root, "Conduit", "Localizable.xcstrings"),
                 *sorted(glob.glob(os.path.join(glob.escape(root), "Conduit", "Strings", "*.xcstrings")))]:
        try:
            with open(path, encoding="utf-8") as fh:
                catalogs.append(json.load(fh))
        except OSError:
            continue
    languages = {language for catalog in catalogs for entry in catalog["strings"].values()
                 for language in entry.get("localizations", {})} - drafts
    return {key: sorted(language for language in languages - {catalog.get("sourceLanguage", "en")}
                        if not _said(entry.get("localizations", {}).get(language)))
            for catalog in catalogs for key, entry in catalog["strings"].items()}


def desktop_strings(files):
    """As ios_strings, or None when the catalog or its languages don't read:
    the texts can't be checked then, and saying they hold would be wrong."""
    try:
        catalog = json.loads(files.text(DESKTOP_STRINGS) or "")
    except ValueError:
        return None
    found = re.search(r"\bLANGUAGES = \[([^\]]*)\]", files.text(DESKTOP_LANGUAGES) or "")
    languages = set(re.findall(r"['\"]([\w-]+)['\"]", found.group(1))) - {"en"} if found else set()
    if not languages or not isinstance(catalog, dict):
        return None
    return {key: sorted(language for language in languages if not (isinstance(said, dict) and said.get(language)))
            for key, said in catalog.items()}


def words(value):
    return isinstance(value, str) and bool(value.strip())


def word_list(value):
    return isinstance(value, list) and all(words(item) for item in value)


def shape_problems(guide):
    """What's wrong with a guide's own words, whatever the apps have."""
    if not isinstance(guide, dict):
        return ["it isn't a JSON object."]
    found = [f"it has no {field}." for field in TEXTS if not words(guide.get(field))]
    unknown = sorted(set(guide) - FIELDS)
    if unknown:
        found.append(f"it has fields nothing reads: {', '.join(unknown)}.")
    if guide.get("level") not in LEVELS:
        found.append(f"its level is one of {', '.join(LEVELS)}. A change that needs no guide says None in "
                     "its PR and has no file.")
    if not word_list(guide.get("needs")):
        found.append("needs lists what has to be there first, or [] for nothing.")
    if "setup" in guide and not word_list(guide["setup"]):
        found.append("setup lists its steps, each in words.")
    if guide.get("level") == "guided":
        found += [f"a guided one has {field}." for field in GUIDED if not words(guide.get(field))]
        if not guide.get("setup"):
            found.append("a guided one has setup, its steps.")
    apps = guide.get("apps")
    if not isinstance(apps, dict) or set(apps) != set(APPS):
        return found + [f"apps has {' and '.join(APPS)}, each with a status."]
    for app, side in apps.items():
        if not isinstance(side, dict) or side.get("status") not in STATUSES:
            found.append(f"{app}'s status is one of {', '.join(STATUSES)}.")
            continue
        status, claims = side["status"], set(side) & {"tip", "opens", "code", "strings", "assets"}
        unknown = sorted(set(side) - APP_FIELDS)
        if unknown:
            found.append(f"{app} has fields nothing reads: {', '.join(unknown)}.")
        if "note" in side and not words(side["note"]):
            found.append(f"{app}'s note is empty.")
        if status in ("gap", "not applicable") and not words(side.get("note")):
            found.append(f"{app} says {status}, so its note says why.")
        if status != "available" and claims:
            found.append(f"{app} is {status}, so it can't name its {', '.join(sorted(claims))} yet.")
        if status == "available":
            if not side.get("code"):
                found.append(f"{app} is available, so it names its code.")
            found += [f"{app}'s {field} is a list." for field in ("code", "strings", "assets")
                      if field in side and not word_list(side[field])]
            found += [f"{app}'s {field} is empty." for field in ("tip", "opens")
                      if field in side and not words(side[field])]
    return found


def place_problem(files, app, place):
    """What's wrong with a path, or a path#name, or None."""
    path, _, name = place.partition("#")
    if path.startswith(fm.DESKTOP_PREFIX) != (app == "desktop"):
        return f"{path} isn't the {APPS[app]} app's: desktop paths start with desktop/, and only those."
    text = files.text(path)
    if text is None:
        return f"{path} isn't there."
    if name and name not in text:
        return f"{path} has no {name!r}."
    return None


def side_problems(files, app, side, strings):
    """What an available side names that the app doesn't have."""
    found = [place_problem(files, app, place) for place in side["code"]]
    opens = side.get("opens")
    if opens:
        link = SETTINGS_LINK.match(opens)
        if not link:
            problem = place_problem(files, app, opens)
        elif app != "ios":
            problem = f"it opens {opens}, which only the iPhone app follows."
        else:
            enum = re.search(r"enum SettingsLink\b.*?\n    }", files.text(APP_LINK) or "", re.DOTALL)
            problem = None if enum and re.search(rf"^\s*case {link.group(1)}$", enum.group(0), re.MULTILINE) \
                else f"it opens {opens}, which SettingsLink in {APP_LINK} doesn't have."
        found.append(problem)
    if side.get("tip") and side["tip"] not in tips(files, app):
        found.append(f"its tip {side['tip']} isn't in {TIPS[app]}'s order.")
    texts = strings() if side.get("strings") else {}
    if texts is None:
        found.append(f"its texts couldn't be checked: {DESKTOP_STRINGS} or the languages in {DESKTOP_LANGUAGES} "
                     "don't read.")
    for key in side.get("strings", []) if texts is not None else []:
        missing = texts.get(key)
        if missing is None:
            found.append(f"no catalog has the text {key!r}.")
        elif missing:
            found.append(f"the text {key!r} isn't translated into {', '.join(missing)}.")
    for path in side.get("assets", []):
        problem = place_problem(files, app, path)
        found.append(problem or (None if files.read(path) else f"{path} is empty."))
    return [problem for problem in found if problem]


def planned(guide):
    """Whether no app has it yet."""
    return not any(side.get("status") == "available" for side in guide["apps"].values())


def discovery_lines(map_text):
    """[(line number, entry name, the Discovery text, problem or None)]"""
    found = []
    for number, name, lines in fm.entries(map_text):
        at = [index for index, (_, line) in enumerate(lines) if line.startswith(DISCOVERY)]
        if not at:
            continue
        where = lines[at[0]][0]
        text = []
        for _, line in lines[at[0]:]:
            if not line.strip():
                break
            text.append(line.strip())
        problem = None
        if len(at) > 1:
            problem = "has two Discovery lines."
        else:
            before = [line for _, line in lines[:at[0]]]
            if not any(line.startswith("**Desktop app:**") for line in before) \
                    or any(line.startswith("**Code**") for line in before):
                problem = "has its Discovery line out of place: it goes between Desktop app and Code."
        found.append((where, name, " ".join(text)[len(DISCOVERY):].strip(), problem))
    return found


def map_problems(map_text, guides):
    """[(line number, problem)] where the map and the guides disagree."""
    found, linked = [], {}
    names = {name for _, name, _ in fm.entries(map_text)}
    for number, name, text, problem in discovery_lines(map_text):
        if problem:
            found.append((number, f"{name!r} {problem}"))
            continue
        links = LINK.findall(text)
        if text.lower().startswith("none"):
            if not text[4:].strip(" :.,;-") or ANY_LINK.search(text):
                found.append((number, f"{name!r}: Discovery says None, so it says why and links no guide."))
            continue
        if not links or len(links) != len(ANY_LINK.findall(text)):
            found.append((number, f"{name!r}: Discovery says None and why, or its level and its guide for each, "
                                  "\"Hint `docs/guides/arrange-bots.json`\", with (planned) after the level "
                                  "when no app has it."))
            continue
        for level, later, guide_id in links:
            guide = guides.get(guide_id)
            if guide is None:
                found.append((number, f"{name!r} links docs/guides/{guide_id}.json, which isn't there or "
                                      "doesn't read."))
                continue
            linked.setdefault(guide_id, set()).add(name)
            if guide["level"] != level.lower():
                found.append((number, f"{name!r} calls {guide_id} {level}, and the guide says {guide['level']}."))
            if bool(later) != planned(guide):
                found.append((number, f"{name!r}: {guide_id} is {'planned' if planned(guide) else 'available'}, "
                                      f"so the line {'says' if planned(guide) else 'doesn’t say'} (planned)."))
    for guide_id, guide in sorted(guides.items()):
        if guide["feature"] not in names:
            found.append((1, f"docs/guides/{guide_id}.json is for {guide['feature']!r}, which no entry is called."))
        elif guide["feature"] not in linked.get(guide_id, ()):
            found.append((1, f"docs/guides/{guide_id}.json is for {guide['feature']!r}, whose Discovery line "
                             "doesn't link it."))
    return found


def read_guides(root):
    """({id: guide} for those that read, [(id, problem)])"""
    guides, found = {}, []
    for path in sorted(glob.glob(os.path.join(glob.escape(root), GUIDES, "*.json"))):
        guide_id = os.path.basename(path)[:-len(".json")]
        if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", guide_id):
            found.append((guide_id, "its name is lowercase words joined by hyphens."))
            continue
        try:
            with open(path, encoding="utf-8") as fh:
                guide = json.load(fh)
        except ValueError as error:
            found.append((guide_id, f"it isn't valid JSON ({error})."))
            continue
        problems = shape_problems(guide)
        found += [(guide_id, problem) for problem in problems]
        if not problems:
            guides[guide_id] = guide
    return guides, found


def coverage(map_text, guides, listed):
    """The report of what has no guide, in Markdown. `listed`: each app's tips."""
    said = {name: text for _, name, text, _ in discovery_lines(map_text)}
    entries = [(name, " ".join(line for _, line in lines if not line.startswith("**Checked:**")))
               for _, name, lines in fm.entries(map_text)]
    out = ["### Feature discovery coverage", "",
           f"{len(said)} of {len(entries)} feature map entries say how people find them. The rest may need "
           "nothing: many are fixes to how something works, and nobody has looked yet.", "",
           "| Guide | Level | " + " | ".join(APPS.values()) + " |", "|---|---|" + "---|" * len(APPS)]
    for guide_id, guide in sorted(guides.items(), key=lambda item: (planned(item[1]), item[0])):
        out.append(f"| {guide_id} | {guide['level']} | "
                   + " | ".join(guide["apps"][app]["status"] for app in APPS) + " |")
    alone = [f"`{tip}` ({APPS[app]})" for app, ids in listed.items() for tip in ids
             if not any(guide["apps"][app].get("tip") == tip for guide in guides.values())]
    if alone:
        out += ["", f"Tips with no guide: {', '.join(alone)}."]
    unsaid = [(name, text) for name, text in entries if name not in said]
    for title, wanted in (("Not looked at, and the README is among what they name", True),
                          ("Not looked at, the rest", False)):
        names = [name for name, text in unsaid if ("README.md" in text) == wanted]
        if names:
            out += ["", f"<details><summary>{title}: {len(names)}</summary>", "",
                    *(f"- {name}" for name in names), "", "</details>"]
    return "\n".join(out) + "\n"


def section_hint(body, guides):
    """What a PR description's Discovery section is missing, or None. Fixed
    words only: the description is the author's."""
    body = re.sub(r"<!--.*?-->", "", (body or "").replace("\r\n", "\n"), flags=re.DOTALL)
    body = pr.unfenced(body)  # A template quoted in a code block isn't an answer.
    start = re.search(r"^##\s+Discovery\s*$", body, re.IGNORECASE | re.MULTILINE)
    if not start:
        return ("This description has no Discovery section. That's fine for a fix. A new feature adds "
                "\"## Discovery\" with None and why, or Hint, Showcase or Guided and its guide.")
    rest = body[start.end():]
    after = re.search(r"^##\s", rest, re.MULTILINE)
    said = (rest[:after.start()] if after else rest).strip()
    answer = re.match(r"[\s>*_-]*(none|hint|showcase|guided)\b[\s:.,;()*_-]*(.*)", said, re.IGNORECASE | re.DOTALL)
    if not answer:
        return "The Discovery section starts with None, Hint, Showcase or Guided."
    if answer.group(1).lower() == "none":
        return None if answer.group(2).strip() else "The Discovery section says None, so it says why."
    if not re.search(r"docs/guides/[a-z0-9-]+\.json", said) \
            and not any(re.search(rf"(?<![\w-]){re.escape(guide_id)}(?![\w-])", said) for guide_id in guides):
        return ("The Discovery section names no guide: say which docs/guides/<id>.json in hermes-conduit it "
                "uses or adds.")
    return None


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", default=os.path.join(HERE, os.pardir))
    parser.add_argument("--desktop-root", help="read the desktop's files in this checkout, not on GitHub")
    parser.add_argument("--app", choices=sorted(APPS), help="check only this app's side, and only warn")
    parser.add_argument("--changed", help="a file with the PR's changed paths, one per line")
    parser.add_argument("--coverage", action="store_true", help="write the report of what has no guide")
    parser.add_argument("--pr-section", action="store_true", help="check PR_BODY's Discovery section")
    args = parser.parse_args(argv)

    guides, broken = read_guides(args.repo_root)
    if args.pr_section:
        hint = section_hint(os.environ.get("PR_BODY", ""), guides)
        print(hint or "The Discovery section says how people find this.")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if hint and summary:
            with open(summary, "a", encoding="utf-8") as fh:
                fh.write(f"### Discovery\n\n{hint} It's a hint, and never fails a PR.\n")
        return 0
    with open(os.path.join(args.repo_root, fm.MAP), encoding="utf-8") as fh:
        map_text = fh.read()
    files = Files(args.repo_root, args.desktop_root)

    if args.coverage:
        listed = {}
        for app in APPS:
            try:
                listed[app] = tips(files, app)
            except fm.Unreachable:
                print("The desktop's tips couldn't be read on GitHub, so they aren't in this report.\n")
        print(coverage(map_text, guides, listed), end="")
        return 0

    changed = None
    if args.changed:
        with open(args.changed, encoding="utf-8") as fh:
            changed = set(fh.read().split("\n"))
    errors, warnings = [], []

    def told(problem, guide_id, fails):
        (errors if fails else warnings).append((f"{GUIDES}/{guide_id}.json", 1, problem))

    if not args.app:
        for guide_id, problem in broken:
            told(problem, guide_id, True)
        errors += [(fm.MAP, number, problem) for number, problem in map_problems(map_text, guides)]
    kept = {}

    def strings(app):
        if app not in kept:
            kept[app] = ios_strings(args.repo_root) if app == "ios" else desktop_strings(files)
        return kept[app]

    for app in [args.app] if args.app else APPS:
        try:
            for guide_id, guide in guides.items():
                side = guide["apps"][app]
                if side["status"] != "available":
                    continue
                fails = not args.app and (app == "ios" or changed is None or f"{GUIDES}/{guide_id}.json" in changed)
                for problem in side_problems(files, app, side, lambda: strings(app)):
                    told(f"{APPS[app]}: {problem}", guide_id, fails)
            for tip in tips(files, app):
                if not any(guide["apps"][app].get("tip") == tip for guide in guides.values()):
                    warnings.append((TIPS[app], 1, f"the tip {tip} has no guide in {GUIDES}/."))
        except fm.Unreachable as error:
            print(f"::warning::Couldn't read hermes-conduit-desktop on GitHub ({error}); the guides' desktop "
                  "side wasn't checked.")

    for kind, found in (("warning", warnings), ("error", errors)):
        for path, line, problem in sorted(found):
            # A guide may be a PR's: its words and its name never start a
            # workflow command, or another property of this one.
            said = f"{os.path.basename(path)}: {problem}".replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
            print(f"::{kind} file={re.sub(r'[^A-Za-z0-9_./-]', '?', path)},line={line}::{said}")
    if errors:
        return 1
    print(f"{GUIDES}: {len(guides)} guides, {sum(not planned(guide) for guide in guides.values())} of them in an "
          f"app, {len(warnings)} warnings.")
    return 0


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main())
