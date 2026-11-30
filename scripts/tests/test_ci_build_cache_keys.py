"""ci-build-cache-keys.py: the full-app build cache's keys.

GitHub's restore: the exact key, then each restore key as a prefix, newest
entry first, all in the run's own ref before its base branch's. `restore`
below models that, so the tests read as the runs that went wrong.
"""

import os
import tempfile
import unittest

from _util import load_module

keys = load_module("ci_build_cache_keys", "ci-build-cache-keys.py")

X = "27.2-17C5"
IMG = "20261125.1"


def restore(key, restore_keys, own, base):
    """Which entry GitHub hands back. own and base: entry names, oldest first.
    The key matches exactly, then as a prefix, before any restore key."""
    for ref in (own, base):
        if key in ref:
            return key
        for prefix in (key, *restore_keys):
            matches = [entry for entry in ref if entry.startswith(prefix)]
            if matches:
                return matches[-1]
    return None


class CacheKeyTests(unittest.TestCase):
    def test_a_merge_main_push_restores_mains_newer_build_not_its_old_one(self):
        """#3545, 2026-11-29: the PR's build on the old main was restored over
        main's newer build, and the rebuild ran out of budget three times."""
        pr_old, _ = keys.cache_keys("full", X, IMG, "pull_request", "m1", "base1")
        main_old, _ = keys.cache_keys("full", X, IMG, "push", "base1")
        main_new, _ = keys.cache_keys("full", X, IMG, "push", "base2")
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base2")
        self.assertEqual(main_new, restore(key, restore_keys, own=[pr_old], base=[main_old, main_new]))

    def test_a_review_fix_on_the_same_base_restores_the_prs_own_build(self):
        pr_old, _ = keys.cache_keys("full", X, IMG, "pull_request", "m1", "base1")
        main, _ = keys.cache_keys("full", X, IMG, "push", "base1")
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base1")
        self.assertEqual(pr_old, restore(key, restore_keys, own=[pr_old], base=[main]))

    def test_a_rerun_goes_on_from_its_unfinished_build(self):
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base2")
        main, _ = keys.cache_keys("full", X, IMG, "push", "base2")
        unfinished = key + "-unfinished-1"
        self.assertEqual(unfinished, restore(key, restore_keys, own=[unfinished], base=[main]))

    def test_no_pr_restore_key_matches_a_pr_build_on_another_base(self):
        other, _ = keys.cache_keys("full", X, IMG, "pull_request", "m1", "base1")
        _, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base2")
        self.assertFalse([p for p in restore_keys if other.startswith(p)])

    def test_another_image_falls_back_to_the_same_xcodes_push_build(self):
        main, _ = keys.cache_keys("full", X, "20261101.1", "push", "base1")
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base1")
        self.assertEqual(main, restore(key, restore_keys, own=[], base=[main]))

    def test_a_push_never_restores_a_pr_build_and_takes_the_old_layout_once(self):
        legacy = f"dd-v1-full-{X}-{IMG}-old"
        key, restore_keys = keys.cache_keys("full", X, IMG, "push", "s2")
        self.assertEqual(legacy, restore(key, restore_keys, own=[legacy], base=[]))
        pr, _ = keys.cache_keys("full", X, IMG, "pull_request", "m1", "s1")
        self.assertFalse([p for p in restore_keys if pr.startswith(p)])
        self.assertTrue(key.startswith(restore_keys[0]))

    def test_a_prs_old_layout_build_is_a_second_restore_after_a_miss(self):
        """In one list, the PR's own old-layout build would beat main's new
        push build (CodeRabbit on #3565), so it is never in restore_keys."""
        legacy = f"dd-v1-full-{X}-{IMG}-old"
        main, _ = keys.cache_keys("full", X, IMG, "push", "base1")
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base2")
        self.assertEqual(main, restore(key, restore_keys, own=[legacy], base=[main]))
        self.assertIsNone(restore(key, restore_keys, own=[legacy], base=[]))
        self.assertEqual(legacy, restore(key, keys.legacy_keys("full", X, IMG, "pull_request"),
                                         own=[legacy], base=[]))
        self.assertEqual([], keys.legacy_keys("full", X, IMG, "push"))

    def test_a_rerun_takes_its_own_unfinished_build_over_a_newer_one(self):
        """The key also matches as a prefix before the restore keys, so a
        rerun's unfinished build wins over a newer push on the same base."""
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base2")
        newer, _ = keys.cache_keys("full", X, IMG, "pull_request", "m3", "base2")
        unfinished = key + "-unfinished-1"
        self.assertEqual(unfinished, restore(key, restore_keys, own=[unfinished, newer], base=[]))

    def test_another_xcode_never_matches(self):
        main, _ = keys.cache_keys("full", "27.3-18A1", IMG, "push", "base1")
        key, restore_keys = keys.cache_keys("full", X, IMG, "pull_request", "m2", "base1")
        self.assertIsNone(restore(key, restore_keys, own=[], base=[main]))

    def test_a_pr_without_its_base_sha_fails(self):
        with self.assertRaises(ValueError):
            keys.cache_keys("full", X, IMG, "pull_request", "m2", "")
        self.assertEqual(2, keys.main(["--kind", "full", "--xcode", X, "--event",
                                       "pull_request", "--sha", "m2"]))

    def test_writes_the_key_and_a_multiline_restore_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out")
            os.environ["GITHUB_OUTPUT"] = out
            try:
                self.assertEqual(0, keys.main(["--kind", "full", "--xcode", X, "--image", IMG,
                                               "--event", "pull_request", "--sha", "m2",
                                               "--base-sha", "b2"]))
            finally:
                del os.environ["GITHUB_OUTPUT"]
            with open(out, encoding="utf-8") as handle:
                text = handle.read()
        self.assertEqual(
            f"key=dd-v1-full-{X}-pr-b2-{IMG}-m2\n"
            "restore-keys<<RESTORE_KEYS\n"
            f"dd-v1-full-{X}-pr-b2-{IMG}-\n"
            f"dd-v1-full-{X}-pr-b2-\n"
            f"dd-v1-full-{X}-push-{IMG}-\n"
            f"dd-v1-full-{X}-push-\n"
            "RESTORE_KEYS\n"
            "legacy-keys<<LEGACY_KEYS\n"
            f"dd-v1-full-{X}-{IMG}-\n"
            "LEGACY_KEYS\n", text)

    def test_no_old_layout_key_matches_a_new_layout_build(self):
        """The old any-image prefix would match every new-layout entry, a PR's
        builds on other bases among them, so it is left out (DeepSeek on #3565)."""
        other, _ = keys.cache_keys("full", X, IMG, "pull_request", "m1", "base1")
        push, _ = keys.cache_keys("full", X, IMG, "push", "s1")
        for prefix in keys.legacy_keys("full", X, IMG, "pull_request"):
            self.assertFalse(other.startswith(prefix) or push.startswith(prefix), prefix)

    def test_a_missing_image_warns(self):
        import contextlib, io
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(0, keys.main(["--kind", "full", "--xcode", X, "--event", "push",
                                           "--sha", "s1"]))
        self.assertIn("::warning::no runner image given", err.getvalue())


if __name__ == "__main__":
    unittest.main()
