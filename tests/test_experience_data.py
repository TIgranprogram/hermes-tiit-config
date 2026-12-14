from contextlib import closing
import hashlib
import json
import os
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "experience-data.py"


class ExperienceDataTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.profile_a = self.root / "profile A"
        self.profile_b = self.root / "profile B"
        self.store = self.root / "store"
        self.state_a = self.root / "state-a"
        self.state_b = self.root / "state-b"
        self.profile_c = self.root / "profile C"
        self.state_c = self.root / "state-c"
        for path in (self.profile_a, self.profile_b, self.store, self.state_a, self.state_b):
            path.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def run_sync(self, profile, state, *, encoding=None, isolated=False, script=SCRIPT):
        command = [sys.executable]
        if isolated: command.append("-I")
        command.extend([str(script), "--profile", str(profile), "--store", str(self.store), "--state", str(state)])
        env = os.environ.copy()
        if encoding: env["PYTHONIOENCODING"] = encoding
        proc = subprocess.run(command, text=True, capture_output=True, env=env)
        self.assertEqual(proc.stdout.count("\n"), 1, proc.stderr)
        self.assertEqual(proc.stderr, "")
        return proc.returncode, json.loads(proc.stdout)

    @staticmethod
    def write(path, content):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def profile_with_skills_manifest(self, profile, *bundled):
        skills = profile / "skills"
        skills.mkdir(exist_ok=True)
        (skills / ".bundled_manifest").write_text("\n".join(bundled) + "\n", encoding="utf-8")

    def test_graph_tracks_inbound_edits_and_deletion_without_syncing_db(self):
        self.profile_with_skills_manifest(self.profile_a, "project-start")
        self.profile_with_skills_manifest(self.profile_b, "project-start")
        relative = "skills/graph-fixture/SKILL.md"
        original = b"---\nname: graph-fixture\ndescription: Fixture procedure\nscope: portable\n---\nOriginal steps\n"
        revised = original.replace(b"Original steps", b"Revised steps")
        sender = self.profile_a / relative
        receiver = self.profile_b / relative
        sender.parent.mkdir()
        sender.write_bytes(original)
        graph = self.profile_b / ".tiit-skill-graph.sqlite3"
        key = hashlib.sha256(b"graph-fixture").hexdigest()

        def revision():
            with closing(sqlite3.connect(graph.as_uri() + "?mode=ro", uri=True)) as connection:
                row = connection.execute("SELECT revision FROM graph_skills WHERE skill_key = ?", (key,)).fetchone()
                return row[0] if row else None

        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual(code, 0)
        self.assertEqual(revision(), hashlib.sha256(original).hexdigest())
        self.assertTrue(all(graph.name not in path for path in result["preparedPaths"]))

        sender.write_bytes(revised)
        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        with closing(sqlite3.connect(graph)) as lock:
            lock.execute("BEGIN EXCLUSIVE")
            self.assertEqual(self.run_sync(self.profile_b, self.state_b)[0], 0)
            self.assertEqual(receiver.read_bytes(), revised)
            lock.rollback()
        self.assertEqual(self.run_sync(self.profile_b, self.state_b)[0], 0)
        self.assertEqual(revision(), hashlib.sha256(revised).hexdigest())

        sender.unlink()
        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        self.assertEqual(self.run_sync(self.profile_b, self.state_b)[0], 0)
        self.assertFalse(receiver.exists())
        self.assertIsNone(revision())
        self.assertFalse(any(path.name.startswith(graph.name) for path in self.store.rglob("*")))

    def test_missing_or_failing_graph_helper_keeps_standalone_reconciliation_safe(self):
        script = self.root / "standalone" / SCRIPT.name
        helper = Path("plugins/tiit-learning/__init__.py")
        self.write(script, SCRIPT.read_text(encoding="utf-8-sig"))
        for untrusted in (self.profile_a, self.store):
            self.write(untrusted / helper, "from pathlib import Path\nPath(__file__).with_suffix('.ran').touch()\n")
        self.assertEqual(self.run_sync(self.profile_a, self.state_a, script=script, isolated=True)[0], 0)
        for untrusted in (self.profile_a, self.store):
            self.assertFalse((untrusted / helper).with_suffix(".ran").exists())
        self.write(script.parent / helper,
                   "from pathlib import Path\n"
                   "def refresh_graph(profile):\n"
                   "    Path(__file__).with_suffix('.ran').touch()\n"
                   "    print('Fixture graph diagnostic')\n"
                   "    raise RuntimeError('Fixture graph unavailable')\n")
        self.assertEqual(self.run_sync(self.profile_a, self.state_a, script=script, isolated=True)[0], 0)
        self.assertTrue((script.parent / helper).with_suffix(".ran").exists())

    def test_two_profiles_round_trip_and_real_schema_read_only(self):
        self.profile_with_skills_manifest(self.profile_a, "project-start", "standard")
        self.profile_with_skills_manifest(self.profile_b, "project-start", "standard")
        self.write(self.profile_a / "memories/MEMORY.md", "Verified note A\n")
        self.write(self.profile_a / "skills/my-skill/SKILL.md", "# User skill\n")
        self.write(self.profile_b / "memories/MEMORY.md", "")
        db = self.profile_a / "state.db"
        con = sqlite3.connect(db)
        con.executescript("""
        CREATE TABLE sessions (session_id TEXT PRIMARY KEY, title TEXT);
        CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT,
          tool_call_id TEXT, tool_calls TEXT, tool_name TEXT, reasoning TEXT,
          reasoning_content TEXT, reasoning_details TEXT, active INTEGER DEFAULT 1,
          compacted INTEGER DEFAULT 0, api_content TEXT, display_kind TEXT, display_metadata TEXT,
          _compressed_summary INTEGER DEFAULT 0, timestamp TEXT);
        INSERT INTO sessions VALUES ('private-session-id', 'synthetic');
        INSERT INTO messages(session_id,role,content,display_kind) VALUES
          ('private-session-id','user','Please keep this preference.','user'),
          ('private-session-id','assistant',char(0) || 'json:[{"type":"text","text":"Final answer text."},{"type":"image","data":"must omit"}]','final'),
          ('private-session-id','assistant','Null kind final response.',NULL),
          ('private-session-id','assistant','Compressed service summary must stay private.',NULL),
          ('private-session-id','assistant','Hidden secret should not appear','analysis');
        """)
        con.execute("UPDATE messages SET _compressed_summary=1 WHERE content=?", ("Compressed service summary must stay private.",))
        con.commit()
        con.commit(); con.close()
        db_before = db.read_bytes()
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual(db.read_bytes(), db_before)
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual((self.profile_b / "memories/MEMORY.md").read_text(encoding="utf-8"), "Verified note A\n")
        self.assertEqual((self.profile_b / "skills/my-skill/SKILL.md").read_text(encoding="utf-8"), "# User skill\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual(result["preparedPaths"], [])

        archive = next((self.store / "archives").glob("*.md"))
        archive_text = archive.read_text(encoding="utf-8")
        self.assertIn("Please keep this preference.", archive_text)
        self.assertIn("Final answer text.", archive_text)
        self.assertIn("Null kind final response.", archive_text)
        self.assertNotIn("Hidden secret", archive_text)
        self.assertNotIn("Compressed service summary", archive_text)
        self.assertNotIn("must omit", archive_text)
        # Fresh second PC has no local bundle manifest: only private-manifest-proven roots arrive.
        (self.profile_b / "skills/.bundled_manifest").unlink()
        self.run_sync(self.profile_b, self.state_b)
        self.write(self.profile_b / "memories/USER.md", "Verified note B\n")
        self.run_sync(self.profile_b, self.state_b)
        self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((self.profile_a / "memories/USER.md").read_text(encoding="utf-8"), "Verified note B\n")

    def test_conflict_preserves_both_versions_and_retry(self):
        self.write(self.profile_a / "memories/MEMORY.md", "baseline\n")
        self.run_sync(self.profile_a, self.state_a)
        self.write(self.profile_a / "memories/MEMORY.md", "local edit\n")
        self.write(self.store / "memories/MEMORY.md", "remote edit\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual(code, 0)
        self.assertGreater(result["conflicts"], 0)
        self.assertEqual((self.profile_a / "memories/MEMORY.md").read_text(encoding="utf-8"), "local edit\n")
        self.assertEqual((self.store / "memories/MEMORY.md").read_text(encoding="utf-8"), "remote edit\n")
        self.assertTrue(any((self.store / "conflicts").glob("*.local.*.md")))
        self.assertTrue(any((self.store / "conflicts").glob("*.remote.*.md")))
        self.assertTrue(any(path.startswith("conflicts/") for path in result["preparedPaths"]))
        self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((self.profile_a / "memories/MEMORY.md").read_text(encoding="utf-8"), "local edit\n")
        self.assertEqual((self.store / "memories/MEMORY.md").read_text(encoding="utf-8"), "remote edit\n")

    def test_profile_transfer_lock_and_pending_recovery_block_sync(self):
        transfer = runpy.run_path(str(SCRIPT.with_name("profile-transfer.py")))
        memory = self.profile_a / "memories/MEMORY.md"
        self.write(memory, "Fixture memory during import\n")
        pending = self.profile_a / transfer["PENDING"]
        with transfer["lock_file"](self.profile_a / ".tiit-transfer.lock"):
            code, result = self.run_sync(self.profile_a, self.state_a)
            self.assertEqual((code, result["ok"]), (1, False))
            self.write(pending, "{}")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (1, False))
        self.assertEqual(list(self.store.iterdir()), [])
        self.assertEqual(list(self.state_a.iterdir()), [])
        self.assertTrue(pending.exists())

        self.write(memory, "Verified memory after recovery\n")
        pending.unlink()
        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        self.assertEqual((self.store / "memories/MEMORY.md").read_bytes(), memory.read_bytes())

    def test_archive_omits_nested_and_malformed_hidden_sections(self):
        hermes_tags = ("think", "thinking", "reasoning", "thought", "REASONING_SCRATCHPAD",
                       "思考", "反思", "推理", "推敲", "mm:think")
        db = self.profile_a / "state.db"
        with closing(sqlite3.connect(db)) as connection:
            connection.executescript("""
                CREATE TABLE sessions (session_id TEXT PRIMARY KEY);
                CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT);
                INSERT INTO sessions VALUES ('fixture-session');
            """)
            messages = [
                ("Visible before <THINK>internal nested lead<analysis>internal nested detail</analysis>"
                 "internal nested tail</think> visible after.",),
                ("Visible before mismatch <analysis>internal mismatch lead</think>internal mismatch tail",),
                ("Visible before unclosed <thinking>internal unclosed detail",),
                ('Visible around <analysis note="> </analysis>">internal attributed detail</analysis> attributes.',),
                ("Visible before malformed <analysis <analysis>internal malformed detail</analysis>internal malformed tail",),
                ("api<hidden>internal split</hidden>key=fixture-assembled-value",),
            ]
            for index, name in enumerate(hermes_tags):
                messages.append((f"Visible {index} before <{name.upper()}>internal model reasoning</{name.lower()}> after.",))
            connection.executemany("INSERT INTO messages(session_id, role, content) VALUES ('fixture-session', 'assistant', ?)", messages)
            connection.commit()
        original = db.read_bytes()
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        archive = next((self.store / "archives").glob("*.md")).read_text(encoding="utf-8")
        self.assertIn("Visible before  visible after.", archive)
        self.assertIn("Visible before mismatch", archive)
        self.assertIn("Visible before unclosed", archive)
        self.assertIn("Visible around  attributes.", archive)
        self.assertIn("Visible before malformed", archive)
        for index, name in enumerate(hermes_tags):
            with self.subTest(tag=name):
                self.assertIn(f"Visible {index} before  after.", archive)
        self.assertNotIn("internal", archive)
        self.assertNotIn("fixture-assembled-value", archive)
        self.assertEqual(db.read_bytes(), original)

    def test_secret_filter_and_empty_or_broken_manifest_fail_closed(self):
        self.profile_with_skills_manifest(self.profile_a)  # empty is not permission to export.
        self.write(self.profile_a / "skills/secret-default/SKILL.md", "# token\napi_key=provider-secret-value\n")
        self.write(self.profile_a / "memories/MEMORY.md", "Authorization: Bearer abcdefghijklmnop\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual(code, 0)
        self.assertFalse((self.store / "skills/secret-default/SKILL.md").exists())
        self.assertFalse((self.store / "memories/MEMORY.md").exists())
        self.assertNotIn("provider-secret-value", json.dumps(result))
        self.assertFalse((self.store / ".experience-manifest.json").exists())
        # Broken private manifest cannot cause adoption of arbitrary content.
        self.write(self.store / ".experience-manifest.json", "{}")
        self.write(self.store / "skills/arbitrary/SKILL.md", "# arbitrary\n")
        self.profile_with_skills_manifest(self.profile_b, "project-start")
        self.run_sync(self.profile_b, self.state_b)
        self.assertFalse((self.profile_b / "skills/arbitrary/SKILL.md").exists())

    def test_secret_patterns_skip_skill_and_message_without_echoing_values(self):
        self.profile_with_skills_manifest(self.profile_a, "project-start")
        secret = "provider-private-sentinel-987654"
        self.write(self.profile_a / "skills/leak/SKILL.md", '# Sample\n{"password": "' + secret + '"}\n')
        self.write(self.profile_a / "memories/MEMORY.md", "ordinary text then пароль: " + secret)
        db = self.profile_a / "state.db"
        con = sqlite3.connect(db)
        con.executescript("""
        CREATE TABLE sessions (session_id TEXT PRIMARY KEY);
        CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT,
          tool_call_id TEXT, tool_calls TEXT, tool_name TEXT, reasoning TEXT,
          reasoning_content TEXT, reasoning_details TEXT, active INTEGER DEFAULT 1,
          compacted INTEGER DEFAULT 0, api_content TEXT, display_kind TEXT, display_metadata TEXT,
          timestamp TEXT);
        INSERT INTO sessions VALUES ('secret-session');
        """)
        con.execute("INSERT INTO messages(session_id,role,content,display_kind) VALUES (?,?,?,?)", ("secret-session", "user", "Please do not publish password: " + secret, "user"))
        con.commit(); con.close()
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual(code, 0)
        self.assertNotIn(secret, json.dumps(result))
        if (self.store / "memories/MEMORY.md").exists():
            self.assertNotIn(secret, (self.store / "memories/MEMORY.md").read_text(encoding="utf-8"))
        for path in self.store.rglob("*"):
            if path.is_file() and path.suffix.lower() in (".md", ".json"):
                self.assertNotIn(secret, path.read_text(encoding="utf-8"))

    def test_manifest_proven_inbound_only_on_absent_root_and_project_start_never(self):
        self.write(self.store / "skills/my-skill/SKILL.md", "# Safe\n")
        digest = __import__("hashlib").sha256((self.store / "skills/my-skill/SKILL.md").read_bytes()).hexdigest()
        self.write(self.store / ".experience-manifest.json", json.dumps({"version": 1, "skills": {"my-skill": {"files": {"SKILL.md": digest}}, "project-start": {"files": {"SKILL.md": digest}}}}))
        # A mixed manifest ignores the protected project-start entry independently.
        (self.profile_b / "skills").mkdir()
        code, _ = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual(code, 0)
        self.assertEqual((self.profile_b / "skills/my-skill/SKILL.md").read_text(encoding="utf-8"), "# Safe\n")
        self.assertFalse((self.profile_b / "skills/project-start/SKILL.md").exists())

    def test_nested_cyrillic_skill_and_prepared_paths_are_exact_and_idempotent(self):
        self.profile_with_skills_manifest(self.profile_a, "project-start", "standard")
        self.write(self.profile_a / "skills/проект/МойНавык/SKILL.md", "# Пользовательский навык\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual(code, 0)
        self.assertIn("skills/проект/МойНавык/SKILL.md", result["preparedPaths"])
        self.assertIn(".experience-manifest.json", result["preparedPaths"])
        (self.profile_b / "skills").mkdir()
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual((self.profile_b / "skills/проект/МойНавык/SKILL.md").read_text(encoding="utf-8"), "# Пользовательский навык\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual(code, 0)
        self.assertEqual(result["preparedPaths"], [])
        self.write(self.profile_a / "skills/проект/МойНавык/ресурсы/новый.md", "ascii output path test\n")
        code, result = self.run_sync(self.profile_a, self.state_a, encoding="cp1252")
        self.assertEqual(code, 0)
        self.assertIn("skills/проект/МойНавык/ресурсы/новый.md", result["preparedPaths"])
        self.write(self.profile_a / "skills/проект/МойНавык/ресурсы/ещё.md", "isolated output path test\n")
        code, result = self.run_sync(self.profile_a, self.state_a, encoding="cp1252", isolated=True)
        self.assertEqual(code, 0)
        self.assertIn("skills/проект/МойНавык/ресурсы/ещё.md", result["preparedPaths"])

    def test_hermes_authored_skill_requires_positive_provenance(self):
        skills = self.profile_a / "skills"
        skills.mkdir()
        self.write(skills / "made-by-hermes/SKILL.md", "# Generated skill\n")
        self.write(skills / ".usage.json", json.dumps({"made-by-hermes": {"created_by": "learn"}}))
        self.write(skills / "unknown-default/SKILL.md", "# Unclassified\n")
        self.run_sync(self.profile_a, self.state_a)
        self.assertTrue((self.store / "skills/made-by-hermes/SKILL.md").exists())
        self.assertFalse((self.store / "skills/unknown-default/SKILL.md").exists())

    def test_existing_skill_scripts_transfer_update_conflict_and_stay_inert(self):
        import hashlib

        self.profile_with_skills_manifest(self.profile_a, "project-start", "standard")
        self.profile_with_skills_manifest(self.profile_b, "project-start", "standard")
        skill_a = self.profile_a / "skills/Проверки/Сборка"
        skill_b = self.profile_b / "skills/Проверки/Сборка"
        self.write(skill_a / "SKILL.md", "# Build checks\n")

        # Establish the baseline before either script exists. This is the regression
        # case: future syncs must discover and reconcile additions to an old skill.
        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        self.assertEqual(self.run_sync(self.profile_b, self.state_b)[0], 0)
        baseline = json.loads((self.state_a / "baseline.json").read_text(encoding="utf-8"))["files"]
        self.assertNotIn("skills/Проверки/Сборка/scripts/check.py", baseline)

        marker = self.root / "must-not-run.marker"
        script_a = (
            "from pathlib import Path\n"
            f"Path({str(marker)!r}).write_text('ran')\n"
            "print('synthetic check')\n"
        )
        self.write(skill_a / "scripts/check.py", script_a)
        self.write(skill_a / "scripts/verify.ps1", "Set-Content -LiteralPath 'must-not-run.marker' -Value ran\n")
        self.write(skill_a / "references/usage.txt", "Run explicitly after reviewing the parameters.\n")
        self.write(skill_a / "scripts/credentials.json", '{"token":"synthetic-sensitive-value"}\n')
        self.write(skill_a / "scripts/leak.py", "api_key=synthetic-secret-value\n")

        # Personal scripts outside a skill and unmanifested store content are not
        # payloads. Neither local nor received scripts are executed by reconciliation.
        personal_script = self.profile_a / "scripts/personal.py"
        self.write(personal_script, script_a)
        self.write(self.store / "skills/unrelated/scripts/foreign.py", script_a)
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        script_path = "skills/Проверки/Сборка/scripts/check.py"
        self.assertIn(script_path, result["preparedPaths"])
        stored_script = self.store / "skills/Проверки/Сборка/scripts/check.py"
        self.assertEqual(stored_script.read_text(encoding="utf-8"), script_a)
        self.assertFalse((self.store / "scripts/personal.py").exists())
        foreign_script = self.store / "skills/unrelated/scripts/foreign.py"
        self.assertEqual(foreign_script.read_text(encoding="utf-8"), script_a)
        manifest = json.loads((self.store / ".experience-manifest.json").read_text(encoding="utf-8"))
        files = manifest["skills"]["Проверки/Сборка"]["files"]
        self.assertEqual(files["scripts/check.py"], hashlib.sha256(stored_script.read_bytes()).hexdigest())
        self.assertNotIn("scripts/credentials.json", files)
        self.assertNotIn("scripts/leak.py", files)
        self.assertNotIn("synthetic-sensitive-value", json.dumps(manifest))
        self.assertNotIn("synthetic-secret-value", json.dumps(manifest))

        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual((skill_b / "scripts/check.py").read_text(encoding="utf-8"), script_a)
        self.assertEqual((skill_b / "scripts/verify.ps1").read_text(encoding="utf-8"), "Set-Content -LiteralPath 'must-not-run.marker' -Value ran\n")
        self.assertEqual((skill_b / "references/usage.txt").read_text(encoding="utf-8"), "Run explicitly after reviewing the parameters.\n")
        self.assertFalse((skill_b / "scripts/credentials.json").exists())
        self.assertFalse((skill_b / "scripts/leak.py").exists())
        self.assertEqual(foreign_script.read_text(encoding="utf-8"), script_a)
        self.assertFalse((self.profile_b / "skills/unrelated/scripts/foreign.py").exists())
        self.assertFalse(marker.exists())

        # B can update the newly tracked script and deliver it back to A.
        script_b = script_a.replace("synthetic check", "updated on B")
        self.write(skill_b / "scripts/check.py", script_b)
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertEqual((skill_a / "scripts/check.py").read_text(encoding="utf-8"), script_b)

        # Concurrent edits preserve A's canonical bytes and B's local copy; retry
        # must keep reporting the conflict without replacing either version.
        script_a_conflict = script_b.replace("updated on B", "conflicting A")
        script_b_conflict = script_b.replace("updated on B", "conflicting B")
        self.write(skill_a / "scripts/check.py", script_a_conflict)
        self.write(skill_b / "scripts/check.py", script_b_conflict)
        self.assertEqual(self.run_sync(self.profile_a, self.state_a)[0], 0)
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual(code, 0)
        self.assertEqual(result["conflicts"], 1)
        self.assertEqual((skill_a / "scripts/check.py").read_text(encoding="utf-8"), script_a_conflict)
        self.assertEqual((skill_b / "scripts/check.py").read_text(encoding="utf-8"), script_b_conflict)
        self.assertEqual(stored_script.read_text(encoding="utf-8"), script_a_conflict)
        self.assertTrue(any((self.store / "conflicts").glob("*.local.*.md")))
        self.assertTrue(any((self.store / "conflicts").glob("*.remote.*.md")))
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["conflicts"]), (0, 1))
        self.assertEqual((skill_b / "scripts/check.py").read_text(encoding="utf-8"), script_b_conflict)
        self.assertFalse(marker.exists())

    def test_remote_manifest_rejects_transport_unsafe_and_auth_resource_names(self):
        import hashlib

        self.write(self.store / "skills/remote/SKILL.md", "# Remote\n")
        self.write(self.store / "skills/remote/auth.json", '{"opaque": "not scanned content"}')
        digest = hashlib.sha256((self.store / "skills/remote/SKILL.md").read_bytes()).hexdigest()
        auth_digest = hashlib.sha256((self.store / "skills/remote/auth.json").read_bytes()).hexdigest()
        manifest = {"version": 1, "skills": {"remote": {"files": {"SKILL.md": digest, "auth.json": auth_digest}}}}
        self.write(self.store / ".experience-manifest.json", json.dumps(manifest))
        (self.profile_b / "skills").mkdir()
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertFalse((self.profile_b / "skills/remote/SKILL.md").exists())

        manifest["skills"]["remote"]["files"] = {"SKILL.md": digest, "@label!.md": digest}
        self.write(self.store / ".experience-manifest.json", json.dumps(manifest))
        self.assertEqual(self.run_sync(self.profile_b, self.state_b)[0], 0)
        self.assertFalse((self.profile_b / "skills/remote/SKILL.md").exists())

    def test_skill_conflict_keeps_store_canonical_and_new_pc_gets_canonical(self):
        import hashlib

        self.profile_with_skills_manifest(self.profile_a, "project-start", "standard")
        (self.profile_b / "skills").mkdir()
        (self.profile_b / "skills/.bundled_manifest").write_text("", encoding="utf-8")
        (self.profile_a / "skills/Категория/Демо").mkdir(parents=True)
        (self.profile_a / "skills/Категория/Демо/references").mkdir()
        self.write(self.profile_a / "skills/Категория/Демо/SKILL.md", "# Base skill\n")
        self.write(self.profile_a / "skills/Категория/Демо/references/old.md", "old resource\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["ok"]), (0, True))
        # A foreign but valid private-manifest entry must survive every merge.
        self.write(self.store / "skills/foreign-skill/SKILL.md", "# Foreign preserved\n")
        manifest_path = self.store / ".experience-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["skills"]["foreign-skill"] = {"files": {"SKILL.md": hashlib.sha256((self.store / "skills/foreign-skill/SKILL.md").read_bytes()).hexdigest()}}
        manifest_path.write_text(json.dumps(manifest, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")

        # A publishes the canonical version and a new nested resource, deleting old.md.
        self.write(self.profile_a / "skills/Категория/Демо/SKILL.md", "# Canonical A\n")
        (self.profile_a / "skills/Категория/Демо/references/old.md").unlink()
        self.write(self.profile_a / "skills/Категория/Демо/references/new.md", "new resource from A\n")
        code, result = self.run_sync(self.profile_a, self.state_a)
        self.assertEqual((code, result["ok"]), (0, True))
        self.assertFalse((self.store / "skills/Категория/Демо/references/old.md").exists())

        # B makes an independent SKILL.md edit and adds a resource. Its version
        # remains local while the shared store keeps A's canonical bytes.
        self.write(self.profile_b / "skills/Категория/Демо/SKILL.md", "# Conflicting B\n")
        self.write(self.profile_b / "skills/Категория/Демо/references/from-b.md", "resource from B\n")
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual(code, 0)
        self.assertEqual(result["conflicts"], 1)
        canonical_skill = self.store / "skills/Категория/Демо/SKILL.md"
        self.assertEqual(canonical_skill.read_text(encoding="utf-8"), "# Canonical A\n")
        self.assertEqual((self.profile_b / "skills/Категория/Демо/SKILL.md").read_text(encoding="utf-8"), "# Conflicting B\n")
        manifest_after_conflict = manifest_path.read_bytes()
        stored_manifest = json.loads(manifest_after_conflict)
        self.assertEqual(stored_manifest["skills"]["foreign-skill"], manifest["skills"]["foreign-skill"])
        self.assertEqual(stored_manifest["skills"]["Категория/Демо"]["files"]["SKILL.md"], hashlib.sha256(canonical_skill.read_bytes()).hexdigest())
        self.assertNotIn("references/old.md", stored_manifest["skills"]["Категория/Демо"]["files"])

        # A retry reports the same single conflict and leaves the manifest byte-for-byte unchanged.
        code, result = self.run_sync(self.profile_b, self.state_b)
        self.assertEqual((code, result["conflicts"]), (0, 1))
        self.assertEqual(manifest_path.read_bytes(), manifest_after_conflict)

        # A third clean PC gets the canonical shared version and all current resources.
        self.profile_c.mkdir(); self.state_c.mkdir()
        (self.profile_c / "skills").mkdir()
        code, result = self.run_sync(self.profile_c, self.state_c)
        self.assertEqual((code, result["ok"], result["conflicts"]), (0, True, 0))
        third = self.profile_c / "skills/Категория/Демо"
        self.assertEqual((third / "SKILL.md").read_text(encoding="utf-8"), "# Canonical A\n")
        self.assertEqual((third / "references/new.md").read_text(encoding="utf-8"), "new resource from A\n")
        self.assertEqual((third / "references/from-b.md").read_text(encoding="utf-8"), "resource from B\n")


if __name__ == "__main__":
    unittest.main()
