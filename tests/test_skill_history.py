"""Project history fixtures use only synthetic workspaces and transcripts."""

import hashlib
import json
import runpy
import sqlite3
import tempfile
import unittest
from pathlib import Path


CATALOG = runpy.run_path(str(Path(__file__).resolve().parents[1] / "skill-catalog.py"))
READ_HISTORY = CATALOG["read_project_history"]
PROJECT_ID = "abcdef012345"
CANARY = "private-canary-027"


class SkillHistoryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name).resolve()
        self.profile = root / "profile"
        self.profile.mkdir()
        self.project = root / "project"
        self.project.mkdir()
        self.db = self.profile / "state.db"
        self.conn = sqlite3.connect(self.db)
        self.addCleanup(self.conn.close)
        self.conn.executescript("""
            CREATE TABLE sessions(id TEXT, cwd TEXT, git_repo_root TEXT, started_at REAL, hidden INTEGER);
            CREATE TABLE messages(id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT,
                tool_name TEXT, tool_call_id TEXT, tool_calls TEXT, active INTEGER DEFAULT 1,
                compacted INTEGER DEFAULT 0, tool_call_uid TEXT, tool_call_uids TEXT);
        """)
        self.skills = [
            {"id": "category/assembly", "title": "Проверка сборки", "scope": "project", "project_id": PROJECT_ID},
            {"id": "another-project", "title": "Наименование другого проекта", "scope": "project", "project_id": "dcba12345678"},
        ]
        self.add_session("selected", self.project)
        self.next_id = 0

    def add_session(self, name, cwd, git_root=None, hidden=0):
        self.conn.execute("INSERT INTO sessions VALUES (?,?,?,?,?)",
                          (name, str(cwd), str(git_root) if git_root else None, 1_787_750_400, hidden))

    def action(self, tool, params, result, *, session="selected", active=1, compacted=0, wrong_uid=False):
        self.next_id += 1
        name = f"call_{self.next_id}"
        uid = f"uid_{self.next_id}"
        function = {"name": tool, "arguments": json.dumps(params)}
        self.conn.execute(
            "INSERT INTO messages(session_id,role,content,tool_calls,tool_call_uids) VALUES (?,?,?,?,?)",
            (session, "assistant", CANARY, json.dumps([{"id": name, "function": function}]), json.dumps({name: uid})),
        )
        self.conn.execute(
            """INSERT INTO messages(session_id,role,content,tool_name,tool_call_id,active,compacted,tool_call_uid)
               VALUES (?,?,?,?,?,?,?,?)""",
            (session, "tool", json.dumps(result), tool, name, active, compacted, "wrong" if wrong_uid else uid),
        )

    def view(self, name="assembly", **kwargs):
        self.action("skill_view", {"name": name}, {
            "name": name, "success": True, "content": CANARY, "path": str(self.profile / CANARY),
        }, **kwargs)

    def read(self):
        self.conn.commit()
        return READ_HISTORY(self.profile, self.project, PROJECT_ID, self.skills)

    def test_pairs_reads_writes_and_checks_without_serializing_transcript(self):
        self.action("terminal", {"command": "node --check early.js"}, {"exit_code": 0})
        self.view()
        self.action("read_file", {"path": str(self.project / CANARY)}, {"content": CANARY, "total_lines": 3})
        self.action("skill_manage", {"operations": [
            {"name": "category/assembly", "action": "create", "content": CANARY},
            {"name": "category/assembly", "action": "write_file", "file_path": "scripts/check.py", "file_content": CANARY},
        ]}, {"success": True, "results": [
            {"name": "category/assembly", "action": "create", "success": True},
            {"name": "category/assembly", "action": "write_file", "success": True},
        ]})
        self.view("category/assembly")
        self.action("terminal", {"command": "node --check first.js && node --check second.js && git status --short"}, {
            "exit_code": 0, "error": None, "output": CANARY,
        })
        self.action("terminal", {"command": "python -m unittest discover"}, {"exit_code": 0, "output": "Ran 0 tests"})
        self.view("another-project")
        data = self.read()
        self.assertEqual(data["status"], "available")
        activity, = data["sessions"]
        self.assertEqual(activity["file_reads"], 1)
        self.assertEqual([event["action"] for event in activity["writes"]], ["created", "updated"])
        self.assertEqual([event["after_write"] for event in activity["skill_reads"]], [False, True, False])
        self.assertIsNone(activity["skill_reads"][2]["title"])
        self.assertEqual(activity["skill_reads"][0]["title"], "Проверка сборки")
        # Quality is session-wide, even for the initial command before skill_view.
        self.assertEqual(activity["checks"], [{"kind": "javascript-syntax", "count": 3}])
        self.assertEqual(activity["unconfirmed_checks"], [{"kind": "test", "count": 1}])
        self.assertEqual(activity["git_status_reads"], 1)
        serialized = json.dumps(data, ensure_ascii=False)
        for forbidden in (CANARY, str(self.project), "first.js", "check.py", "another-project", "call_", "uid_", "selected"):
            self.assertNotIn(forbidden, serialized)

    def test_failed_rolled_back_staged_and_unpaired_events_are_omitted(self):
        requested = {"operations": [{"name": "assembly", "action": "create"}]}
        receipt = {"name": "assembly", "action": "create", "success": True}
        self.action("skill_manage", requested, {"success": False, "results": [receipt]})
        self.action("skill_manage", requested, {"success": True, "staged": True, "results": [receipt]})
        self.action("skill_manage", requested, {"success": True, "results": [receipt | {"name": "other"}]})
        self.action("skill_manage", {"name": "assembly", "action": "patch"}, {"success": True}, wrong_uid=True)
        self.view(active=0)
        self.view(compacted=1)
        self.assertEqual(self.read(), {"status": "empty", "sessions": []})
        self.view()
        for command, outcome in (
            ("node --check file.js; git status", {"exit_code": 0}),
            ("git status --short", {"exit_code": 1}),
            ("pytest", {"exit_code": 0, "error": CANARY}),
            ("pytest", {"exit_code": 0, "verification_evidence": {"kind": "test", "status": "failed"}}),
        ):
            self.action("terminal", {"command": command}, outcome)
        self.action("terminal", {"command": "pytest", "workdir": str(self.profile)}, {"exit_code": 0})
        self.action("skill_manage", {"action": "patch", "name": "assembly"}, {"success": True})
        activity, = self.read()["sessions"]
        self.assertEqual(activity["checks"], [])
        self.assertEqual(activity["failed_checks"], [{"kind": "test", "count": 2}])
        self.assertEqual(activity["git_status_reads"], 0)
        self.assertEqual(activity["writes"], [{"title": "Проверка сборки", "action": "updated"}])

    def test_only_selected_root_checkout_visible_rows_and_read_only_wal(self):
        (self.project / ".git").mkdir()
        nested = self.project / "ordinary subfolder"
        nested.mkdir()
        inner = nested / "nested repository"
        inner.mkdir()
        (inner / ".git").mkdir()
        self.add_session("nearby", self.project.with_name(self.project.name + "-different"))
        self.add_session("hidden", self.project, hidden=1)
        self.add_session("subproject", inner)
        self.add_session("ordinary", nested, self.project)
        for session in ("nearby", "hidden", "subproject", "ordinary"):
            self.view(session=session)
        self.conn.commit()
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute("PRAGMA wal_autocheckpoint=0")
        self.action("terminal", {"command": "pytest"}, {"exit_code": 0, "output": "3 passed"}, session="ordinary")
        self.conn.commit()
        wal = self.db.with_name("state.db-wal")
        before = {path: path.read_bytes() for path in (self.db, wal)}
        activity, = self.read()["sessions"]
        self.assertEqual(activity["checks"], [{"kind": "test", "count": 1}])
        self.assertEqual(len(activity["skill_reads"]), 1)
        self.assertEqual(before, {path: path.read_bytes() for path in before})

    def test_latest_meaningful_session_needs_no_skill_and_no_raw_logs(self):
        self.view()
        for session in ("t-checks", "u-status", "v-empty"):
            self.add_session(session, self.project)
        self.action("terminal", {"command": "git status --short"}, {"exit_code": 0}, session="u-status")
        for command, output in (
            ("pytest", "2 passed in 0.20s"),
            ("python -m unittest discover", "Ran 2 tests in 0.3s\n\nOK"),
            ("pytest", "1 failed, 2 passed"),
            ("pytest", "no tests ran"),
            ("pytest", ""),
            ("python -m unittest discover", "Ran 0 tests in 0.1s\n\nOK"),
            ("python -m py_compile example.py", ""),
            ("node --check example.js", ""),
            ("pytest --collect-only", "2 passed"),
        ):
            self.action("terminal", {"command": command}, {"exit_code": 0, "output": CANARY + "\n" + output}, session="t-checks")
        recent, older = self.read()["sessions"]
        self.assertTrue(older["skill_reads"])
        self.assertEqual(recent["checks"], [
            {"kind": "javascript-syntax", "count": 1}, {"kind": "python-syntax", "count": 1},
            {"kind": "test", "count": 2}])
        self.assertEqual(recent["failed_checks"], [{"kind": "test", "count": 1}])
        self.assertEqual(recent["unconfirmed_checks"], [{"kind": "test", "count": 3}])
        for value in (CANARY, "example", "pytest", "passed", "unittest"):
            self.assertNotIn(value, json.dumps(recent))

    def test_history_requires_paired_project_bound_receipts(self):
        passed = {"exit_code": 0, "output": "3 passed"}
        self.action("terminal", {"command": "pytest"}, passed, wrong_uid=True)
        self.action("terminal", {"command": "pytest", "workdir": str(self.profile)}, passed)
        self.action("terminal", {"command": "pytest", "background": True}, passed)
        self.action("terminal", {"command": "node --check ../other.js"}, passed)
        for extra in ({"timed_out": True}, {"cwd_fallback": True}, {"exit_code": False}, {"status": "running"}):
            self.action("terminal", {"command": "pytest"}, passed | extra)
        native = {"kind": "verify", "status": "passed", "canonical_command": "make verify"}
        self.action("terminal", {"command": "echo example"}, passed | {"verification_evidence": native})
        self.action("read_file", {"path": str(self.profile / CANARY)}, {"content": CANARY, "total_lines": 1})
        self.assertEqual(self.read()["status"], "empty")
        self.action("terminal", {"command": "make verify"}, {"exit_code": 0, "verification_evidence": native})
        self.action("terminal", {"command": "pytest && pytest"}, passed)
        self.action("terminal", {"command": "pytest && git status"}, passed | {"exit_code": 1})
        row, = self.read()["sessions"]
        self.assertEqual(row["checks"], [{"kind": "verification", "count": 1}])
        self.assertEqual(row["failed_checks"], [{"kind": "chain", "count": 1}])
        self.assertEqual(row["unconfirmed_checks"], [{"kind": "chain", "count": 1}])

    def test_only_checks_started_after_confirmed_project_edits_are_current(self):
        change = {"files_modified": [str(self.project / CANARY)], "success": True}
        self.action("terminal", {"command": "pytest"}, {"exit_code": 0, "output": "3 passed"})
        for extra in ({"success": False}, {"no_change": True}, {"staged": True},
                      {"files_modified": [str(self.profile / CANARY)]}):
            self.action("patch", {}, change | extra)
        row, = self.read()["sessions"]
        self.assertEqual((row["files_changed"], row["checks_since_edit"]), (0, ["test"]))
        self.action("write_file", {}, change | {"bytes_written": 10})
        self.action("patch", {}, change | {"files_created": [str(self.project / "more.txt")]})
        self.action("terminal", {"command": "pytest"}, {"exit_code": 0, "output": "2 passed"})
        # Start the test before the patch finishes, then receive the test result.
        self.conn.execute("UPDATE messages SET id=100 WHERE id=(SELECT max(id)-2 FROM messages)")
        self.conn.execute("UPDATE messages SET id=101 WHERE id=(SELECT max(id) FROM messages WHERE id<100)")
        row, = self.read()["sessions"]
        self.assertEqual((row["files_changed"], row["checks_since_edit"]), (2, []))
        self.action("terminal", {"command": "node --check file.js"}, {"exit_code": 0})
        row, = self.read()["sessions"]
        self.assertEqual(row["checks_since_edit"], ["javascript-syntax"])
        self.assertNotIn(CANARY, json.dumps(row))

    def test_long_history_inspects_the_latest_results(self):
        self.conn.executemany("INSERT INTO messages(session_id,role,tool_calls) VALUES ('selected','assistant',?)",
                              [("[]",)] * 2401)
        self.action("terminal", {"command": "pytest"}, {"exit_code": 1})
        row, = self.read()["sessions"]
        self.assertEqual(row["failed_checks"], [{"kind": "test", "count": 1}])

    def test_missing_project_and_legacy_database_are_distinct(self):
        self.assertEqual(READ_HISTORY(self.profile, None, None, [])["status"], "no-project")
        self.conn.execute("DROP TABLE messages")
        self.assertEqual(self.read()["status"], "unknown")
        self.assertEqual(READ_HISTORY(self.profile / "missing", self.project, PROJECT_ID, [])["status"], "unknown")
        self.assertFalse((self.profile / "missing").exists())


class SkillCardTests(unittest.TestCase):
    def test_preview_keeps_long_safe_steps_and_omits_sensitive_blocks(self):
        long_line = "Сверьте размеры образца и сохраните результат в отдельной таблице. " * 16
        body = "\n".join([
            "## Действия", "Начало безопасного раздела", "", long_line, "",
            r"Чувствительная строка C:\fixture\local.txt", "Полезная строка после пути", "",
            "-----BEGIN PRIVATE KEY-----", "private-part-A", "", "private-part-B", "-----END PRIVATE KEY-----",
            "Продолжение после ключа", "", "token: |", "  folded-secret-A", "", "  folded-secret-B",
            "Продолжение после поля", "", "~~~yaml", 'password: "partial-value', "split-value", 'more-value"', "~~~",
            "Конец безопасного раздела",
        ])
        steps = CATALOG["_steps"](body)
        self.assertIn(long_line.strip(), steps)
        self.assertIn("Полезная строка после пути", steps)
        self.assertIn("Продолжение после поля", steps)
        self.assertIn("Конец безопасного раздела", steps)
        self.assertIn(CATALOG["PREVIEW_REDACTION"], steps)
        for private in ("local.txt", "private-part", "folded-secret", "partial-value", "split-value", "more-value"):
            self.assertNotIn(private, steps)

    def test_current_russian_card_wins_and_stale_or_sensitive_card_falls_back(self):
        with tempfile.TemporaryDirectory() as temp:
            profile = Path(temp)
            skill = profile / "skills" / "fixture-skill"
            (skill / "references").mkdir(parents=True)
            (skill / "scripts").mkdir()
            (skill / "scripts" / "check.py").write_text("pass\n", encoding="utf-8")
            (profile / "skills" / ".usage.json").write_text('{"fixture-skill":{"created_by":"agent"}}', encoding="utf-8")
            raw = ("---\ntitle: Русская запасная карточка\ncategory: cad-design\n"
                   "card_when: После настройки образца\ncard_action: Сравнивает исходные размеры\n"
                   "card_result: Показывает различия\n---\n## Действия\n\nПроверить контрольный размер\n")
            source = skill / "SKILL.md"
            source.write_bytes(raw.replace("\n", "\r\n").encode("utf-8-sig"))
            sidecar = skill / "references" / "tiit-card.ru.json"
            current = {"title": "Карточка проверки", "when": "После изменения детали", "action": "Сверяет размеры",
                       "result": "Список отклонений", "idea": "Добавить второй образец",
                       "sha256": hashlib.sha256(raw.encode("utf-8")).hexdigest()}
            sidecar.write_text(json.dumps(current, ensure_ascii=False), encoding="utf-8")
            row, = CATALOG["list_skills"](profile, include_steps=False)
            self.assertEqual(row["card"], {k: v for k, v in current.items() if k != "sha256"})
            self.assertEqual(row["display_category"], "CAD и проектирование")
            self.assertEqual(row["instruction_chars"], len(raw))
            self.assertEqual(row["scripts"], ["scripts/check.py"])
            self.assertNotIn("steps", row)
            sidecar.write_text(json.dumps(current | {"idea": r"Открыть C:\fixture\secret"}, ensure_ascii=False), encoding="utf-8")
            unsafe, = CATALOG["list_skills"](profile)
            self.assertEqual(unsafe["card"]["title"], "Русская запасная карточка")
            self.assertIsNone(unsafe["card"]["idea"])
            sidecar.write_text(json.dumps(current, ensure_ascii=False), encoding="utf-8")
            source.write_text(raw + "\nНовая инструкция.", encoding="utf-8")
            stale, = CATALOG["list_skills"](profile)
            self.assertEqual(stale["card"]["action"], "Сравнивает исходные размеры")
            audit = CATALOG["_audit_prompt"]([stale])
            self.assertIn("Проверить контрольный размер", audit)
            self.assertNotIn("Карточка проверки", audit)
            self.assertNotIn("instruction_chars", audit)


if __name__ == "__main__":
    unittest.main()
