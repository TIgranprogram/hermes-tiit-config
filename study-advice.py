"""Local, project-scoped study advice, separate from chats and portable experience."""
import argparse
import hashlib
import json
import re
import sqlite3
import stat
import sys
import unicodedata
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4


DB_NAME = ".tiit-study-advice.sqlite3"
FIELDS = ("goal", "value", "alternative", "next")
PROJECT_ID = re.compile(r"[0-9a-f]{12}")
CARD_ID = re.compile(r"[0-9a-f]{32}")
TOKEN = re.compile(r"[A-Za-z0-9_-]{16,128}")
PRIVATE = re.compile(
    r"(?i)(?:\b[A-Z]:[\\/]|\\\\|(?:^|[\s(`\"'])[/~](?=[\w.])|"
    r"\b(?:https?|ssh|file)://|\b[\w.+-]+@[\w.-]+\.[a-z]{2,}|"
    r"-----BEGIN |\b(?:sk-|gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AKIA)[A-Za-z0-9_-]{10,}|"
    r"\b(?:bearer\s+|(?:password|passwd|secret|token|api[_-]?key|парол\w*|токен\w*)\s*[:=]\s*)\S+|"
    r"Traceback \(most recent call last\)|(?:^|\s)(?:DEBUG|WARN(?:ING)?|ERROR|INFO)\s*[:\[])"
)
OPAQUE = re.compile(r"(?<!\w)[A-Za-z0-9_+/=-]{36,}(?!\w)")
SCHEMA = """
CREATE TABLE IF NOT EXISTS advice (
    project_id TEXT NOT NULL,
    receipt TEXT NOT NULL,
    id TEXT,
    created TEXT,
    goal TEXT,
    value TEXT,
    alternative TEXT,
    next TEXT,
    PRIMARY KEY (project_id, receipt),
    UNIQUE (project_id, id)
)
"""
SELECT_CARD = "SELECT id, created, goal, value, alternative, next FROM advice WHERE project_id = ?"


def _validate_project(project_id):
    if not isinstance(project_id, str) or not PROJECT_ID.fullmatch(project_id):
        raise ValueError("Некорректный идентификатор проекта.")


def _db_path(profile):
    profile = Path(profile)
    if not profile.is_absolute() or ".." in profile.parts or not profile.is_dir():
        raise ValueError("Профиль недоступен.")
    path = profile / DB_NAME
    sidecars = [path.with_name(path.name + suffix) for suffix in ("-journal", "-shm", "-wal")]
    for candidate in (path, *sidecars, profile, *profile.parents):
        try:
            info = candidate.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            raise ValueError("Недопустимое расположение локальной ленты.")
        if candidate in (path, *sidecars) and not stat.S_ISREG(info.st_mode):
            raise ValueError("Недопустимое расположение локальной ленты.")
    return path


def _connect(path, mode):
    connection = sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True, timeout=5)
    connection.row_factory = sqlite3.Row
    return connection


def _validate_advice(data, token):
    if not isinstance(data, dict) or set(data) != set(FIELDS):
        raise ValueError("Карточка должна содержать четыре поля совета.")
    clean = []
    for key in FIELDS:
        value = data[key]
        if (
            not isinstance(value, str) or not value.strip() or len(value) > 480 or token in value
            or any(unicodedata.category(char).startswith("C") for char in value)
            or PRIVATE.search(value) or OPAQUE.search(value)
        ):
            raise ValueError("Поля совета должны быть короткими, без личных данных и журналов.")
        clean.append(value.strip())
    return clean


def save_advice(profile, project_id, token, data):
    """Save once for this study run, including when a previous card was deleted."""
    _validate_project(project_id)
    if not isinstance(token, str) or not TOKEN.fullmatch(token):
        raise ValueError("Некорректный идентификатор запуска.")
    values = _validate_advice(data, token)
    receipt = hashlib.sha256(f"tiit-study-advice:{project_id}:{token}".encode("ascii")).hexdigest()
    card_id = uuid4().hex
    created = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
    path = _db_path(profile)
    with closing(_connect(path, "rwc")) as db, db:
        db.execute(SCHEMA)
        db.execute(
            "INSERT INTO advice VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(project_id, receipt) DO NOTHING",
            (project_id, receipt, card_id, created, *values),
        )
        row = db.execute(f"{SELECT_CARD} AND receipt = ? AND id IS NOT NULL", (project_id, receipt)).fetchone()
        return dict(row) if row else None


def list_advice(profile, project_id):
    _validate_project(project_id)
    path = _db_path(profile)
    if not path.is_file():
        return []
    with closing(_connect(path, "ro")) as db:
        rows = db.execute(f"{SELECT_CARD} AND id IS NOT NULL ORDER BY created DESC, id DESC", (project_id,))
        return [dict(row) for row in rows]


def delete_advice(profile, project_id, card_id):
    _validate_project(project_id)
    if not isinstance(card_id, str) or (card_id != "all" and not CARD_ID.fullmatch(card_id)):
        raise ValueError("Некорректный идентификатор совета.")
    path = _db_path(profile)
    if not path.is_file():
        return 0
    with closing(_connect(path, "rw")) as db, db:
        db.execute("PRAGMA secure_delete=ON")
        clear = "UPDATE advice SET id=NULL, created=NULL, goal=NULL, value=NULL, alternative=NULL, next=NULL WHERE project_id = ?"
        if card_id == "all":
            return db.execute(f"{clear} AND id IS NOT NULL", (project_id,)).rowcount
        return db.execute(f"{clear} AND id = ?", (project_id, card_id)).rowcount


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--project-id", required=True)
    parser.add_argument("--delete")
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8")
    try:
        result = {"ok": True}
        if args.delete is not None:
            result["deleted"] = delete_advice(args.profile, args.project_id, args.delete)
        result["cards"] = list_advice(args.profile, args.project_id)
    except ValueError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 1
    except (OSError, sqlite3.Error):
        print(json.dumps({"ok": False, "error": "Не удалось открыть или изменить локальную ленту."}, ensure_ascii=False))
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
