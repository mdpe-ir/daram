import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from android_release import changes, upgrade


class ReleaseTest(unittest.TestCase):
    def test_gate(self):
        for new in ("1.9.0+18", "1.8.9+19", "1.10.0+18", "2.0.0+1"):
            self.assertFalse(upgrade("1.9.0+18", new))
        for new in ("1.9.0+19", "1.10.0+19", "2.0.0+20"):
            self.assertTrue(upgrade("1.9.0+18", new))
        with self.assertRaises(ValueError):
            upgrade("1.9.0+18", "1.10.0")

    def test_notes_are_for_exact_build(self):
        text = "# Changes\n## [1.9.0+19]\n### Added\n- A\n## [1.9.0+18]\n- B"
        self.assertEqual(changes(text, "1.9.0+19"), "### Added\n- A")
        self.assertEqual(changes(text, "1.9.0+18"), "- B")
        self.assertEqual(changes(text, "1.9.0+20"), "")

    def test_entire_push_and_existing_tag(self):
        script = Path(__file__).resolve().with_name("android_release.py")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.org",
                     "-c", "commit.gpgSign=false", *args], cwd=root, text=True
                ).strip()

            git("init", "-q")
            (root / "pubspec.yaml").write_text("version: 1.9.0+18\n")
            git("add", ".")
            git("commit", "-qm", "previous version")
            before = git("rev-parse", "HEAD")
            (root / "pubspec.yaml").write_text("version: 1.10.0+19\n")
            git("commit", "-qam", "upgrade app")
            (root / "CHANGELOG.md").write_text("# Changes\n")
            git("add", ".")
            git("commit", "-qm", "adjust docs")
            output = root / "output"

            def check():
                output.write_text("")
                subprocess.run(
                    [sys.executable, str(script)], cwd=root, check=True,
                    env=dict(os.environ, BEFORE=before, GITHUB_OUTPUT=str(output)),
                )
                return output.read_text()

            self.assertIn("tag=v1.10.0+19", check())
            notes = (root / "release-notes.md").read_text()
            self.assertIn("upgrade app", notes)
            self.assertIn("adjust docs", notes)
            self.assertNotIn("previous version", notes)
            git("tag", "v1.10.0+19")
            self.assertEqual(check(), "")


if __name__ == "__main__":
    unittest.main()
