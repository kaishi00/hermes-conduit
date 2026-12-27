"""Linux source-contract check for ActivityKit's updates; not runtime evidence.

Subscribing to one of ActivityKit's async sequences waits for ActivityKit's
own queue, which can itself be waiting for the subscription. On the main
thread that hung Conduit until iOS stopped it (0x8BADF00D "deadlock", relay
crash reports on builds 308 and 313). `LiveTurnActivities.follow` subscribes
off the main thread, so every one of them goes through it.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SEQUENCE = re.compile(
    r"\.(?:activityUpdates|pushToStartTokenUpdates|pushTokenUpdates|activityStateUpdates|contentUpdates|"
    r"activityEnablementUpdates|frequentPushEnablementUpdates)\b"
)


class LiveActivityUpdatesSourceContract(unittest.TestCase):
    def test_every_activitykit_sequence_goes_through_follow(self):
        found, followed = [], 0
        for path in sorted((ROOT / "Conduit").rglob("*.swift")):
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if line.lstrip().startswith("//") or not SEQUENCE.search(line):
                    continue
                if "Self.follow({" in line:
                    followed += 1
                else:
                    found.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
        self.assertEqual(found, [], "subscribe through LiveTurnActivities.follow, off the main thread")
        self.assertEqual(followed, 4)


if __name__ == "__main__":
    unittest.main()
