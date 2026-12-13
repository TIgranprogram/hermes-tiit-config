"""Exercise the advice store in an isolated profile with synthetic data."""
import json
import runpy
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "study-advice.py"
API = runpy.run_path(str(SCRIPT))
PROJECT = "0123456789ab"
OTHER = "fedcba987654"
RUN = "a123456789abcdef0123456789bdcaef"
NEXT_RUN = "a123456789abcdef0123456789bdcaee"
CARD = {
    "goal": "Продолжить разбор материалов",
    "value": "Сохраняет подтверждённые результаты",
    "alternative": "Проверять вручную дольше, но проще настроить",
    "next": "Сверить результат после восстановления",
}


class AdviceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="tiit-advice-")
        self.addCleanup(temp.cleanup)
        self.profile = Path(temp.name)
        self.db = self.profile / API["DB_NAME"]

    def test_replay_and_deletion_are_isolated_by_project(self):
        save, cards, delete = (API[key] for key in ("save_advice", "list_advice", "delete_advice"))
        self.assertEqual(cards(self.profile, PROJECT), [])
        self.assertEqual(delete(self.profile, PROJECT, "all"), 0)
        self.assertFalse(self.db.exists())
        first = save(self.profile, PROJECT, RUN, CARD)
        self.assertRegex(first["id"], r"^[0-9a-f]{32}$")
        self.assertIsNotNone(datetime.fromisoformat(first["created"]).utcoffset())
        self.assertEqual(save(self.profile, PROJECT, RUN, dict(CARD, goal="Изменённая цель")), first)
        second = save(self.profile, PROJECT, NEXT_RUN, CARD)
        other = save(self.profile, OTHER, RUN, CARD)
        self.assertEqual(cards(self.profile, PROJECT), [second, first])
        self.assertEqual(delete(self.profile, PROJECT, other["id"]), 0)
        self.assertEqual(delete(self.profile, PROJECT, first["id"]), 1)
        self.assertIsNone(save(self.profile, PROJECT, RUN, CARD))
        self.assertEqual(delete(self.profile, PROJECT, "all"), 1)
        self.assertIsNone(save(self.profile, PROJECT, NEXT_RUN, CARD))
        self.assertEqual(cards(self.profile, PROJECT), [])
        self.assertEqual(cards(self.profile, OTHER), [other])
        self.assertNotIn(RUN.encode(), self.db.read_bytes())
        self.assertNotIn(NEXT_RUN.encode(), self.db.read_bytes())

    def test_invalid_input_does_not_open_or_write_the_store(self):
        save = API["save_advice"]
        bad_data = (
            {}, dict(CARD, log="extra"), dict(CARD, goal=False), dict(CARD, goal=RUN),
            dict(CARD, goal=r"Открыть D:\private\document.txt"), dict(CARD, goal="token: fixture-secret"),
            dict(CARD, goal="WARN: raw log"), dict(CARD, goal="Черновик\nжурнала"), dict(CARD, goal="я" * 481),
        )
        for data in bad_data:
            with self.subTest(data=data), self.assertRaises(ValueError):
                save(self.profile, PROJECT, RUN, data)
        for project, token in (("../../other", RUN), (PROJECT, "token with spaces")):
            with self.assertRaises(ValueError):
                save(self.profile, project, token, CARD)
        self.assertFalse(self.db.exists())

    def test_concurrent_save_has_one_winner_per_study(self):
        def attempt(i):
            return API["save_advice"](self.profile, PROJECT, RUN, dict(CARD, goal=f"Вариант {i}"))

        with ThreadPoolExecutor(max_workers=6) as workers:
            results = list(workers.map(attempt, range(6)))
        self.assertTrue(all(card == results[0] for card in results))
        self.assertEqual(API["list_advice"](self.profile, PROJECT), results[:1])

    def test_cli_reads_and_deletes_advice_without_touching_chats_or_skills(self):
        chat = self.profile / "state.db"
        chat.write_bytes(b"synthetic chat")
        skill = self.profile / "skills" / "example" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_bytes(b"synthetic skill")
        card = API["save_advice"](self.profile, PROJECT, RUN, CARD)
        base = [sys.executable, "-I", "-B", str(SCRIPT), "--profile", str(self.profile), "--project-id", PROJECT]
        read = subprocess.run(base, capture_output=True, check=True, timeout=10)
        self.assertEqual(json.loads(read.stdout), {"ok": True, "cards": [card]})
        removed = subprocess.run([*base, "--delete", card["id"]], capture_output=True, check=True, timeout=10)
        self.assertEqual(json.loads(removed.stdout), {"ok": True, "cards": [], "deleted": 1})
        failed = subprocess.run([*base, "--delete", "bad-id"], capture_output=True, check=False, timeout=10)
        self.assertEqual(failed.returncode, 1)
        self.assertFalse(json.loads(failed.stdout)["ok"])
        self.assertEqual(chat.read_bytes(), b"synthetic chat")
        self.assertEqual(skill.read_bytes(), b"synthetic skill")


if __name__ == "__main__":
    unittest.main()
