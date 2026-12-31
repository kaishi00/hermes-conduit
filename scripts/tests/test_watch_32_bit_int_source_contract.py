"""Linux source-contract check for 32-bit Watches; not runtime evidence.

An Apple Watch Series 8 or older runs the arm64_32 build, where Swift's `Int`
is 32 bits: `Int(aUInt32)` traps for any value from 2,147,483,648 up. Each
Watch call has a random UInt32 id, and writing it to the call log as an `Int`
closed the app at about every second call start (crash reports from a Series
8, build 315). The simulator, and a Series 9 on watchOS 26, have a 64-bit
`Int`, so no test there can catch it: the id is only ever widened to Int64.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def watch_sources():
    """Every Swift file the Watch app may compile: its folder, Shared, and the
    iPhone files project.yml's ConduitWatch target lists by path."""
    project = (ROOT / "project.yml").read_text(encoding="utf-8")
    target = re.search(r"^  ConduitWatch:\n(.*?)(?=^  \w)", project, re.M | re.S).group(1)
    named = [ROOT / path for path in re.findall(r"- path: (Conduit/\S+)", target)]
    for path in [ROOT / "ConduitWatch", ROOT / "Shared", *named]:
        yield from sorted(path.rglob("*.swift")) if path.is_dir() else [path] if path.suffix == ".swift" else []


# The call's id under each name it goes by, and any random full-range UInt32.
NARROWED = re.compile(r"(?<!\w)Int\(\s*(?:[\w.?!]*\bcallID\b|[\w.?!]*CallID\b|UInt32\.random)")


class Watch32BitIntSourceContract(unittest.TestCase):
    def test_a_call_id_never_becomes_an_int(self):
        found = []
        for path in watch_sources():
            source = path.read_text(encoding="utf-8")
            for match in NARROWED.finditer(source):
                number = source.count("\n", 0, match.start()) + 1
                found.append(f"{path.relative_to(ROOT)}:{number}")
        self.assertEqual(found, [], "A UInt32 call id traps as an Int on a 32-bit Watch; use Int64(...)")

    def test_the_iphone_files_the_watch_compiles_are_read(self):
        read = {str(path.relative_to(ROOT)) for path in watch_sources()}
        self.assertIn("Conduit/Voice/GPTLive/GPTLiveProtocol.swift", read)
        self.assertIn("ConduitWatch/WatchBridgeCallModel.swift", read)

    def test_the_check_sees_what_closed_the_app(self):
        self.assertTrue(NARROWED.search('"callID": Int(callID),'))
        self.assertTrue(NARROWED.search("Int(self.modelCallID)"))
        self.assertFalse(NARROWED.search('"callID": Int64(callID),'))
        self.assertFalse(NARROWED.search("UInt32(callID)"))


if __name__ == "__main__":
    unittest.main()
