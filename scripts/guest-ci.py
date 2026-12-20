"""Decide whether a PR merge tree needs the GuestAccessTests gate."""
import subprocess


def git(*args, allow_empty=False):
    result = subprocess.run(["git", *args], stdout=subprocess.PIPE)
    if not (allow_empty and result.returncode == 1):
        result.check_returncode()
    return result.stdout.rstrip(b"\0").split(b"\0") if result.stdout else []


def needs_guest(base="HEAD^1", head="HEAD"):
    # Count both sides of moves, including deletion of a guest integration.
    diff = ("diff", "--no-renames", "--name-only", "-z")
    changed = set(git(*diff, base, head))
    if changed.intersection({b".github/workflows/ci.yml", b"scripts/guest-ci.py",
                             b"scripts/smoke-test-sources.py", b"project.yml"}):
        return True
    if any(path.startswith((b"Conduit", b"Shared/")) and b"guest" in path.lower()
           for path in changed):
        return True
    # Shared entry points (login, links, push, settings) need not have Guest
    # in their filenames or even in the edited lines. Read both trees, never
    # interpolating a PR filename into a shell command or a git pathspec.
    for ref in (base, head):
        matches = git("grep", "-ilz", "guest", ref, "--", "Conduit*/*.swift", "Shared/*.swift",
                      allow_empty=True)
        if any(path.split(b":", 1)[1] in changed for path in matches):
            return True
    # Catalogs span unrelated features; check the changed strings themselves.
    return bool(git(*diff, "-G[Gg][Uu][Ee][Ss][Tt]", base, head, "--", "*.xcstrings"))


if __name__ == "__main__":
    print("true" if needs_guest() else "false")
