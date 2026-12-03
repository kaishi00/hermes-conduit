"""smoke-test-sources.py: the ConduitTests files a PR Smoke run builds."""

import contextlib
import io
import os
import tempfile
import unittest
from pathlib import Path

from _util import SCRIPTS_DIR, load_module

sources = load_module("smoke_test_sources", "smoke-test-sources.py")

FILES = {
    "TestBundleObserver.swift": "final class ConduitTestBundleObserver: NSObject {}\n",
    "ATests.swift": """import XCTest
@testable import Conduit

final class ATests: XCTestCase {
    func testOne() {
        let first = Fixture.make()  // ZTests in a comment pulls nothing
        let note = "UnusedHelper in a string"
        let link = URL(string: "https://example.test/a"); _ = (link, Linked.self)
        XCTAssertTrue(AppState.preview.isReady)
        _ = Session()
        _ = (quotedHelper, AfterComments.self, AppState.hidden, Session.shown, Session.afterRaw,
             Session.secret, Session.continued)
        _ = first; _ = note; _ = Spy()
    }
}
""",
    # A selected class's other file: its tests are built too.
    "ATests+More.swift": "extension ATests {\n    func testTwo() {}\n}\n",
    "Fixture.swift": "struct Fixture {\n    static func make() -> Fixture { Fixture() }\n}\n",
    # A conformance Fixture needs wherever it's used.
    "Fixture+Equatable.swift": "extension Fixture: Equatable {}\n",
    # An app type's test helper, reached through a member it adds.
    "AppStatePreview.swift": "extension AppState {\n    static var preview: AppState { AppState() }\n}\n",
    # Spy is declared in another test class's file: the whole file comes.
    "BTests.swift": """import XCTest

final class Spy {}

final class BTests: XCTestCase {
    func testB() { _ = CHelper() }
}
""",
    "CHelper.swift": "final class CHelper {}\n",
    # Used after a URL on its line: a string's // is no comment.
    "Linked.swift": "enum Linked {}\n",
    # A label-less init an extension adds to an app type, called by its name.
    "SessionInit.swift": "extension Session {\n    convenience init() { self.init(id: 1) }\n}\n",
    # A private top-level name is out of other files' reach.
    "DTests.swift": "private func make() {}\nfileprivate let first = 1\nfinal class DTests: XCTestCase {}\n",
    # Another test class's extension whose method has a local named like a
    # used name: only an extension's own members count.
    "ETests.swift": """final class ETests: XCTestCase {}
extension ETests {
    func testE() {
        let preview = 1
        _ = preview
    }
}
""",
    # An extension of a test class nothing chosen declares: its members are
    # reachable only through that class, so `make` here pulls nothing.
    "FTests+Helpers.swift": "extension FTests {\n    func make() {}\n}\n",
    "FTests.swift": "final class FTests: XCTestCase {}\n",
    "UnusedHelper.swift": "struct UnusedHelper {}\n",
    # A quote inside a block comment stays in the comment.
    "Quoted.swift": '/* a " quote */ let quotedHelper = "value"\nstruct AfterComments {}\n/* later */\n',
    # A private extension's members are out of other files' reach; a labeled
    # init is reached by its type's name, not by its label.
    "PrivateExt.swift": "private extension AppState {\n    static var hidden: Int { 1 }\n}\n",
    "FileprivateExt.swift": "fileprivate extension Session {\n    static var secret: Int { 1 }\n}\n",
    # A raw string's quotes and braces stay inside it, and a multi-line block
    # comment keeps the next declaration on a line of its own.
    "RawJSON.swift": 'extension Session {\n    static let json = #"{"title":"x"}}"#\n    /* one\n    two */ static var afterRaw: Int { 1 }\n}\n',
    # A backslash-newline inside a multi-line string, then a brace in it.
    "Continued.swift": 'extension Session {\n    static let text = """\n        prefix \\\n        }\n        """\n    static var continued: Int { 1 }\n}\n',
    "TitleHelper.swift": "extension Session {\n    static var title: String { \"\" }\n}\n",
    # A member's own access level wins over its extension's.
    "OpenedExt.swift": "private extension Session {\n    internal static var shown: Int { 1 }\n}\n",
    "LabeledInit.swift": "extension Session {\n    convenience init(id: Int, name: String) { self.init(id: id) }\n}\n",
    "ZTests.swift": "final class ZTests: XCTestCase {}\n",
    "Fixtures/vectors.json": "{}\n",
}


class SmokeTestSourcesTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        for rel, text in FILES.items():
            path = self.root / "ConduitTests" / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")

    def tearDown(self):
        self._tmp.cleanup()

    def chosen(self, classes):
        files, _ = sources.scan(str(self.root))
        picked, missing, _ = sources.select(files, classes)
        self.assertEqual(missing, [])
        return {os.path.relpath(rel, "ConduitTests") for rel in picked}

    def test_a_class_brings_its_files_and_what_they_use(self):
        self.assertEqual(self.chosen(["ATests"]), {
            "TestBundleObserver.swift", "ATests.swift", "ATests+More.swift",
            "Fixture.swift", "Fixture+Equatable.swift", "AppStatePreview.swift",
            "BTests.swift", "CHelper.swift", "Linked.swift", "SessionInit.swift",
            "Quoted.swift", "LabeledInit.swift", "OpenedExt.swift", "RawJSON.swift", "Continued.swift",
        })

    def test_the_principal_class_is_always_built(self):
        self.assertEqual(self.chosen(["ZTests"]), {"TestBundleObserver.swift", "ZTests.swift"})

    def test_a_test_class_extension_comes_with_its_class(self):
        self.assertEqual(self.chosen(["FTests"]),
                         {"TestBundleObserver.swift", "FTests.swift", "FTests+Helpers.swift"})

    def test_a_missing_class_builds_every_test(self):
        with contextlib.redirect_stderr(io.StringIO()) as err:
            rc = sources.main(["--repo-root", str(self.root), "--classes", "ATests,Gone/testX"])
        self.assertEqual(rc, 3)
        self.assertIn("Gone", err.getvalue())

    def test_no_classes_is_refused(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(sources.main(["--repo-root", str(self.root), "--classes", " , "]), 2)

    def test_the_overlay_replaces_the_test_sources_and_keeps_fixtures(self):
        overlay = self.root / "ci-smoke-project.yml"
        with contextlib.redirect_stdout(io.StringIO()) as out:
            rc = sources.main(["--repo-root", str(self.root), "--classes", "ZTests/testZ",
                               "--overlay", str(overlay)])
        self.assertEqual(rc, 0)
        self.assertIn("2 of 24 test files for 1 classes", out.getvalue())
        text = overlay.read_text(encoding="utf-8")
        self.assertIn("include:\n  - path: project.yml\n", text)
        self.assertIn("  ConduitTests:\n    sources:REPLACE:\n", text)
        paths = [line.split("path: ", 1)[1] for line in text.splitlines() if line.startswith("      - path: ")]
        self.assertEqual(paths, ['"ConduitTests/TestBundleObserver.swift"', '"ConduitTests/ZTests.swift"',
                                 '"ConduitTests/Fixtures/vectors.json"'])


class ShippedProjectTests(unittest.TestCase):
    """The names the script relies on are still what project.yml says."""

    def test_principal_class_and_test_target(self):
        repo = Path(SCRIPTS_DIR).parent
        project = (repo / "project.yml").read_text(encoding="utf-8")
        self.assertIn("INFOPLIST_KEY_NSPrincipalClass: ConduitTestBundleObserver", project)
        self.assertIn("  ConduitTests:\n    type: bundle.unit-test\n", project)
        self.assertIn("      - path: ConduitTests\n", project)
        observer = repo / "ConduitTests" / sources.ALWAYS[0]
        self.assertIn("ConduitTestBundleObserver", observer.read_text(encoding="utf-8"))

    def test_every_test_class_can_be_placed(self):
        # A class the scan can't place makes a PR build every test. The
        # classes are the planner's inventory, the names Smoke may select.
        repo = str(Path(SCRIPTS_DIR).parent)
        planner = load_module("plan_tests_for_sources", "plan-tests.py")
        classes = sorted({entry["name"] for entry in planner.discover_test_classes(repo)["unit"]})
        self.assertGreater(len(classes), 100)
        files, _ = sources.scan(repo)
        _, missing, _ = sources.select(files, classes)
        self.assertEqual(missing, [])

if __name__ == "__main__":
    unittest.main()
