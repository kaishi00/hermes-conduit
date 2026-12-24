"""Decide whether a PR merge tree needs the GuestAccessTests gate.

A guest file, a change on or beside a line that mentions guests, and the files
that make this gate itself do. A shared file (AppState.swift, a string
catalog) that mentions guests somewhere else doesn't: that rule sent 66 of 94
app merges through the gate from 2026-12-20 to 12-23, where 25 were at guest
code, and each run needs a booted simulator. ci.yml's scheduled run on main
runs the class every time, so a break this misses shows within hours.
"""
import subprocess

# Lines around each change read for a mention, so a guest call site, or a
# catalog's translation under a guest string's key, counts with its neighbors.
CONTEXT_LINES = 10


def git(*args):
    return subprocess.run(["git", *args], stdout=subprocess.PIPE, check=True).stdout


def needs_guest(base="HEAD^1", head="HEAD"):
    # Count both sides of moves, including deletion of a guest integration.
    diff = ("diff", "--no-renames", "--no-ext-diff", "--no-color")
    changed = {path for path in git(*diff, "--name-only", "-z", base, head).split(b"\0") if path}
    if changed.intersection({b".github/workflows/ci.yml", b"scripts/guest-ci.py",
                             b"scripts/smoke-test-sources.py", b"project.yml"}):
        return True
    if any(path.startswith((b"Conduit", b"Shared/")) and b"guest" in path.lower()
           for path in changed):
        return True
    # A hunk is its @@ line, which names the declaration it is in, then lines
    # that start with +, - or a space (its context). The file headers before
    # the first @@ name paths, already read above.
    in_hunk = False
    for line in git(*diff, f"-U{CONTEXT_LINES}", base, head, "--",
                    "Conduit*/*.swift", "Shared/*.swift", "*.xcstrings").split(b"\n"):
        if line.startswith(b"diff --git "):
            in_hunk = False
        elif line.startswith(b"@@ "):
            in_hunk = True
        if in_hunk and b"guest" in line.lower():
            return True
    return False


if __name__ == "__main__":
    print("true" if needs_guest() else "false")
