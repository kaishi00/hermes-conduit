"""Linux source-contract check for optional bindings; not runtime evidence.

`Binding($optional)` makes a binding that force-unwraps its value on every
read. A UIKit-backed view (a text view in a UIViewRepresentable) can read its
binding once more after the optional went nil and before SwiftUI removes it,
and that read traps (SIGTRAP in BindingOperations.ForceUnwrapping, relay
crash reports on builds 301-306, from the document editor's Cancel, Discard
Draft and Save). So the app never unwraps a binding that way: it passes a
get/set binding that reads a fallback and drops a late write instead.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE_DIRS = ["Conduit", "Shared", "ConduitWatch", "ConduitWidgets", "ConduitNotificationService", "ConduitShareExtension"]
UNWRAP = re.compile(r"\bBinding\(\s*\$")


class OptionalBindingUnwrapSourceContract(unittest.TestCase):
    def test_no_force_unwrapping_optional_binding(self):
        found = []
        for name in SOURCE_DIRS:
            folder = ROOT / name
            if not folder.is_dir():
                continue
            for path in sorted(folder.rglob("*.swift")):
                source = path.read_text(encoding="utf-8")
                lines = source.splitlines()
                # The whole text, so `Binding(` with `$x` on the next line is caught too.
                for match in UNWRAP.finditer(source):
                    number = source.count("\n", 0, match.start()) + 1
                    line = lines[number - 1]
                    if not line.lstrip().startswith("//"):
                        found.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
        self.assertEqual(
            found,
            [],
            "Binding($optional) traps when a UIKit-backed view reads it after the value goes nil; "
            "pass Binding(get: { value?.x ?? fallback }, set: { value?.x = $0 }) instead",
        )

    def test_document_editor_uses_its_safe_binding(self):
        sheet = (ROOT / "Conduit/Views/Components/MarkdownDocumentSheet.swift").read_text(encoding="utf-8")
        self.assertIn('Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 })', sheet)
        self.assertIn("MarkdownDocumentEditor(text: draftText)", sheet)
        self.assertIn('WorkspaceCodeEditor(text: draftText, language: "text")', sheet)


if __name__ == "__main__":
    unittest.main()
