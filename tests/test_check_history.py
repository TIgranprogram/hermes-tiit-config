"""Synthetic, offline check-history fixtures."""
import json
import os
import runpy
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


H = runpy.run_path(str(Path(__file__).resolve().parents[1] / "plugins/tiit-learning/check_history.py"))
SITE = "fixture-project-id"
SENTINEL = "sensitive-fixture-marker"


def tool(name, call, args, result):
    return [
        {"role": "assistant", "tool_calls": [{"id": call, "function": {"name": name, "arguments": json.dumps(args)}}]},
        {"role": "tool", "tool_call_id": call, "content": json.dumps(result)},
    ]


class CheckHistoryTests(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        root = Path(fixture.name).resolve()
        self.profile, self.cwd = root / "profile", root / "project"
        self.path = self.profile / H["DATABASE"]
        self.skill = SimpleNamespace(name="samples/private-skill", scope="project", project_id=SITE, revision="v1")
        self.folder = self.profile / "skills" / self.skill.name
        self.folder.mkdir(parents=True)
        (self.folder / "SKILL.md").write_text(SENTINEL)
        (self.cwd / ".git").mkdir(parents=True)
        self.head = self.cwd / ".git" / "HEAD"
        self.head.write_text("ref: refs/heads/private-branch\n")
        self.target = self.cwd / "docs" / "internal-name.mjs"
        self.target.parent.mkdir()
        self.target.write_text(SENTINEL)

    def history(self, command="node --check docs/internal-name.mjs", code=0, output="", call="check", **flags):
        return [{"role": "user", "content": SENTINEL}] + tool(
            "skill_view", "view", {"name": "private-skill"},
            {"success": True, "path": self.skill.name + "/SKILL.md", "skill_dir": str(self.folder), "content": SENTINEL},
        ) + tool("terminal", call, {"command": command}, dict(exit_code=code, output=output, **flags))

    def save(self, history, session="fixture-session"):
        H["record"](self.profile, self.cwd, SITE, [self.skill], history, session)

    def read(self, site=SITE):
        return H["recall"](self.profile, self.cwd, site, [self.skill])

    def test_success_edit_failure_replay_and_no_plaintext(self):
        first = self.history("node --check docs/internal-name.mjs && git status --short --branch", output=SENTINEL)
        self.save(first)
        success = self.read()
        self.assertIn("успешно", success)
        self.assertIn("совпал", success)
        self.assertIn("Прошлый результат не подтверждает текущее состояние.", success)
        self.assertNotIn("Проверь заново", success)
        self.target.write_text("something else")
        self.save(first)
        self.assertIn("изменился", self.read())
        self.save(self.history(code=1, call="new"))
        self.save(first)
        self.assertIn("ошибка", self.read())
        self.assertNotIn("успешно", self.read())
        self.target.unlink()
        self.assertIn("удалён", self.read())
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("select count(*) from checks").fetchone(), (2,))
        for marker in (SENTINEL, SITE, "private-branch", "private-skill", "internal-name", "node --check", "fixture-session"):
            self.assertNotIn(marker.encode(), self.path.read_bytes())
            self.assertNotIn(marker, success)

    def test_branch_project_cwd_and_revision_isolation(self):
        self.save(self.history())
        self.assertEqual(self.read("other"), "")
        self.skill.scope = "portable"
        self.assertEqual(self.read("other"), "")
        self.assertEqual(H["recall"](self.profile, self.cwd.parent, SITE, [self.skill]), "")
        self.head.write_text("ref: refs/heads/elsewhere")
        self.assertFalse(self.read())
        self.head.write_text("ref: refs/heads/private-branch")
        self.assertTrue(self.read())
        self.skill.revision = "v2"
        self.assertFalse(self.read())
        self.save(self.history())
        self.assertFalse(self.read())

    def test_ignore_missing_ids_fallback_unrelated_and_wrong_tool_order(self):
        calls = self.history()
        for history in (calls[:1] + calls[3:] + calls[1:3], calls[:3] + calls[:1] + calls[3:],
                        calls[:1] + calls[3:], self.history(call=None), self.history(call=" "),
                        self.history(cwd_fallback=True), self.history(environment_recreated=True),
                        self.history("node --check ../foreign.js"), self.history("pytest --collect-only"),
                        self.history("pytest && echo 3 passed"), self.history("git status")):
            self.save(history)
        calls[2]["content"] = json.dumps(dict(success=True, path=self.skill.name + "/SKILL.md", skill_dir=str(self.cwd)))
        self.save(calls)
        self.assertFalse(self.path.exists())

    def test_edit_after_check_invalidates_same_turn_even_on_replay(self):
        for operation in ("patch", "write_file"):
            history = self.history(call=operation)
            self.save(history)
            self.target.write_text("edited after " + operation)
            self.save(history + tool(operation, "edit", {"path": "docs/internal-name.mjs"}, {"success": True}))
            self.assertIn("после проверки была правка", self.read())
            self.assertNotIn("успешно", self.read())
            self.save(history)
            self.assertNotIn("успешно", self.read())

    def test_supported_checks_and_empty_runs(self):
        classify = H["classify"]
        for command, output, expected in (
            ("python -m pytest -q", "4 passed in 1s", "pass"),
            ("pytest -v", "1 passed", "pass"),
            ("pytest", "no tests ran", "unknown"),
            ("pytest", "2 failed, 7 passed", "fail"),
            ("npm test", "Tests: 3 passed", "pass"),
            ("npm test", "0 passed", "unknown"),
            ("node --test", "# pass 1\n# fail 0", "pass"),
            ("python -m unittest discover", "Ran 2 tests in 0.02s\nOK", "pass"),
            ("python -m unittest", "Ran 0 tests\nOK", "unknown"),
            ("python -m py_compile tools/fixture.py", "", "pass"),
            ("cargo test", "test result: ok. 3 passed; 0 failed", "pass"),
            ("dotnet test", "Failed: 0, Passed: 4", "pass"),
            ("go test ./...", "ok  example/pkg 0.1s", "pass"),
            ("Invoke-Pester", "Tests Passed: 2, Failed: 0", "pass"),
        ):
            with self.subTest(command=command, output=output):
                self.assertEqual(classify({"command": command}, dict(exit_code=0, output=output))[1], expected)
        for command in ("pytest -V", "pytest ../other/test.py", "pytest a.py b/../c.py",
                        "pytest --rootdir=/outside", "pytest --rootdir=D:\\other", "pytest --rootdir=../repo"):
            self.assertIsNone(classify({"command": command}, dict(exit_code=0, output="2 passed")))
        target = self.cwd / "test_demo.py"
        target.write_text("initial")
        self.save(self.history("pytest -q test_demo.py::test_demo", output="1 passed"))
        self.assertIn("успешно", self.read())
        target.write_text("changed")
        self.assertIn("изменился", self.read())
        self.save(self.history("pytest -q", code=5, output="no tests ran", call="empty"))
        self.assertNotIn("успешно", self.read())
        self.save(self.history("pytest -q", code=1, output="1 failed", call="failed"))
        self.assertIn("ошибка", self.read())

    def test_bounded_rows_corruption_and_untrusted_paths(self):
        with patch.dict(H["record"].__globals__, LIMIT=3):
            for index in range(5):
                self.save(self.history(call=str(index)))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("select count(*) from checks").fetchone(), (3,))
            db.execute("BEGIN EXCLUSIVE")
            self.save(self.history(call="busy"))
            self.assertFalse(self.read())
        self.path.write_bytes(b"corrupt")
        self.assertFalse(self.read())
        self.save(self.history())
        self.assertEqual(self.path.read_bytes(), b"corrupt")
        os.link(self.path, self.cwd / "other")
        self.save(self.history())
        self.assertFalse(self.read())
        self.assertEqual(self.path.read_bytes(), b"corrupt")


if __name__ == "__main__":
    unittest.main()
