#!/usr/bin/env python3
"""Unit tests for skills/install-skills.py."""
from __future__ import annotations

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "install-skills.py"
SPEC = importlib.util.spec_from_file_location("install_skills", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
install_skills = importlib.util.module_from_spec(SPEC)
import sys
sys.modules["install_skills"] = install_skills
SPEC.loader.exec_module(install_skills)


def make_skill(root: Path, name: str, body: str = "---\nname: test\ndescription: test\n---\n") -> Path:
    d = root / name
    d.mkdir(parents=True, exist_ok=True)
    (d / "SKILL.md").write_text(body, encoding="utf-8")
    return d


class InstallSkillsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.repo_skills = self.root / "PlayCover" / "skills"
        self.app_skills = self.root / "PlayCover.app" / "Contents" / "Resources" / "skills"
        make_skill(self.repo_skills, "playcover-ctl")
        make_skill(self.app_skills, "playcover-ctl")

        self.prev_home = os.environ.get("HOME")
        self.prev_dotagents = os.environ.get("DOTAGENTS_HOME")
        os.environ["HOME"] = str(self.home)
        os.environ.pop("DOTAGENTS_HOME", None)

    def tearDown(self) -> None:
        if self.prev_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.prev_home
        if self.prev_dotagents is None:
            os.environ.pop("DOTAGENTS_HOME", None)
        else:
            os.environ["DOTAGENTS_HOME"] = self.prev_dotagents

    def test_default_targets_and_idempotency(self) -> None:
        (self.home / ".claude").mkdir()
        # Simulate pre-existing third-party links
        third_party = self.root / "dotagents" / "skills" / "zealot"
        third_party.mkdir(parents=True)
        agents_skills = self.home / ".agents" / "skills"
        agents_skills.mkdir(parents=True)
        (agents_skills / "zealot").symlink_to(third_party)

        rc = install_skills.main(["--source", str(self.app_skills)])
        self.assertEqual(rc, 0)

        for dest in (
            self.home / ".agents" / "skills" / "playcover-ctl",
            self.home / ".gemini" / "config" / "skills" / "playcover-ctl",
            self.home / ".claude" / "skills" / "playcover-ctl",
        ):
            self.assertTrue(dest.is_symlink())
            self.assertEqual(os.path.realpath(dest), os.path.realpath(self.app_skills / "playcover-ctl"))

        # Third-party link remains untouched and no duplicates in grok/opencode/codex
        self.assertEqual(os.path.realpath(agents_skills / "zealot"), os.path.realpath(third_party))
        self.assertFalse((self.home / ".grok" / "skills" / "playcover-ctl").exists())
        self.assertFalse((self.home / ".config" / "opencode" / "skills" / "playcover-ctl").exists())
        self.assertFalse((self.home / ".codex" / "skills" / "playcover-ctl").exists())

        # Second run is idempotent
        rc2 = install_skills.main(["--source", str(self.app_skills)])
        self.assertEqual(rc2, 0)
        baks = list(agents_skills.glob("*.bak.*"))
        self.assertEqual(baks, [])

    def test_default_skips_claude_when_not_installed(self) -> None:
        rc = install_skills.main(["--source", str(self.app_skills)])
        self.assertEqual(rc, 0)
        self.assertTrue((self.home / ".agents" / "skills" / "playcover-ctl").is_symlink())
        self.assertTrue((self.home / ".gemini" / "config" / "skills" / "playcover-ctl").is_symlink())
        self.assertFalse((self.home / ".claude").exists())

    def test_switch_playcover_source_without_backup(self) -> None:
        install_skills.main(["--source", str(self.repo_skills)])
        rc = install_skills.main(["--source", str(self.app_skills)])
        self.assertEqual(rc, 0)

        link = self.home / ".agents" / "skills" / "playcover-ctl"
        self.assertEqual(os.path.realpath(link), os.path.realpath(self.app_skills / "playcover-ctl"))
        self.assertEqual(list((self.home / ".agents" / "skills").glob("*.bak.*")), [])

    def test_backs_up_existing_file_or_unrelated_symlink(self) -> None:
        agents_skills = self.home / ".agents" / "skills"
        agents_skills.mkdir(parents=True)
        existing_dir = agents_skills / "playcover-ctl"
        existing_dir.mkdir()
        (existing_dir / "custom.txt").write_text("keep", encoding="utf-8")

        gemini_skills = self.home / ".gemini" / "config" / "skills"
        gemini_skills.mkdir(parents=True)
        other_target = self.root / "other_skill"
        other_target.mkdir()
        (gemini_skills / "playcover-ctl").symlink_to(other_target)

        rc = install_skills.main(["--source", str(self.app_skills)])
        self.assertEqual(rc, 0)
        self.assertTrue((agents_skills / "playcover-ctl").is_symlink())
        self.assertEqual(len(list(agents_skills.glob("playcover-ctl.bak.*"))), 1)
        self.assertEqual(len(list(gemini_skills.glob("playcover-ctl.bak.*"))), 1)

    def test_explicit_agents_and_uninstall(self) -> None:
        third_party = self.root / "mumu" / "mumu-forge"
        third_party.mkdir(parents=True)
        codex_skills = self.home / ".codex" / "skills"
        codex_skills.mkdir(parents=True)
        (codex_skills / "mumu-forge").symlink_to(third_party)

        rc = install_skills.main(["--source", str(self.app_skills), "--agents", "agents,codex,cursor"])
        self.assertEqual(rc, 0)
        self.assertTrue((codex_skills / "playcover-ctl").is_symlink())
        self.assertTrue((self.home / ".cursor" / "skills" / "playcover-ctl").is_symlink())

        rc_un = install_skills.main(["--source", str(self.app_skills), "--uninstall"])
        self.assertEqual(rc_un, 0)
        self.assertFalse((codex_skills / "playcover-ctl").exists())
        self.assertFalse((self.home / ".cursor" / "skills" / "playcover-ctl").exists())
        self.assertFalse((self.home / ".agents" / "skills" / "playcover-ctl").exists())
        self.assertTrue((codex_skills / "mumu-forge").is_symlink())

    def test_dry_run_makes_no_changes(self) -> None:
        rc = install_skills.main(["--source", str(self.app_skills), "--dry-run"])
        self.assertEqual(rc, 0)
        self.assertFalse((self.home / ".agents").exists())
        self.assertFalse((self.home / ".gemini").exists())


if __name__ == "__main__":
    unittest.main()
