import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from .release_notes import release_body, release_history
else:
    from release_notes import release_body, release_history


class ReleaseHistoryTests(unittest.TestCase):
    def setUp(self):
        repository = tempfile.TemporaryDirectory()
        self.addCleanup(repository.cleanup)
        self.cwd = repository.name
        config = patch.dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        config.start()
        self.addCleanup(config.stop)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.org")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.cwd, check=True, stdout=subprocess.DEVNULL)

    def commit(self, title):
        self.git("commit", "--allow-empty", "-m", title)

    def history(self, version):
        return release_history(version, "owner/Bear", cwd=self.cwd)

    def test_first_release_preserves_titles_and_skips_version_only_commits(self):
        title = "feat: 支持 [Markdown] * + < > & #123"
        self.commit(title)
        self.git("tag", "v1.0.0-rc.1")
        self.git("tag", "snapshot")
        for version in ("v1.0.0", "1.0.0", "Bump Bear to 1.0.0", "Release version 1.0.0",
                        "Bump version to 1.0.0", "chore(release): 1.0.0-beta.1"):
            self.commit(version)
        self.commit("Release Bear 1.0.0 with new features")
        self.commit(title)
        self.git("tag", "1.0.0")
        self.assertEqual(self.history("1.0.0"), (
            [title, "Release Bear 1.0.0 with new features", title],
            "https://github.com/owner/Bear/commits/1.0.0",
        ))

    def test_nearest_stable_ancestor_before_and_after_tagging(self):
        self.commit("Old project")
        self.git("tag", "9.0.0")
        self.git("checkout", "-qb", "other")
        self.commit("Unreleased")
        self.git("tag", "1.0.9")
        self.git("checkout", "-q", "main")
        self.commit("Stable release")
        self.git("tag", "-a", "v1.0.0", "-m", "Release")
        self.git("checkout", "-qb", "feature")
        self.commit("Feature")
        self.git("tag", "1.1.0-beta.1")
        self.git("tag", "v1.1.0rc1")
        self.git("checkout", "-q", "main")
        self.git("merge", "--no-ff", "feature", "-m", "Integration")
        self.commit("Fix")
        expected = (["Fix", "Feature"], "https://github.com/owner/Bear/compare/v1.0.0...1.1.0")
        self.assertEqual(self.history("1.1.0"), expected)
        self.git("tag", "-a", "1.1.0", "-m", "Release")
        self.assertEqual(self.history("1.1.0"), expected)

    def test_limit_after_filtering_with_lightweight_tag(self):
        self.commit("Initial release")
        self.git("tag", "1.0.0")
        for number in range(103):
            self.commit(f"Change {number}")
        self.commit("1.0.1")
        subjects, url = self.history("1.0.1")
        self.assertEqual(subjects, [f"Change {number}" for number in range(102, 2, -1)])
        self.assertEqual(url, "https://github.com/owner/Bear/compare/1.0.0...1.0.1")


class ReleaseBodyTests(unittest.TestCase):
    url = "https://github.com/owner/Bear/compare/1.0.0...1.0.1"

    def render(self, *subjects, **kwargs):
        return release_body(subjects, self.url, "owner/Bear", **kwargs)

    def test_markdown_keeps_literal_titles_and_links(self):
        notes = self.render("修复 [a](url) *bug* <img>", "## heading", "---", "1. item",
                            "1.0.1: new feature", supplement="Handwritten notes")
        self.assertIn(r"- 修复 \[a\](url) \*bug\* \<img\>", notes)
        self.assertIn("- \\## heading\n- \\---\n- 1\\. item\n- 1.0.1: new feature", notes)
        self.assertIn(f"[Full Changelog]({self.url})", notes)
        self.assertIn("Handwritten notes", notes)
        self.assertIn("## Installation", notes)
        self.assertIn("中文安装说明", notes)

    def test_rerun_replaces_only_auto_section(self):
        existing = "Intro\n\n" + self.render("Old", supplement="Edited on GitHub") + "\nFooter"
        notes = self.render("New", existing=existing, supplement="Original")
        self.assertEqual(notes, existing.replace("- Old", "- New"))
        self.assertEqual(self.render("New", existing=notes), notes)
        with self.assertRaises(ValueError):
            self.render("New", existing=existing.replace("<!-- bear:changelog:end -->", ""))

    def test_migrate_legacy_body_and_keep_installation_when_all_commits_filtered(self):
        manual = "User edits\r\n\r\n## 安装说明\r\nExisting instructions"
        notes = self.render(existing=f"**Full Changelog**: {self.url}\r\n\r\n{manual}", supplement="Extra")
        self.assertEqual(notes.count(self.url), 1)
        self.assertIn("Extra", notes)
        self.assertIn(manual, notes)
        self.assertNotIn("## Installation", notes)
        self.assertNotIn("\n- ", notes)


if __name__ == "__main__":
    unittest.main()
