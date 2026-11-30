#!/usr/bin/env python3
"""The full-app build cache's key and restore keys (ci.yml's Smoke job and
nightly.yml's UI shards).

GitHub searches a run's own ref with the key and every restore key before it
looks at the base branch's entries at all. With one shared prefix, a PR that
had saved a build restored that build on every later run, even after main had
moved on: a "Merge main" push then recompiled everything main had merged since
the PR's last build, and on 2026-11-29 #3545 and #3550 ran out of their build
budget that way, five times in all, while main's newer build sat unused.

So a push saves under `<xcode>-push-<image>-<sha>` and a PR under
`<xcode>-pr-<base sha>-<image>-<sha>`, and no PR restore key matches a PR
build made on another base:

- a PR first tries its own builds on the same base (its last push, often a
  review fix, recompiles only what changed since);
- then its base branch's (or main's) newest push build;
- never a bare prefix that its own older builds would match first.

A push restores its branch's newest push build, then an entry from before
this layout (`<xcode>-<image>-`), so the first push after the change isn't a
clean build; a PR tries that last too, until main has a push build. Drop the
old-layout key once every image in use has one.

An unfinished build (its budget stopped it, no error in a source file) is
saved as `<key>-unfinished-<attempt>`, which the same restore keys reach, so a
rerun goes on from it instead of compiling the same files again.
"""

import argparse
import os
import sys


def cache_keys(kind, xcode, image, event, sha, base_sha=""):
    """(key, restore_keys) for one run."""
    root = f"dd-v1-{kind}-{xcode}"
    image = image or "image"
    if event == "pull_request":
        if not base_sha:
            raise ValueError("a pull_request run needs the base sha")
        own = f"{root}-pr-{base_sha}"
        return f"{own}-{image}-{sha}", [
            f"{own}-{image}-",
            f"{own}-",
            f"{root}-push-{image}-",
            f"{root}-push-",
            # Entries saved before this layout, until main's first push
            # build under it (see below).
            f"{root}-{image}-",
        ]
    return f"{root}-push-{image}-{sha}", [
        f"{root}-push-{image}-",
        f"{root}-push-",
        # Entries saved before this layout.
        f"{root}-{image}-",
    ]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--kind", required=True)
    parser.add_argument("--xcode", required=True)
    parser.add_argument("--image", default="")
    parser.add_argument("--event", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--base-sha", default="")
    args = parser.parse_args(argv)
    try:
        key, restore = cache_keys(args.kind, args.xcode, args.image,
                                  args.event, args.sha, args.base_sha)
    except ValueError as error:
        print(f"::error::{error}", file=sys.stderr)
        return 2
    lines = [f"key={key}", "restore-keys<<RESTORE_KEYS", *restore, "RESTORE_KEYS"]
    print(f"build cache key: {key}")
    print("restore keys, in order: " + ", ".join(restore))
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
