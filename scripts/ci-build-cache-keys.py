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
clean build. A PR gets that old-layout key separately (legacy-keys), for a
second restore only when the first matched nothing: in the same list, the
PR's own old-layout build would beat main's new push build, since the PR's
ref is searched with every key first. Drop the old-layout keys once every
image in use has a push build.

An unfinished build (its budget stopped it, no error in a source file) is
saved as `<key>-unfinished-<attempt>`, which the same restore keys reach, so a
rerun goes on from it instead of compiling the same files again.
"""

import argparse
import os
import sys


def old_layout_keys(kind, xcode, image):
    """Restore keys for entries saved before this layout: the same image only.
    The old any-image prefix, dd-v1-<kind>-<xcode>-, would also match every
    new-layout entry, a PR's builds on other bases among them."""
    return [f"dd-v1-{kind}-{xcode}-{image or 'image'}-"]


def legacy_keys(kind, xcode, image, event):
    """A PR's old-layout restore keys, tried only after cache_keys' missed."""
    if event != "pull_request":
        return []
    return old_layout_keys(kind, xcode, image)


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
        ]
    return f"{root}-push-{image}-{sha}", [
        f"{root}-push-{image}-",
        f"{root}-push-",
        # Entries saved before this layout (a push's ref holds no PR builds,
        # so one list is safe here).
        *old_layout_keys(kind, xcode, image),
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
    legacy = legacy_keys(args.kind, args.xcode, args.image, args.event)
    if not args.image:
        print("::warning::no runner image given; the keys name 'image', so only builds "
              "saved without one can match", file=sys.stderr)
    lines = [f"key={key}", "restore-keys<<RESTORE_KEYS", *restore, "RESTORE_KEYS",
             "legacy-keys<<LEGACY_KEYS", *legacy, "LEGACY_KEYS"]
    print(f"build cache key: {key}")
    print("restore keys, in order: " + ", ".join(restore))
    if legacy:
        print("then, only if those match nothing: " + ", ".join(legacy))
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
