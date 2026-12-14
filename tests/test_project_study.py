import contextlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


STUDY = runpy.run_path(str(Path(__file__).resolve().parents[1] / "project-study.py"))
PROJECT_ID = "123456abcdef"
MAP = """| Модуль | Назначение |
| --- | --- |
| [Первый](alpha.md) | Проверка первого модуля |
| [Второй](../beta.md) | Проверка второго модуля |
"""


class ProjectStudyTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve() / "project с пробелами [fixture]"
        self.profile = self.root.with_name("profile")
        self.root.mkdir()
        self.profile.mkdir()
        self.write("docs/modules/README.md", MAP)
        self.write("docs/modules/alpha.md", "Сценарий изучения")
        self.write("docs/beta.md", "Сценарий изучения")
        self.write("src/alpha/scenario.py", "FIRST = 1")
        self.write("src/beta/scenario.py", "SECOND = 2")
        self.output = io.StringIO()

    def write(self, name, value):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value, encoding="utf-8")

    def progress(self):
        view = STUDY["read_progress"](self.profile, self.root, PROJECT_ID)
        return {row["id"]: row["status"] for row in view["modules"]}

    def run_study(self, hermes, *, force=False, comment=""):
        function = STUDY["study"]
        with mock.patch.dict(function.__globals__, {"run_hermes": hermes}), contextlib.redirect_stdout(self.output):
            return function(self.root, self.profile, PROJECT_ID, "fixture-hermes", force=force, comment=comment)

    def invoke(self, builder):
        def run(hermes, root, query, provider, model, modules):
            self.assertEqual(hermes, "fixture-hermes")
            self.assertEqual(root, self.root)
            nonce = re.search(r"TIIT_STUDY_RECEIPT ([a-f0-9]{32})", query)[1]
            return builder(modules, nonce)
        return mock.Mock(side_effect=run)

    def row(self, module, **changes):
        path = f"src/{module.id}/scenario.py"
        return {"id": module.id, "status": "verified", "scenario": "Checked fixture scenario",
                "evidence": [path], "gaps": "No missing fixture operation",
                "library": "Compared fixture procedures", "blocker": "", "saved": [], **changes}

    def response(self, modules, nonce, rows, *, read_paths=(), library=True, advice=None):
        text = "Synthetic report\n"
        if advice is not None:
            text += "TIIT_ADVICE " + nonce + " " + json.dumps(advice) + "\n"
        text += STUDY["RECEIPT"] + nonce + " " + json.dumps(rows)
        paths = {item.entry for item in modules if item.entry} | set(read_paths)
        return {"text": text}, {os.path.normcase(path): path for path in paths}, library, set()

    def verified(self, modules, nonce):
        rows = [self.row(item) for item in modules]
        return self.response(modules, nonce, rows, read_paths=[row["evidence"][0] for row in rows])

    def test_real_markdown_rows_links_and_dependency_tracking(self):
        self.write("docs/modules/README.md", MAP + "| Без ссылки | Третья область |\n"
                   "| [Внешнее](../../../outside.md) | Четвёртая область |\n")
        self.write("docs/modules/alpha.md", "Depends on [beta](../beta.md#checks) and \x60src/beta/custom.py\x60.")
        self.write("src/beta/custom.py", "CUSTOM = True")
        source, before = STUDY["plan"](self.root)
        self.assertEqual(source, "map")
        self.assertEqual([item.title for item in before], ["Первый", "Второй", "Без ссылки", "Внешнее"])
        self.assertEqual([item.entry for item in before], ["docs/modules/alpha.md", "docs/beta.md", None, None])
        self.assertIn("src/beta/custom.py", before[0].refs)
        self.assertNotIn("outside.md", before[3].refs)
        self.write("src/beta/scenario.py", "SECOND = 3")
        after = STUDY["plan"](self.root)[1]
        self.assertNotEqual(before[0].fingerprint, after[0].fingerprint)
        self.assertNotEqual(before[1].fingerprint, after[1].fingerprint)
        self.assertEqual(before[2].fingerprint, after[2].fingerprint)
        self.assertTrue(all(value == "pending" for value in self.progress().values()))
        self.assertEqual(list(self.profile.iterdir()), [])

    def test_dirty_and_untracked_project_files_and_ignored_runtime(self):
        env = STUDY["git_environment"]()
        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True, env=env)
        self.write(".gitignore", "artifacts/\n")
        subprocess.run(["git", "add", "."], cwd=self.root, check=True, stdout=subprocess.DEVNULL, env=env)
        def fingerprints():
            return {item.id: item.fingerprint for item in STUDY["plan"](self.root)[1]}
        initial = fingerprints()
        self.write("artifacts/original", "ignored")
        self.write(".hermes/skills/personal/SKILL.md", "ignored")
        self.assertEqual(initial, fingerprints())
        with mock.patch.dict(os.environ, {"GIT_CONFIG_COUNT": "1", "GIT_DIR": str(self.profile)}):
            self.assertEqual(initial, fingerprints())
        self.write("src/alpha/scenario.py", "FIRST = 4")
        modified = fingerprints()
        self.assertNotEqual(initial["alpha"], modified["alpha"])
        self.assertEqual(initial["beta"], modified["beta"])
        self.write("src/beta/new-file.py", "NEW = True")
        modified_again = fingerprints()
        self.assertNotEqual(modified["beta"], modified_again["beta"])
        self.assertEqual(modified["alpha"], modified_again["alpha"])

    def test_auto_plan_assigns_card_models_and_sections_without_duplicates(self):
        (self.root / "docs/modules/README.md").unlink()
        token = "sim-" + "0123456789abcdef" * 2
        first = "Карточки/X9001.md"
        second = f"Карточки/{token}.md"
        model = "Обмен моделями/X9001/A0292.iam"
        release = "Выпуск/ВК-0101/Паспорт.pdf"
        drawing = "Отдел проектирования/Инженерная база/ВК-0102 Пример/Чертёж.idw"
        clamp = "Отдел проектирования/Инженерная база/ВК-0101-4 Хомут/Чертёж.idw"
        registry = "Отдел проектирования/Проектирование по реестру/Изделия/77_Пример/ТЗ.md"
        personal = "Работа инженеров/Вымышленный сотрудник/Заметки.md"
        for path in (model, release, drawing, clamp, registry, personal, "Инструкция.md",
                     "Реестр.xlsx", "Лаунчер/X9001.json", ".env", "Пароли.txt"):
            self.write(path, "fixture")
        self.write(first, "# Первое изделие\n- Направление: Улица\n- Артикул: ВК-0101\n- Идентификатор карточки: X9001")
        self.write(second, "# Второе изделие\n- **Направление:** Зал\n- Артикул: ВК-0102\n- Идентификатор карточки: A0292")
        original_open = Path.open

        def guarded_open(path, *args, **kwargs):
            self.assertNotIn(path.suffix, {".pdf", ".iam", ".idw", ".xlsx", ".json"})
            self.assertNotEqual(path, self.root / personal)
            return original_open(path, *args, **kwargs)

        with mock.patch.object(Path, "open", guarded_open):
            source, modules = STUDY["plan"](self.root)
        self.assertEqual(source, "auto")
        products = {item.entry: item for item in modules if item.id.startswith("product-")}
        self.assertEqual(set(products), {first, second})
        self.assertEqual(products[first].refs, {first, model, release})
        self.assertEqual(products[second].refs, {second, drawing})
        sections = {item.title: item for item in modules if item.id.startswith("section-")}
        self.assertEqual(sections["Отдел проектирования / Инженерная база"].refs, {clamp})
        self.assertEqual(sections["Отдел проектирования / Проектирование по реестру"].refs, {registry})
        self.assertEqual(sections["Документы в корне"].refs, {"Инструкция.md", "Реестр.xlsx"})
        self.assertIsNone(sections["Работа инженеров"].entry)
        self.assertEqual(sections["Лаунчер"].refs, {"Лаунчер/X9001.json"})
        all_refs = [ref for item in modules for ref in item.refs]
        self.assertEqual(len(all_refs), len(set(all_refs)))
        self.write(model, "larger fixture")
        before = {item.id: item.fingerprint for item in modules}
        after = {item.id: item.fingerprint for item in STUDY["plan"](self.root)[1]}
        self.assertEqual(before.keys(), after.keys())
        self.assertEqual([key for key, value in before.items() if after[key] != value], [products[first].id])

    def test_auto_plan_without_cards_groups_article_folders_and_ignores_junctions(self):
        (self.root / "docs/modules/README.md").unlink()
        self.write("Изделия/ВК-0201 Пример/Описание.md", "fixture")
        self.write("Выпуск/ВК-0201/Чертёж.dwg", "fixture")
        self.write("Изделия/Тренажёр/Сборка.iam", "fixture")
        self.write("Изделия/Тренажёр/Ведомость.xlsx", "fixture")
        target = self.root.with_name("outside")
        target.mkdir()
        (target / "Внешний.md").write_text("fixture", encoding="utf-8")
        link = self.root / "Выпуск" / "ВК-0201" / "external"
        if os.name == "nt":
            subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", str(link), str(target)],
                           check=True, stdout=subprocess.DEVNULL)
        else:
            link.symlink_to(target, target_is_directory=True)
        source, modules = STUDY["plan"](self.root)
        self.assertEqual(source, "auto")
        products = [item.refs for item in modules if item.id.startswith("product-")]
        self.assertCountEqual([{"Изделия/ВК-0201 Пример/Описание.md", "Выпуск/ВК-0201/Чертёж.dwg"},
                               {"Изделия/Тренажёр/Сборка.iam", "Изделия/Тренажёр/Ведомость.xlsx"}],
                              products)

    def test_one_shot_without_receipt_and_process_failure_leave_queue(self):
        empty = self.invoke(lambda modules, nonce: ({"text": "Done"}, {}, False, set()))
        self.assertEqual(self.run_study(empty), 2)
        self.assertEqual(self.progress(), {"alpha": "incomplete", "beta": "incomplete"})
        failed = self.invoke(lambda modules, nonce: (None, {}, False, set()))
        self.assertEqual(self.run_study(failed), 1)
        self.assertEqual(self.progress(), {"alpha": "incomplete", "beta": "incomplete"})
        succeeds = self.invoke(self.verified)
        self.assertEqual(self.run_study(succeeds), 0)
        succeeds.assert_called_once()
        self.assertEqual(self.progress(), {"alpha": "confirmed", "beta": "confirmed"})
        unused = mock.Mock()
        self.assertEqual(self.run_study(unused), 0)
        unused.assert_not_called()
        self.assertEqual(self.run_study(self.invoke(self.verified), force=True), 0)

    def test_comment_requeues_completed_modules_and_is_a_separate_prompt_block(self):
        comment = 'Первая строка "с кавычками" & < >\r\nВторая строка $env:FIXTURE {{TIIT_RECEIPT_TOKEN}}'
        self.assertEqual(self.run_study(self.invoke(self.verified)), 0)
        again = self.invoke(self.verified)
        self.assertEqual(self.run_study(again, comment=comment), 0)
        query = again.call_args.args[2]
        self.assertEqual(json.loads(query.split("Дополнительная задача пользователя", 1)[1].splitlines()[2]),
                         comment)
        self.assertEqual(self.progress(), {"alpha": "confirmed", "beta": "confirmed"})
        self.assertNotIn(comment.splitlines()[0], self.output.getvalue())

    def test_main_consumes_comment_once_and_limits_it(self):
        main = STUDY["main"]
        argv = ["project-study.py", "--profile", str(self.profile), "--project-directory", str(self.root),
                "--project-id", PROJECT_ID, "--hermes", "fixture-hermes"]
        comment = "Щ" * 4000 + "truncated"
        with (mock.patch.object(sys, "argv", argv),
              mock.patch.dict(os.environ, {"TIIT_STUDY_COMMENT": comment}),
              mock.patch.dict(main.__globals__, {"study": mock.Mock(return_value=0)}) as scope):
            self.assertEqual(main(), 0)
            self.assertEqual(scope["study"].call_args.args[-1], "Щ" * 4000)
            self.assertNotIn("TIIT_STUDY_COMMENT", os.environ)
            self.assertEqual(main(), 0)
            self.assertEqual(scope["study"].call_args.args[-1], "")
            os.environ["TIIT_STUDY_COMMENT"] = " \r\n "
            self.assertEqual(main(), 0)
            self.assertEqual(scope["study"].call_args.args[-1], "")

    def test_hermes_receives_utf8_on_stdin_and_no_comment_environment_or_argument(self):
        query = 'Дополнительная задача\n"кавычки" & < > $env:FIXTURE'
        process = mock.MagicMock()
        process.__enter__.return_value = process
        process.stdin = mock.MagicMock()
        process.stdin.__enter__.return_value = process.stdin
        process.stdout = iter([b'{"type":"result","exit_code":0,"text":"fixture"}\n'])
        process.wait.return_value = 0
        with (mock.patch.dict(os.environ, {"TIIT_STUDY_COMMENT": query}),
              mock.patch.object(subprocess, "Popen", return_value=process) as launch):
            result, reads, library, saved = STUDY["run_hermes"]("fixture-hermes", self.root, query, None, None, [])
        command = launch.call_args.args[0]
        self.assertNotIn(query, command)
        self.assertEqual(command[command.index("--query-file") + 1], "-")
        self.assertNotIn("TIIT_STUDY_COMMENT", launch.call_args.kwargs["env"])
        self.assertEqual(launch.call_args.kwargs["cwd"], self.root)
        process.stdin.write.assert_called_once_with(query.encode("utf-8"))
        self.assertEqual(result["text"], "fixture")
        self.assertEqual((reads, library, saved), ({}, False, set()))

    def test_unavailable_read_tool_never_confirms_a_module(self):
        def replies_without_reads(modules, nonce):
            text = STUDY["RECEIPT"] + nonce + " " + json.dumps([self.row(item) for item in modules])
            return {"text": text}, {}, True, set()
        self.assertEqual(self.run_study(self.invoke(replies_without_reads)), 2)
        self.assertEqual(self.progress(), {"alpha": "incomplete", "beta": "incomplete"})
        self.assertIn("Проверьте доступ к папке", self.output.getvalue())

    @unittest.skipUnless(os.name == "nt", "Windows UNC path semantics")
    def test_unc_working_directory_and_absolute_read_evidence(self):
        root = Path(r"\\fixture-host\fixture-share\проект [A]")
        source = root / "README.md"
        outside = (
            root.parent / "other" / "README.md",
            Path(r"\\fixture-host\other-share\проект [A]\README.md"),
            Path(r"\\other-host\fixture-share\проект [A]\README.md"),
            Path(r"\\?\UNC\fixture-host\fixture-share\проект [A]\README.md"),
            Path(r"\\.\fixture-host\fixture-share\проект [A]\README.md"),
        )
        events = []
        for index, file in enumerate((source, *outside)):
            events.append(dict(type="tool_use", name="read_file", tool_call_id=str(index), input={"path": str(file)}))
            events.append(dict(type="tool_result", name="read_file", tool_call_id=str(index), is_error=False,
                               output=json.dumps({"content": "Synthetic read result"})))
        events.append({"type": "result", "exit_code": 0, "text": "fixture"})
        process = mock.MagicMock()
        process.__enter__.return_value = process
        process.stdout = iter(json.dumps(event).encode("utf-8") for event in events)
        process.wait.return_value = 0

        def stat_fixture(path):
            self.assertEqual(path, source, "Evidence verification touched a path outside the selected project")
            return mock.Mock(st_mode=stat.S_IFREG, st_file_attributes=0)

        with (mock.patch.object(type(root), "lstat", autospec=True, side_effect=stat_fixture) as check,
              mock.patch.object(subprocess, "Popen", return_value=process) as launch):
            self.assertIsNone(STUDY["project_path"](root, str(source)), "UNC links cannot be project inventory")
            check.assert_not_called()
            result, reads, _, _ = STUDY["run_hermes"]("fixture-hermes.exe", root, "fixture", None, None, [])
        self.assertEqual(launch.call_args.kwargs["cwd"], root)
        command = launch.call_args.args[0]
        self.assertEqual(command[command.index("--in") + 1], ".")
        self.assertEqual(reads, {os.path.normcase("README.md"): "README.md"})
        self.assertEqual(result["text"], "fixture")

    def test_partial_completion_rebases_previously_confirmed_module(self):
        self.write("src/misc/only-used-by-alpha.py", "ALPHA = True")
        path = "src/misc/only-used-by-alpha.py"

        def first_pass(modules, nonce):
            alpha, beta = modules
            blocked = self.row(alpha, status="blocked", evidence=[], blocker="Fixture unavailable")
            reviewed = self.row(beta, status="reviewed", evidence=[beta.entry, "src/beta/scenario.py"],
                                blocker="Live service unavailable")
            return self.response(modules, nonce, [blocked, reviewed], read_paths=["src/beta/scenario.py"])

        self.assertEqual(self.run_study(self.invoke(first_pass)), 2)
        self.assertEqual(self.progress(), {"alpha": "blocked", "beta": "reviewed"})

        def finish_alpha(modules, nonce):
            self.assertEqual([item.id for item in modules], ["alpha"])
            rows = [self.row(modules[0], evidence=[path])]
            return self.response(modules, nonce, rows, read_paths=[path])

        self.assertEqual(self.run_study(self.invoke(finish_alpha)), 3)
        self.assertEqual(self.progress(), {"alpha": "confirmed", "beta": "reviewed"})
        unused = mock.Mock()
        self.assertEqual(self.run_study(unused), 3)
        unused.assert_not_called()
        self.write(path, "ALPHA = False")
        self.assertEqual(self.progress(), {"alpha": "pending", "beta": "reviewed"})
        self.assertEqual(self.run_study(self.invoke(finish_alpha)), 3)

    def test_wrong_token_echo_duplicate_and_missing_reads_cannot_confirm(self):
        _, modules = STUDY["plan"](self.root)
        alpha, beta = modules
        nonce = "a" * 32
        decode = STUDY["validated_rows"]
        good, paths, _, _ = self.verified(modules, nonce)
        self.assertEqual(set(decode(good, modules, nonce, paths, True, set())), {"alpha", "beta"})
        self.assertEqual(decode(good, modules, "b" * 32, paths, True, set()), {})
        self.assertEqual(decode(good, modules, nonce, paths, False, set()), {})
        self.assertEqual(decode(good, modules, nonce, {}, True, set()), {})
        bad, _, _, _ = self.response(modules, nonce, [self.row(alpha), self.row(alpha), self.row(beta, saved=["fixture"])])
        self.assertEqual(decode(bad, modules, nonce, paths, True, set()), {})
        echoed = {"text": good["text"] + "\nAdditional unrelated text"}
        self.assertEqual(decode(echoed, modules, nonce, paths, True, set()), {})

    def test_fallback_and_private_advice_parser(self):
        (self.root / "docs/modules/README.md").unlink()
        source, modules = STUDY["plan"](self.root)
        self.assertEqual(source, "fallback")
        self.assertEqual([item.id for item in modules], ["project-overview"])
        nonce = "a" * 32
        item = modules[0]
        row = self.row(item, evidence=["src/alpha/scenario.py"])
        data = {"goal": "Цель", "value": "Факт", "alternative": "Вариант", "next": "Проверка"}
        response, _, _, _ = self.response(modules, nonce, [row], advice=data)
        store = STUDY["store_advice"]
        writer = mock.Mock()
        with mock.patch.object(runpy, "run_path", return_value={"save_advice": writer}):
            store(self.profile, PROJECT_ID, nonce, response, {})
            writer.assert_not_called()
            store(self.profile, PROJECT_ID, nonce, response, {item.id: ("reviewed", row)})
            writer.assert_called_once_with(self.profile, PROJECT_ID, nonce, data)


if __name__ == "__main__":
    unittest.main()
