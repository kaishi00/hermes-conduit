"""Conduit branding follows the icon setting, not the appearance theme."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AppIconSurfaceTests(unittest.TestCase):
    def test_login_and_empty_chat_use_the_selected_icon(self):
        views = ROOT / "Conduit/Views"
        login = (views / "Login/LoginScreens.swift").read_text(encoding="utf-8")
        chat = (views / "ChatView.swift").read_text(encoding="utf-8")
        for style in ("firstLaunch", "welcomeBack"):
            self.assertIn(f"LoginHeader(style: .{style})", login)
        for source, view in ((login, "LoginHeader"), (chat, "EmptyChatState")):
            with self.subTest(view=view):
                body = source.split(f"struct {view}: View {{", 1)[1].split("\n}", 1)[0]
                self.assertRegex(body, r"ConduitAppIconArtwork\(\s*assetName: appState\.appIconChoice\.previewAssetName,")
