#!/usr/bin/env python3
"""Fail when Conduit's copy of the rich card files was never the plugin's.

Rich cards (maps and places) are defined once, in hermes-conduit-notifier's
cards/card-schema.json; its card-vectors.json holds the examples both test
suites run. Conduit ships byte-identical copies (Conduit/Cards/card-schema.json
for the app, ConduitTests/Fixtures/card-vectors.json for RichCardSchemaTests),
so the live models' show_on_screen and the chat's cards check exactly what
the plugin checks. The runtime a card's code runs in (cards/runtime.js) is
copied the same way. Change the plugin first, merge it, then copy the files
here.

A copy that is an earlier version of the plugin's file is only behind: the
check warns and passes, since every plugin change to these files would
otherwise turn main and every open PR red until its copy lands here. A copy
that matches no version on hermes-conduit-notifier main (of the newest 100)
fails: it was edited here, or the plugin's change isn't merged yet. A file
missing on main fails too. If GitHub can't be read the check warns and
passes, so an outage doesn't block every PR.
"""

import argparse
import http.client
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

PLUGIN_RAW = "https://raw.githubusercontent.com/kaishi00/hermes-conduit-notifier/{ref}/{path}"
# The commits on main that changed a file, newest first. A copy more than 100
# changes behind reads as one the plugin never had.
PLUGIN_COMMITS = ("https://api.github.com/repos/kaishi00/hermes-conduit-notifier/commits"
                  "?sha=main&per_page=100&path={path}")
# Conduit's copy -> the plugin's file.
COPIES = {
    os.path.join("Conduit", "Cards", "card-schema.json"): "cards/card-schema.json",
    os.path.join("ConduitTests", "Fixtures", "card-vectors.json"): "cards/card-vectors.json",
    # The card runtime interactive cards' code runs in (CardRuntime.swift).
    os.path.join("Conduit", "Cards", "card-runtime.js"): "cards/runtime.js",
}
UNREACHABLE = (OSError, http.client.HTTPException)


class Missing(Exception):
    """The file isn't on the plugin's main."""


def fetch(url, attempts=3):
    request = urllib.request.Request(url)
    # GitHub's API allows a shared runner few requests without a token.
    if os.environ.get("GH_TOKEN") and url.startswith("https://api.github.com/"):
        request.add_header("Authorization", f"Bearer {os.environ['GH_TOKEN']}")
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise Missing(url) from error
            if attempt == attempts - 1:
                raise
            print(f"fetch failed ({error}), retrying", file=sys.stderr)
        except UNREACHABLE as error:
            if attempt == attempts - 1:
                raise
            print(f"fetch failed ({error}), retrying", file=sys.stderr)
        time.sleep(2 ** attempt)


def git(root, *args):
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True).stdout


def versions(plugin_path, plugin_root=None):
    """Every version of the plugin's file on main, newest first. Of a
    checkout: every one its git history has, none when it has no history."""
    if plugin_root:
        try:
            commits = git(plugin_root, "log", "--format=%H", "--", plugin_path).decode().split()
        except subprocess.CalledProcessError:
            return
        for commit in commits:
            try:
                yield git(plugin_root, "show", f"{commit}:{plugin_path}")
            except subprocess.CalledProcessError:
                continue  # the commit that took the file away
        return
    for commit in json.loads(fetch(PLUGIN_COMMITS.format(path=plugin_path))):
        try:
            yield fetch(PLUGIN_RAW.format(ref=commit["sha"], path=plugin_path))
        except Missing:
            continue


def changes_behind(local, history):
    """How many of the plugin's changes the copy lacks, None when it was
    never the plugin's file."""
    return next((count for count, version in enumerate(history) if version == local), None)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", default=".")
    parser.add_argument("--plugin-root", help="read the plugin's files from this checkout instead of GitHub")
    args = parser.parse_args(argv)

    failed = False
    for name, plugin_path in COPIES.items():
        with open(os.path.join(args.repo_root, name), "rb") as fh:
            local = fh.read()
        try:
            if args.plugin_root:
                with open(os.path.join(args.plugin_root, plugin_path), "rb") as fh:
                    plugin = fh.read()
            else:
                plugin = fetch(PLUGIN_RAW.format(ref="main", path=plugin_path))
        except (Missing, FileNotFoundError):
            print(f"::error file={name}::{plugin_path} isn't on hermes-conduit-notifier main yet; "
                  "merge the plugin's change first.")
            failed = True
            continue
        except UNREACHABLE as error:
            print(f"::warning::Couldn't read {plugin_path} from GitHub ({error}); {name} not checked.")
            continue
        if local == plugin:
            print(f"{name} matches the plugin on main.")
            continue
        try:
            behind = changes_behind(local, versions(plugin_path, args.plugin_root))
        except (Missing, ValueError, *UNREACHABLE) as error:  # ValueError: a list that isn't JSON
            print(f"::warning file={name}::{name} differs from {plugin_path} on hermes-conduit-notifier main, "
                  f"and its earlier versions couldn't be read ({error}); not checked.")
            continue
        if behind == 0:
            # GitHub serves main's raw file up to five minutes old.
            print(f"{name} matches the plugin's newest version.")
        elif behind is None:
            print(f"::error file={name}::{name} matches no version of {plugin_path} on "
                  "hermes-conduit-notifier main. Change the plugin's file first, merge it, then copy it "
                  "here byte for byte.")
            failed = True
        else:
            print(f"::warning file={name}::{name} is behind {plugin_path} on hermes-conduit-notifier main "
                  f"(changes to copy: {behind}). Copy the plugin's file here byte for byte.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
