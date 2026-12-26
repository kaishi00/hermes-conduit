"""Regression coverage for scripts/check-card-schema.py."""

import contextlib
import io
import json
import os
import subprocess
import tempfile
import unittest
from unittest import mock

from _util import SCRIPTS_DIR, load_module

check = load_module("check_card_schema", "check-card-schema.py")
ROOT = os.path.dirname(SCRIPTS_DIR)
RUNTIME = "cards/runtime.js"


class CheckCardSchemaTests(unittest.TestCase):
    def run_check(self, plugin_files, *later):
        """The check against a plugin checkout. With `later`, the checkout has
        a git history: plugin_files, then each later change on top."""
        with tempfile.TemporaryDirectory() as plugin:
            def git(*args):
                subprocess.run(["git", "-C", plugin, "-c", "user.name=t", "-c", "user.email=t@example.com",
                                "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)

            if later:
                git("init")
            for files in (plugin_files, *later):
                for path, data in files.items():
                    full = os.path.join(plugin, path)
                    os.makedirs(os.path.dirname(full), exist_ok=True)
                    with open(full, "wb") as fh:
                        fh.write(data)
                if later:
                    git("add", "-A")
                    git("commit", "-m", "change")
            return self.main("--plugin-root", plugin)

    def main(self, *args):
        self.output = io.StringIO()
        with contextlib.redirect_stdout(self.output):
            return check.main(["--repo-root", ROOT, *args])

    def copies(self):
        files = {}
        for name, plugin_path in check.COPIES.items():
            with open(os.path.join(ROOT, name), "rb") as fh:
                files[plugin_path] = fh.read()
        return files

    def test_identical_copies_pass(self):
        self.assertEqual(self.run_check(self.copies()), 0)

    def test_a_copy_the_plugin_never_had_fails(self):
        files = self.copies()
        files["cards/card-schema.json"] += b" "
        self.assertEqual(self.run_check(files), 1)
        later = {"cards/card-schema.json": files["cards/card-schema.json"] + b" "}
        self.assertEqual(self.run_check(files, later), 1)
        self.assertIn("::error file=Conduit/Cards/card-schema.json::", self.output.getvalue())
        self.assertIn("matches no version of cards/card-schema.json", self.output.getvalue())

    def test_a_copy_that_is_only_behind_warns_and_passes(self):
        files = self.copies()
        changes = [{RUNTIME: files[RUNTIME] + b"// 1"}, {RUNTIME: files[RUNTIME] + b"// 2"}]
        self.assertEqual(self.run_check(files, *changes), 0)
        self.assertIn("::warning file=Conduit/Cards/card-runtime.js::", self.output.getvalue())
        self.assertIn("changes to copy: 2", self.output.getvalue())
        self.assertNotIn("::error", self.output.getvalue())

    def test_one_file_behind_does_not_excuse_another_that_was_edited(self):
        files = self.copies()
        files["cards/card-vectors.json"] += b" "
        self.assertEqual(self.run_check(files, {RUNTIME: files[RUNTIME] + b"// 1"}), 1)

    def test_a_file_missing_from_the_plugin_fails(self):
        files = self.copies()
        del files["cards/card-vectors.json"]
        self.assertEqual(self.run_check(files), 1)

    def github(self, runtime, history):
        """The check against a GitHub that has our schema and vectors, this
        runtime on main, and these versions of it, newest first (or what
        reading the list of them raises or answers)."""
        files = {**self.copies(), RUNTIME: runtime}

        def fetch(url):
            if url == check.PLUGIN_COMMITS.format(path=RUNTIME):
                if isinstance(history, Exception):
                    raise history
                if isinstance(history, bytes):
                    return history
                return json.dumps([{"sha": str(index)} for index in range(len(history))]).encode()
            for index, version in enumerate(history if isinstance(history, list) else []):
                if url == check.PLUGIN_RAW.format(ref=index, path=RUNTIME):
                    if version is None:
                        raise check.Missing(url)
                    return version
            return next(data for path, data in files.items()
                        if url == check.PLUGIN_RAW.format(ref="main", path=path))

        with mock.patch.object(check, "fetch", fetch):
            return self.main()

    def test_github_history_tells_behind_from_edited(self):
        ours = self.copies()[RUNTIME]
        self.assertEqual(self.github(b"new", [b"new", None, ours]), 0)
        self.assertIn("::warning file=Conduit/Cards/card-runtime.js::", self.output.getvalue())
        self.assertEqual(self.github(b"new", [b"new", b"old"]), 1)

    def test_a_copy_newer_than_githubs_cached_main_matches(self):
        ours = self.copies()[RUNTIME]
        self.assertEqual(self.github(b"old", [ours, b"old"]), 0)
        self.assertNotIn("::warning", self.output.getvalue())

    def test_a_history_github_cannot_give_warns_and_passes(self):
        for history in (OSError("rate limited"), check.Missing("404"), b"<html>", b""):
            with self.subTest(history=history):
                self.assertEqual(self.github(b"new", history), 0)
                self.assertIn("not checked", self.output.getvalue())

    def test_only_githubs_api_gets_the_token(self):
        sent = []

        def urlopen(request, timeout):
            sent.append((request.host, request.get_header("Authorization")))
            return contextlib.nullcontext(io.BytesIO(b""))

        with mock.patch.dict(os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(check.urllib.request, "urlopen", urlopen):
            check.fetch(check.PLUGIN_COMMITS.format(path=RUNTIME))
            check.fetch(check.PLUGIN_RAW.format(ref="main", path=RUNTIME))
        self.assertEqual(sent, [("api.github.com", "Bearer t"), ("raw.githubusercontent.com", None)])


if __name__ == "__main__":
    unittest.main()
