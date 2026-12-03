"""ci-normalize-mtimes.py: content decides a file's timestamp, nothing else."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from _util import load_module

mtimes = load_module("ci_normalize_mtimes", "ci-normalize-mtimes.py")


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True,
                   capture_output=True)


class NormalizeMtimesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q")
        (self.repo / "Conduit").mkdir()
        (self.repo / "Conduit" / "A.swift").write_text("let a = 1\n")
        (self.repo / "Conduit" / "B.swift").write_text("let b = 2\n")
        os.symlink("A.swift", self.repo / "Conduit" / "Link.swift")
        git(self.repo, "add", "-A")

    def tearDown(self):
        self.tmp.cleanup()

    def mtime(self, rel):
        return os.stat(self.repo / rel, follow_symlinks=False).st_mtime_ns

    def test_same_content_gets_the_same_stamp_on_every_checkout(self):
        mtimes.normalize(str(self.repo))
        first = self.mtime("Conduit/A.swift")
        os.utime(self.repo / "Conduit" / "A.swift")  # a fresh checkout's "now"
        mtimes.normalize(str(self.repo))
        self.assertEqual(first, self.mtime("Conduit/A.swift"))

    def test_changed_content_gets_a_different_stamp(self):
        mtimes.normalize(str(self.repo))
        before = self.mtime("Conduit/A.swift")
        (self.repo / "Conduit" / "A.swift").write_text("let a = 3\n")
        git(self.repo, "add", "-A")
        mtimes.normalize(str(self.repo))
        self.assertNotEqual(before, self.mtime("Conduit/A.swift"))
        self.assertNotEqual(self.mtime("Conduit/A.swift"),
                            self.mtime("Conduit/B.swift"))

    def test_stamps_are_in_the_past_and_directories_share_one(self):
        mtimes.normalize(str(self.repo))
        for rel in ("Conduit/A.swift", "Conduit/B.swift"):
            stamp = self.mtime(rel)
            self.assertGreaterEqual(stamp, mtimes.BASE_NS)
            self.assertLess(stamp, mtimes.BASE_NS + mtimes.SPAN_NS)
        self.assertEqual(self.mtime("Conduit"), mtimes.DIR_NS)

    def test_symlinks_are_left_alone(self):
        link = self.repo / "Conduit" / "Link.swift"
        before = os.stat(link, follow_symlinks=False).st_mtime_ns
        mtimes.normalize(str(self.repo))
        self.assertEqual(before, os.stat(link, follow_symlinks=False).st_mtime_ns)

    def test_generated_trees_are_stamped_by_their_bytes(self):
        project = self.repo / "Conduit.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").write_text("// generated\n")
        mtimes.normalize(str(self.repo), ["Conduit.xcodeproj"])
        first = self.mtime("Conduit.xcodeproj/project.pbxproj")
        (project / "project.pbxproj").write_text("// generated\n")
        mtimes.normalize(str(self.repo), ["Conduit.xcodeproj"])
        self.assertEqual(first, self.mtime("Conduit.xcodeproj/project.pbxproj"))
        (project / "project.pbxproj").write_text("// regenerated\n")
        mtimes.normalize(str(self.repo), ["Conduit.xcodeproj"])
        self.assertNotEqual(first, self.mtime("Conduit.xcodeproj/project.pbxproj"))

    def test_a_file_deleted_from_the_working_tree_is_skipped(self):
        (self.repo / "Conduit" / "B.swift").unlink()
        self.assertEqual(1, mtimes.normalize(str(self.repo)))


class SdkModulesTests(unittest.TestCase):
    """Cached SDK modules are stamped newer than any SDK input, so the driver
    never calls them "older than input file" (#3814's Smoke rebuilt 369
    modules and 288 app files from that)."""

    def test_every_module_gets_the_current_time(self):
        with tempfile.TemporaryDirectory() as tmp:
            nested = Path(tmp) / "Foundation-ABC"
            nested.mkdir()
            for path in (Path(tmp) / "Swift-1.pcm", nested / "Foundation.pcm"):
                path.write_text("module")
                os.utime(path, ns=(10**18, 10**18))
            count, oldest = mtimes.restamp_sdk_modules(tmp, now_ns=2 * 10**18)
            self.assertEqual(count, 2)
            self.assertEqual(oldest, 10**18)
            self.assertEqual(os.stat(nested / "Foundation.pcm").st_mtime_ns, 2 * 10**18)

    def test_hosted_builds_pass_the_sdk_module_directory(self):
        script = (Path(__file__).resolve().parents[1] / "ci-build-for-testing.sh").read_text()
        self.assertIn('--sdk-modules "$DERIVED_DATA_PATH/SDKExplicitPrecompiledModules"', script)
        # The Xcode and package modules built on them (WebRTC, XCUIAutomation
        # in #3816's run), or those turn older than the SDK modules.
        self.assertIn('--sdk-modules "$DERIVED_DATA_PATH/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"', script)

    def test_a_restored_build_without_the_directory_warns(self):
        import contextlib, io
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            git(repo, "init", "-q")
            dd = Path(tmp) / "dd"
            (dd / "Build" / "Intermediates.noindex").mkdir(parents=True)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                mtimes.main(["--repo-root", str(repo), "--sdk-modules", str(dd / "SDKExplicitPrecompiledModules")])
            self.assertIn("::warning::no ", out.getvalue())

    def test_a_restored_build_without_the_package_modules_warns(self):
        import contextlib, io
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            git(repo, "init", "-q")
            inter = Path(tmp) / "dd" / "Build" / "Intermediates.noindex"
            inter.mkdir(parents=True)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                mtimes.main(["--repo-root", str(repo),
                             "--sdk-modules", str(inter / "SwiftExplicitPrecompiledModules")])
            self.assertIn("::warning::no ", out.getvalue())

    def test_an_oldest_stamp_of_zero_is_printed(self):
        import contextlib, io
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            git(repo, "init", "-q")
            modules = Path(tmp) / "SDKExplicitPrecompiledModules"
            modules.mkdir()
            (modules / "A.pcm").write_text("a")
            os.utime(modules / "A.pcm", ns=(0, 0))
            with contextlib.redirect_stdout(io.StringIO()) as out:
                mtimes.main(["--repo-root", str(repo), "--sdk-modules", str(modules)])
            self.assertIn("oldest was 1970-01-01T00:00:00Z", out.getvalue())

    def test_a_missing_directory_is_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            git(repo, "init", "-q")
            self.assertEqual(mtimes.main(["--repo-root", str(repo),
                                          "--sdk-modules", str(Path(tmp) / "none")]), 0)


if __name__ == "__main__":
    unittest.main()
