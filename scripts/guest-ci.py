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
    # in their filenames or even in the edited lines. Include whole guest-bearing
    # catalogs too: a translation edit may not touch its English key. Read both trees, never
    # interpolating a PR filename into a shell command or a git pathspec.
    for ref in (base, head):
        matches = git("grep", "-ilz", "guest", ref, "--", "Conduit*/*.swift", "Shared/*.swift", "*.xcstrings",
                      allow_empty=True)
        # With an explicit tree, git grep -l emits e.g. HEAD^1:Conduit/…;
        # accept bare paths too and preserve colons in filenames.
        prefix = ref.encode() + b":"
        if any(path.removeprefix(prefix) in changed for path in matches):
            return True
    return False


if __name__ == "__main__":
    print("true" if needs_guest() else "false")
