"""ci-build-rebuild-causes.py: why an incremental build recompiled."""

import contextlib
import io
import os
import tempfile
import unittest

from _util import load_module

causes = load_module("ci_build_rebuild_causes", "ci-build-rebuild-causes.py")

SRC = "/Users/runner/work/hermes-conduit/hermes-conduit/Conduit"
LOG = f"""\
SwiftDriver Conduit normal arm64 com.apple.xcode.tools.swift.compiler (in target 'Conduit' from project 'Conduit')
remark: Incremental compilation: Read dependency graph '/dd/Conduit.priors'
remark: Incremental compilation: Fingerprint changed for existing interface of source file from BotWorkGlyph.swiftdeps in {SRC}/Views/BotWorkGlyph.swift
remark: Incremental compilation: Queuing (initial): {{compile: BotWorkGlyph.o <= {SRC}/Views/BotWorkGlyph.swift}}
remark: Incremental compilation: Traced: interface of source file from BotWorkGlyph.swiftdeps in {SRC}/Views/BotWorkGlyph.swift -> interface of top-level name 'BotWorkGlyph' in {SRC}/Views/BotWorkGlyph.swift -> implementation of source file from A.swiftdeps in {SRC}/Views/A.swift
remark: Incremental compilation: Traced: interface of source file from BotWorkGlyph.swiftdeps in {SRC}/Views/BotWorkGlyph.swift -> interface of top-level name 'BotWorkGlyph' in {SRC}/Views/BotWorkGlyph.swift -> implementation of source file from B.swiftdeps in {SRC}/Views/B.swift
remark: Incremental compilation: Traced: interface of source file from AppState.swiftdeps in {SRC}/Services/AppState.swift -> interface of member 'AppState.isBusy' in {SRC}/Services/AppState.swift -> implementation of source file from C.swiftdeps in {SRC}/C.swift
remark: Incremental compilation: Queuing because of dependencies discovered later: {{compile: A.o <= {SRC}/Views/A.swift}}
remark: Incremental compilation: Queuing because of dependencies discovered later: {{compile: B.o <= {SRC}/Views/B.swift}}
remark: Incremental compilation: Queuing because of dependencies discovered later: {{compile: C.o <= {SRC}/C.swift}}
remark: Incremental compilation: Queuing because of dependencies discovered later: {{compile: C.o <= {SRC}/C.swift}}
remark: Incremental compilation: Skipping input: {{compile: D.o <= {SRC}/D.swift}}
SwiftCompile normal arm64 {SRC}/Views/A.swift (in target 'Conduit' from project 'Conduit')
"""


class RebuildCausesTests(unittest.TestCase):
    def run_on(self, text):
        with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as fh:
            fh.write(text)
        try:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                rc = causes.main([fh.name])
        finally:
            os.unlink(fh.name)
        self.assertEqual(rc, 0)
        return out.getvalue()

    def test_roots_ranked_by_the_files_they_sent_to_compile(self):
        text = self.run_on(LOG)
        lines = text.splitlines()
        self.assertEqual(lines[0], "roots (changed file, name: files it sent to compile):")
        self.assertEqual(lines[1], "  BotWorkGlyph.swift, BotWorkGlyph: 2")
        self.assertEqual(lines[2], "  AppState.swift, AppState.isBusy: 1")

    def test_inputs_are_counted_once_by_kind(self):
        text = self.run_on(LOG)
        self.assertIn("5 inputs: 3 Queuing because of dependencies discovered later; "
                      "1 Queuing (initial); 1 Skipping input", text)

    def test_a_trace_that_starts_at_a_declaration_names_it(self):
        text = self.run_on(
            f"remark: Incremental compilation: Traced: interface of top-level name 'Root' in {SRC}/Root.swift"
            f" -> implementation of source file from E.swiftdeps in {SRC}/E.swift\n")
        self.assertIn("  Root.swift, Root: 1", text)

    def test_a_same_named_file_in_another_target_is_a_dependent(self):
        text = self.run_on(
            f"remark: Incremental compilation: Traced: interface of top-level name 'Foo' in {SRC}/Foo.swift"
            f" -> implementation of source file from Foo.swiftdeps in /w/ConduitTests/Foo.swift\n"
            f"remark: Incremental compilation: Queuing (initial): {{compile: Foo.o <= {SRC}/Foo.swift}}\n"
            f"remark: Incremental compilation: Queuing (initial): {{compile: Foo.o <= /w/ConduitTests/Foo.swift}}\n")
        self.assertIn("  Foo.swift, Foo: 1", text)
        self.assertIn("2 inputs: 2 Queuing (initial)", text)

    def test_same_named_roots_in_two_targets_name_their_folder(self):
        text = self.run_on(
            f"remark: Incremental compilation: Traced: interface of top-level name 'Foo' in {SRC}/Foo.swift"
            f" -> implementation of source file from A.swiftdeps in {SRC}/A.swift\n"
            f"remark: Incremental compilation: Traced: interface of top-level name 'Foo' in /w/ConduitTests/Foo.swift"
            f" -> implementation of source file from B.swiftdeps in /w/ConduitTests/B.swift\n")
        self.assertIn("  Conduit/Foo.swift, Foo: 1", text)
        self.assertIn("  ConduitTests/Foo.swift, Foo: 1", text)

    def test_a_first_look_does_not_stand_in_for_the_queue_reason(self):
        text = self.run_on(
            f"remark: Incremental compilation: May skip current input: {{compile: E.o <= {SRC}/E.swift}}\n"
            f"remark: Incremental compilation: Queuing (initial): {{compile: E.o <= {SRC}/E.swift}}\n")
        self.assertIn("1 inputs: 1 Queuing (initial)", text)
        self.assertNotIn("May skip", text)

    def test_changed_files_stand_in_when_nothing_is_traced(self):
        text = self.run_on("\n".join(l for l in LOG.splitlines() if "Traced:" not in l))
        self.assertIn("changed: BotWorkGlyph.swift", text)
        self.assertNotIn("roots", text)

    def test_a_log_without_remarks_prints_nothing(self):
        self.assertEqual(self.run_on("SwiftCompile normal arm64 /x/A.swift (in target 'Conduit')\n"), "")

    def test_an_unreadable_log_fails(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(causes.main(["/nonexistent/build.log"]), 1)


if __name__ == "__main__":
    unittest.main()
