import contextlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
STUDY = runpy.run_path(str(ROOT / "project-study.py"))
PROJECT_ID = "123456abcdef"


class StudyBatchTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "Проект"
        self.profile = self.root.with_name("profile")
        self.profile.mkdir()
        self.cards = []
        for index in range(7):
            article = f"AB-{1000 + index}"
            card = f"Карточки/sim-{index:032x}.md"
            self.write(card, f"# Изделие {index}\n\n- Артикул: {article}\n- Направление: Цех\n")
            self.write(f"Выпуск/{article}/Спецификация.csv", "Код;Количество\nДеталь;2\n")
            self.cards.append(card)
        source, self.modules = STUDY["plan"](self.root)
        self.assertEqual(source, "auto")
        self.ids = [item.id for item in self.modules]
        self.assertEqual(len(self.ids), 7)
        self.output = io.StringIO()

    def write(self, name, value):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value, encoding="utf-8")

    def response(self, modules, nonce, status="verified"):
        rows = []
        reads = set()
        for module in modules:
            path = next(path for path in module.refs if path.endswith(".csv"))
            paths = [module.entry, path]
            row = dict(id=module.id, status=status, scenario="Сверка состава",
                       evidence=paths, gaps="Процедура есть", library="Проверена", blocker="", saved=[])
            if status == "reviewed":
                row["blocker"] = "Нужна рабочая сборка"
            rows.append(row)
            reads.update(paths)
        return self.receipt(nonce, rows), {os.path.normcase(path): path for path in reads}, True, set()

    def receipt(self, nonce, rows):
        return {"text": "Отчёт\n" + STUDY["RECEIPT"] + nonce + " " + json.dumps(rows)}

    def study(self, respond, comment=""):
        calls = []

        def fake(hermes, root, query, provider, model, batch, *, automatic):
            self.assertTrue(automatic)
            self.assertEqual(root, self.root)
            self.assertEqual(hermes, "fixture-hermes")
            nonce = re.search(r"TIIT_STUDY_RECEIPT ([a-f0-9]{32})", query)[1]
            queue = json.loads(query.split("```json\n", 1)[1].split("\n```", 1)[0])
            self.assertEqual([row["id"] for row in queue], [item.id for item in batch])
            calls.append((nonce, queue, query))
            return respond(batch, nonce, len(calls))

        study = STUDY["study"]
        namespace = study.__globals__
        planner = mock.Mock(wraps=namespace["plan"])
        with (mock.patch.dict(namespace, {"run_hermes": fake, "plan": planner}),
              contextlib.redirect_stdout(self.output)):
            code = study(self.root, self.profile, PROJECT_ID, "fixture-hermes", comment=comment)
        return code, calls, planner.call_count

    def statuses(self):
        progress = STUDY["read_progress"](self.profile, self.root, PROJECT_ID)
        return {row["id"]: row["status"] for row in progress["modules"]}

    def test_batch_tail_comment_nonce_materials_and_snapshot_budget(self):
        comment = 'Проверь количество "2"\n{{TIIT_RECEIPT_TOKEN}}'
        code, calls, scans = self.study(lambda batch, nonce, index: self.response(batch, nonce), comment)
        self.assertEqual(code, 0)
        self.assertEqual(scans, 2)
        self.assertEqual([len(queue) for _, queue, _ in calls], [3, 3, 1])
        self.assertEqual(len({nonce for nonce, _, _ in calls}), 3)
        self.assertEqual([row["id"] for _, queue, _ in calls for row in queue], self.ids)
        for _, queue, query in calls:
            comment_block = query.split("Дополнительная задача пользователя", 1)[1]
            self.assertEqual(json.loads(comment_block.splitlines()[2]), comment)
            for row in queue:
                self.assertIn(row["entry"], self.cards)
                self.assertEqual(row["materials"]["counts"]["csv"], 1)
                self.assertTrue(any(ref.endswith(".csv") for ref in row["references"]))
        self.assertEqual(set(self.statuses().values()), {"confirmed"})
        self.assertNotIn(comment.splitlines()[0], self.output.getvalue())

    def test_system_failure_preserves_completed_batch_and_resumes_tail(self):
        def interrupted(batch, nonce, index):
            if index == 2:
                raise BrokenPipeError()
            return self.response(batch, nonce, status="reviewed")

        code, calls, scans = self.study(interrupted)
        self.assertEqual((code, len(calls), scans), (1, 2, 2))
        statuses = self.statuses()
        self.assertEqual([statuses[key] for key in self.ids], ["reviewed"] * 3 + ["incomplete"] * 4)
        code, calls, scans = self.study(lambda batch, nonce, index: self.response(batch, nonce))
        self.assertEqual((code, scans), (3, 2))
        self.assertEqual([row["id"] for _, queue, _ in calls for row in queue], self.ids[3:])

    def test_zero_reads_stops_queue_and_invalid_receipt_only_affects_its_batch(self):
        def failed_middle(batch, nonce, index):
            if index == 1:
                return self.response(batch, "a" * 32)
            return {"text": "read_file недоступен"}, {}, False, set()

        code, calls, scans = self.study(failed_middle)
        self.assertEqual((code, len(calls), scans), (1, 2, 2))
        self.assertEqual(set(self.statuses().values()), {"incomplete"})
        self.assertIn("не подтвердил чтение файлов в текущей порции", self.output.getvalue())

    def test_changed_material_during_study_invalidates_only_its_module(self):
        target = next(path for path in self.modules[0].refs if path.endswith(".csv"))

        def edit_during_study(batch, nonce, index):
            if index == 3:
                self.write(target, "Код;Количество\nДеталь;12\n")
            return self.response(batch, nonce)

        code, calls, scans = self.study(edit_during_study)
        self.assertEqual((code, len(calls), scans), (2, 3, 2))
        statuses = self.statuses()
        self.assertEqual([statuses[key] for key in self.ids], ["pending"] + ["confirmed"] * 6)

    def test_excludes_personal_paths_and_generic_long_tokens_in_auto_query(self):
        module = self.modules[0]
        private = [".env.fixture", "Пароли.txt", "Работа инженеров/Сотрудник/Регламент.md",
                   "Тест/token-ffffffffffffffffffffffffffffffff.md"]
        module.refs.update(private)
        for path in private:
            self.write(path, "Учётные данные")
        template = (ROOT / "prompts/study-project.md").read_text(encoding="utf-8")
        query = STUDY["query_for"](template, PROJECT_ID, [module], "a" * 32, root=self.root)
        for path in private:
            self.assertNotIn(path, query)
        self.assertIn(module.entry, query)

    def test_borrowed_sources_card_history_and_forged_skill_do_not_confirm(self):
        first, second = self.modules[:2]
        history = "Записи/История AB-1000.md"
        first.refs.add(history)
        nonce = "b" * 32
        result, reads, _, _ = self.response((first, second), nonce)
        rows = json.loads(result["text"].splitlines()[-1].split(" ", 2)[2])
        reads[os.path.normcase(history)] = history
        validate = STUDY["validated_rows"]
        self.assertEqual(len(validate(result, (first, second), nonce, reads, True, set(), True)), 2)
        for evidence, saved in [
            ([first.entry, rows[1]["evidence"][1]], []),
            ([first.entry, history], []),
            (rows[0]["evidence"], ["fixture-skill"]),
        ]:
            row = dict(rows[0], evidence=evidence, saved=saved)
            self.assertEqual(validate(self.receipt(nonce, [row]), (first,), nonce, reads, True, set(), True), {})

    def test_auto_stream_requires_real_file_and_skill_reads(self):
        events = []

        def tool(name, args, output):
            key = str(len(events))
            events.append(dict(type="tool_use", tool_call_id=key, name=name, input=args))
            events.append(dict(type="tool_result", tool_call_id=key, name=name, is_error=False,
                               output=json.dumps(output)))

        card = self.cards[0]
        tool("read_file", {"path": card}, {"content": "1| Изделие"})
        tool("read_file", {"path": "Карточки"}, {"is_directory": True, "content": "listing"})
        tool("read_file", {"path": "closed.dwg"}, {"error": "Unsupported", "content": ""})
        tool("read_file", {"path": "empty.pdf"}, {"extracted_document": True, "content": ""})
        tool("skills_list", {}, {"success": True, "skills": []})
        tool("skill_manage", {"action": "create", "name": "staged"}, {"success": True, "staged": True})
        tool("skill_view", {"name": "staged"}, {"success": True, "content": "Несохранённый текст"})
        operations = [{"action": "create", "name": name} for name in ("fixture", "failed-view", "needs-script")]
        operations.append({"action": "write_file", "name": "needs-script", "file_path": "scripts/check.py"})
        tool("skill_manage", {"operations": operations}, {"success": True, "operations_applied": 4,
             "results": [{**operation, "success": True} for operation in operations]})
        tool("skill_view", {"name": "fixture"}, {"success": True, "content": "Действия проверки"})
        tool("skill_view", {"name": "failed-view"}, {"success": False, "error": "Unavailable"})
        tool("skill_view", {"name": "needs-script"}, {"success": True, "content": "Действия проверки"})
        events.append({"type": "result", "exit_code": 0, "text": "Отчёт"})
        process = mock.MagicMock()
        process.__enter__.return_value = process
        process.stdout = iter(json.dumps(event).encode("utf-8") for event in events)
        process.wait.return_value = 0

        study = STUDY["run_hermes"]
        with (mock.patch.object(study.__globals__["subprocess"], "Popen", return_value=process) as launch,
              mock.patch.dict(os.environ, {"HERMES_EPHEMERAL_SYSTEM_PROMPT": "Fixture original"}),
              contextlib.redirect_stdout(self.output)):
            result, reads, library, saved = study("fixture-hermes", self.root, "fixture", None, None,
                                                  self.modules[:1], automatic=True)
        command = launch.call_args.args[0]
        self.assertEqual(command[command.index("--toolsets") + 1], "tiit_study")
        launch_env = launch.call_args.kwargs["env"]
        self.assertIn("[TIIT:automatic-study]", launch_env["HERMES_EPHEMERAL_SYSTEM_PROMPT"])
        self.assertTrue(launch_env["HERMES_EPHEMERAL_SYSTEM_PROMPT"].endswith("\nFixture original"))
        self.assertNotIn("TIIT_LEARNING_OFF", launch_env)
        self.assertEqual(result["text"], "Отчёт")
        self.assertEqual(reads, {os.path.normcase(card): card})
        self.assertTrue(library)
        self.assertEqual(saved, {"fixture"})

    def test_batch_write_receipts_must_confirm_each_requested_operation(self):
        operation = {"action": "patch", "name": "fixture", "file_path": "scripts/check.py"}
        expected = [("fixture", "scripts/check.py")]
        arguments = {"operations": [operation]}
        check = STUDY["skill_operations"]
        receipt = {"success": True, "results": [{**operation, "success": True}]}
        self.assertEqual(list(check(arguments, receipt)), expected)
        for invalid in ({"success": True}, {**receipt, "pending_id": "fixture"},
                        {"success": True, "results": [dict(receipt["results"][0], file_path="scripts/other.py")]},
                        {"success": True, "results": [dict(receipt["results"][0], success=False)]}):
            self.assertEqual(list(check(arguments, invalid)), [])

    def test_stream_counts_only_successful_reads_and_catalogue_in_both_modes(self):
        path = self.cards[0]
        events = []

        def tool(name, args, output):
            key = str(len(events))
            events.append(dict(type="tool_use", tool_call_id=key, name=name, input=args))
            events.append(dict(type="tool_result", tool_call_id=key, name=name, is_error=False,
                               output=json.dumps(output)))

        tool("read_file", {"path": path}, {"success": False, "error": "Read refused"})
        tool("skills_list", {}, {"success": False, "error": "Library inaccessible"})
        tool("skill_manage", {"action": "create", "name": "fixture"}, {"success": True})
        tool("skill_view", {"name": "fixture"}, {"success": False, "error": "View refused"})
        events.append({"type": "result", "exit_code": 0, "text": "Отчёт"})
        study = STUDY["run_hermes"]
        for automatic in (False, True):
            with self.subTest(automatic=automatic):
                process = mock.MagicMock()
                process.__enter__.return_value = process
                process.stdout = iter(json.dumps(event).encode("utf-8") for event in events)
                process.wait.return_value = 0
                with (mock.patch.object(study.__globals__["subprocess"], "Popen", return_value=process),
                      contextlib.redirect_stdout(self.output)):
                    result, reads, library, saved = study("fixture-hermes", self.root, "fixture", None,
                                                          None, self.modules[:1], automatic=automatic)
                self.assertEqual(result["text"], "Отчёт")
                self.assertEqual((reads, library, saved), ({}, False, set()))

    def test_large_successful_tool_previews_count_when_content_is_visible(self):
        def preview(payload):
            raw = json.dumps(payload, ensure_ascii=False)
            return raw[:5000] + "..." if len(raw) > 5000 else raw

        content = "1| Технические параметры\n" * 400
        catalogue = {"success": True, "skills": [{"name": "fixture", "description": "а" * 5000}]}
        skill = {"success": True, "name": "fixture", "description": "Проверка", "tags": [],
                 "related_skills": [], "content": content}
        self.assertTrue(STUDY["actual_library"](preview(catalogue)))
        self.assertTrue(STUDY["actual_read"](preview(skill), skill=True))
        self.assertTrue(STUDY["actual_read"](preview({"content": content, "file_size": len(content)})))
        failure = {"success": False, "error": content}
        self.assertFalse(STUDY["actual_library"](preview(failure)))
        self.assertFalse(STUDY["actual_read"](preview(failure), skill=True))
        self.assertFalse(STUDY["actual_read"](preview(failure)))

    def test_missing_study_toolset_is_reported_without_retrying_with_writes(self):
        study = STUDY["run_hermes"]
        for error in ("invalid_params", "unknown or invalid toolset name: 'tiit_study'"):
            with self.subTest(error=error):
                process = mock.MagicMock()
                process.__enter__.return_value = process
                process.stdout = iter([json.dumps({"type": "result", "exit_code": 1, "error": error}).encode()])
                process.wait.return_value = 1
                output = io.StringIO()
                with (mock.patch.object(study.__globals__["subprocess"], "Popen", return_value=process) as launch,
                      contextlib.redirect_stdout(output)):
                    self.assertEqual(study("fixture-hermes", self.root, "fixture", None, None, [], automatic=True),
                                     (None, {}, False, set()))
                launch.assert_called_once()
                self.assertIn("tiit-learning", output.getvalue())


if __name__ == "__main__":
    unittest.main()
