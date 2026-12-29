"""The documents and the wiring agree on Hide Inbox, Dismiss Notification and Clear Completed."""
import re
import stat
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Sources" / "SplashFinish"


def read(*parts):
    return ROOT.joinpath(*parts).read_text(encoding="utf-8")


class InboxCommandContract(unittest.TestCase):
    def test_readme_names_each_action_with_its_own_shortcut(self):
        rows = dict(re.findall(r"^\s*\| \*\*(.+?)\*\* \| `(.+?)` \|", read("README.md"), re.M))
        self.assertEqual(rows, {"Hide Inbox": "⌘W", "Dismiss Notification": "Backspace", "Clear Completed": "⇧⌘Backspace"})

    def test_readme_explains_editing_and_pending_questions(self):
        text = read("README.md")
        self.assertRegex(text, r"text field, `Backspace` edits the text")
        self.assertRegex(text, r"\*\*Dismiss Notification\*\* is unavailable while a question is selected")

    def test_no_document_keeps_the_old_clear_all_shortcuts(self):
        documents = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]  # release notes are history
        self.assertGreater(len(documents), 2)
        for path in documents:
            for line in path.read_text(encoding="utf-8").splitlines():
                with self.subTest(document=path.name, line=line[:80]):
                    self.assertNotRegex(line, r"(?i)\bclears? all\b")
                    self.assertNotRegex(line, r"(?i)`⌘W`\)? clears")

    def test_testing_guide_lists_the_focused_checks(self):
        text = read("docs", "testing.md")
        for name in ("KeyboardNavigationTests", "SplashPanelTests", "InboxCommandTests", "QuestionModelTests", "SnoozeWakeTests"):
            self.assertIn(f"swift test --filter {name}", text)
            self.assertTrue(list((ROOT / "Tests").rglob(f"{name}.swift")), name)
        self.assertIn(Path(__file__).name, text)
        self.assertIn("Tests/check_packaged_resources.sh", text)

    def test_only_the_panel_owns_the_keys(self):
        for path in APP.rglob("*.swift"):
            text = path.read_text(encoding="utf-8")
            with self.subTest(file=path.name):
                self.assertNotRegex(text, r"\.keyboardShortcut\(\"w\"")
                self.assertNotRegex(text, r"\.keyboardShortcut\(\.delete")
                self.assertNotRegex(text, r"(?i)\"clear all")

    def test_clear_everything_is_only_the_link_command(self):
        delegate = (APP / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertEqual(re.findall(r".*\bmodel\.clear\b.*", delegate), ['        case "clear": model.clear()'])
        self.assertNotRegex((APP / "PanelView.swift").read_text(encoding="utf-8"), r"\bmodel\.clear\b")

    def test_hiding_only_hides(self):
        delegate = (APP / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn("func hideInbox() { presenter.hide() }", delegate)

    def test_packaging_check_builds_apart_and_never_installs(self):
        path = ROOT / "Tests" / "check_packaged_resources.sh"
        text = path.read_text(encoding="utf-8")
        self.assertTrue(path.stat().st_mode & stat.S_IXUSR)
        for part in ("set -euo pipefail", "mktemp -d", "trap ", "SIGNING_MODE=adhoc", 'APP_OUTPUT_DIR="$output"',
                     "package_app.sh", "test_packaged_resources.py"):
            self.assertIn(part, text)
        self.assertNotRegex(text, r"--gui|/Applications|Scripts/(install|release|release_next|publish)\.sh|\bopen ")


if __name__ == "__main__":
    unittest.main()
