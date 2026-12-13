"""Local, bounded evidence from the current turn. Never executes stored input."""
import hashlib
import json
import os
import re
import sqlite3
import stat
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path


DATABASE = ".tiit-check-history.sqlite3"
LIMIT = 512
LABELS = {
    "node": "синтаксис JavaScript",
    "python": "синтаксис Python",
    "pytest": "тесты pytest",
    "unittest": "тесты unittest",
    "js": "тесты JavaScript",
    "go": "тесты Go",
    "dotnet": "тесты .NET",
    "rust": "тесты Rust",
    "pester": "тесты PowerShell",
}
OUTCOMES = {"pass": "успешно", "fail": "ошибка", "unknown": "результат не подтверждён"}
TEST = re.compile(
    r"^(?:(?:uv run )?(?:(?:python(?:3(?:\.\d+)?)?|py)(?:\.exe)?(?: -[IB]+)* -m )?"
    r"(?:(?P<pytest>pytest)|(?P<unittest>unittest))|(?P<js>node --test|(?:npm|pnpm|yarn)(?: run)? test)"
    r"|(?P<go>go test)|(?P<dotnet>dotnet test)|(?P<rust>cargo test)|(?P<pester>Invoke-Pester))(?= |$)", re.I)
SYNTAX = re.compile(r'(?:(node(?:\.exe)? (?:--check|-c))|(?:python3?|py)(?:\.exe)?(?: -[IB]+)* -m py_compile) '
                    r'(["\x27]?)([^"\x27]+?)\2(?: && git status --short(?: --branch)?)?$', re.I)
SKIP = re.compile(r"(?i)(?:--(?:passWithNoTests|collect-only|co|list\w*|dry-run|help|version)\b|"
                  r"(?:^| )-(?-i:h|V)(?: |$)|\b(?:no tests (?:were |to )?(?:found|run|ran|collected)|"
                  r"(?:ran|collected) 0 (?:tests?|items?)))")
FAILED = re.compile(r"(?i)(?:\b[1-9]\d* (?:failed|errors?)\b|\b(?:failed|errors?|failures|fail)\s*[:= ]\s*[1-9]\d*\b|^FAIL(?:ED)?\b(?!\s*:\s*0\b)|^not ok\b|test result:\s*FAILED)", re.M)
PASSED = re.compile(r"(?im)(?:\b[1-9]\d* (?:passed|passing)\b|\b(?:passed|pass)\s*[:= ]\s*[1-9]\d*\b|^ok\s+\S+\s+\d+(?:\.\d+)?s\b)")
SAFE_NAME = re.compile(r"[\w./\\@ -]{1,240}")


def _hash(*values):
    return hashlib.sha256(json.dumps(values, ensure_ascii=True).encode("ascii")).hexdigest()


def _safe(path):
    if not path.is_absolute() or ".." in path.parts or str(path).startswith(("\\\\", "//")):
        return False
    for part in (*reversed(path.parents), path):
        try:
            item = part.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(item.st_mode) or getattr(item, "st_file_attributes", 0) & 0x400:
            return False
    return True


def _read(path, limit):
    if not _safe(path):
        return None
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > limit:
        return None
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    return data if len(data) <= limit else None


def _context(cwd, project_id):
    if not project_id or not _safe(cwd) or not cwd.is_dir():
        raise ValueError
    for root in (cwd, *cwd.parents):
        git = root / ".git"
        if not _safe(git):
            raise ValueError
        if not git.exists():
            continue
        if git.is_file():
            pointer = (_read(git, 4096) or b"").decode().strip()
            if not pointer.startswith("gitdir: "):
                raise ValueError
            folder = root / pointer[8:]
            if folder.parent.name != "worktrees" or folder.parent.parent.name != ".git":
                raise ValueError
            if Path((_read(folder / "gitdir", 4096) or b"").decode().strip()) != git:
                raise ValueError
            git = folder
        head = (_read(git / "HEAD", 1024) or b"").strip()
        if not head or not (head.startswith(b"ref: refs/heads/") or re.fullmatch(b"[a-f0-9]{40,64}", head)):
            raise ValueError
        return _hash(project_id, os.path.normcase(str(cwd)), head.hex())
    return _hash(project_id, os.path.normcase(str(cwd)), "folder")


def _database(profile, write):
    path = profile / DATABASE
    for suffix in ("", "-shm", "-wal", "-journal"):
        item = path.with_name(path.name + suffix)
        if not _safe(item) or item.exists() and (not item.is_file() or item.stat().st_nlink != 1):
            raise ValueError
    mode = "rwc" if write else "ro"
    return sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True, timeout=0.08)


def _fingerprint(path):
    try:
        data = _read(path, 2 * 1024 * 1024)
        if data is not None:
            return hashlib.sha256(data).hexdigest()
    except OSError:
        pass
    return ""


def _files(cwd, name):
    if not name or not SAFE_NAME.fullmatch(name):
        return "", ""
    relative = Path(name.replace("\\", "/"))
    if relative.anchor or ".." in relative.parts or not 1 <= len(relative.parts) <= 12:
        return "", ""
    target = cwd / relative
    if any(piece.startswith(".") for piece in relative.parts) or not _safe(target):
        return "", ""
    return "/".join(_hash(os.path.normcase(piece)) for piece in relative.parts), _fingerprint(target)


def _state(cwd, components, previous):
    # Match one directory at a time by hash. No paths or file contents in SQLite.
    if previous == "edited":
        return "после проверки была правка"
    if not previous or not components or len(components) > 780:
        return "состояние файлов не установлено"
    folder = cwd
    budget = 2048
    try:
        for key in components.split("/"):
            if not _safe(folder):
                raise ValueError
            with os.scandir(folder) as items:
                for item in items:
                    budget -= 1
                    if budget < 0:
                        raise ValueError
                    if _hash(os.path.normcase(item.name)) == key:
                        folder = folder / item.name
                        break
                else:
                    return "проверенный файл удалён или переименован"
        now = _fingerprint(folder)
        if now:
            return "проверенный файл изменился" if now != previous else "отпечаток файла совпал"
    except (OSError, ValueError):
        pass
    return "состояние файла неизвестно"


def classify(args, result):
    """Return (fixed category, verdict, optional target). Never log the target."""
    if not isinstance(args, dict) or not isinstance(result, dict):
        return None
    command = args.get("command")
    code = result.get("exit_code")
    if (type(code) is not int or not isinstance(command, str) or len(command) > 512
            or result.get("cwd_fallback") or result.get("environment_recreated")
            or result.get("status") or result.get("timed_out")
            or args.get("background") or re.search(r"[\r\n;|$<>^&]", re.sub(
                r" && git status --short(?: --branch)?$", "", command))):
        return None
    syntax = SYNTAX.fullmatch(command)
    failed = code != 0 or result.get("success") is False or result.get("error")
    if syntax:
        name = syntax[3]
        suffixes = (".js", ".mjs", ".cjs", ".ts", ".mts", ".cts") if syntax[1] else (".py",)
        if (not name.lower().endswith(suffixes) or not SAFE_NAME.fullmatch(name)
                or name.startswith(("-", "/", "\\")) or ".." in name.replace("\\", "/").split("/")
                or (" " in name and not syntax[2])):
            return None
        return "node" if syntax[1] else "python", "fail" if failed else "pass", name
    match = TEST.match(command)
    if (not match or not re.fullmatch(r"[\w./\\@ :=-]+", command) or SKIP.search(command)
            or re.search(r"(?:^|[ =])(?:[/\\]|[a-zA-Z]:)|(?:^|[ =/\\])\.\.(?:[/\\ ]|$)", command)):
        return None
    output = str(result.get("output", ""))[-8192:]
    if failed or FAILED.search(output):
        outcome = "fail"
    elif SKIP.search(output):
        outcome = "unknown"
    elif PASSED.search(output) or (re.search(r"\bRan [1-9]\d* tests?\b", output)
                                   and re.search(r"(?m)^OK\s*$", output)):
        outcome = "pass"
    else:
        outcome = "unknown"
    files = [token.split("::")[0] for token in command.split()[1:]
             if not token.startswith("-") and token.split("::")[0].lower().endswith(
                 (".py", ".js", ".ts", ".mjs", ".cjs", ".go", ".rs", ".ps1", ".csproj"))]
    return match.lastgroup, outcome, files[0] if len(files) == 1 else ""


def _obj(raw):
    try:
        value = json.loads(raw) if isinstance(raw, str) else raw
        return value if isinstance(value, dict) else {}
    except ValueError:
        return {}


def _skill_key(skill):
    return _hash(skill.name, skill.revision)


def _events(profile, cwd, project_id, applicable, history, session_id):
    skills = {skill.name: skill for skill in applicable if skill.project_id == project_id or skill.scope == "portable"}
    start = next((i for i in range(len(history)-1, max(-1, len(history)-257), -1)
                  if history[i].get("role") == "user"), None)
    if start is None or not skills or not session_id:
        return
    opened = None
    pending = {}
    checks = []
    last_edit = -1
    for index, message in enumerate(history[start:]):
        if message.get("role") == "assistant":
            for call in (message.get("tool_calls") or ())[:32]:
                fun = call.get("function") or {}
                if fun.get("name") in {"patch", "write_file", "edit_file", "apply_patch"}:
                    # The hook sees files only at turn end. An edit (including
                    # multi-file or parallel edits) invalidates an earlier snapshot.
                    last_edit = index
                if (isinstance(call.get("id"), str) and call["id"].strip()
                        and fun.get("name") in ("skill_view", "terminal")):
                    pending[call["id"]] = fun["name"], _obj(fun.get("arguments")), opened, index
        elif message.get("role") == "tool":
            call = message.get("tool_call_id")
            if call not in pending:
                continue
            action, args, skill, issued = pending.pop(call)
            result = _obj(message.get("content"))
            if action == "skill_view":
                opened = None
                path = str(result.get("path", "")).replace("\\", "/")
                name = path.removesuffix("/SKILL.md")
                directory = profile / "skills" / name
                if (result.get("success") is True and path.endswith("/SKILL.md")
                        and name in skills and not args.get("file_path")
                        and args.get("name") in (name, name.rsplit("/", 1)[-1])
                        and _safe(directory) and directory.is_dir()
                        and Path(result.get("skill_dir") or "") == directory):
                    opened = skills[name]
            elif skill is not None and skill is opened and args.get("workdir") in (None, "", ".", str(cwd)):
                check = classify(args, result)
                if check:
                    checks.append((call, skill, issued, check))
    for call, skill, issued, (kind, outcome, target) in checks[-16:]:
        if issued <= last_edit:
            components, digest = "", "edited"
            if outcome == "pass":
                outcome = "unknown"
        else:
            components, digest = _files(cwd, target)
        yield (_hash(session_id, call), _skill_key(skill), kind, outcome, components, digest)


def record(profile, cwd, project_id, applicable_skills, conversation_history, session_id):
    """Append bounded observations after a confirmed skill_view in this turn."""
    try:
        profile, cwd = Path(profile), Path(cwd)
        events = list(_events(profile, cwd, project_id, applicable_skills, conversation_history, session_id))
        if not events:
            return
        context = _context(cwd, project_id)
        with closing(_database(profile, True)) as db, db:
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("CREATE TABLE IF NOT EXISTS checks (event TEXT PRIMARY KEY, context TEXT, skill TEXT, "
                       "category TEXT, outcome TEXT, components TEXT, digest TEXT, recorded INTEGER)")
            db.executemany("INSERT INTO checks VALUES (?, ?, ?, ?, ?, ?, ?, unixepoch()) "
                           "ON CONFLICT(event) DO UPDATE SET components='', digest='edited', "
                           "outcome=CASE WHEN outcome='pass' THEN 'unknown' ELSE outcome END "
                           "WHERE excluded.digest='edited' AND checks.context=excluded.context AND checks.skill=excluded.skill",
                           [(event, context, *values) for event, *values in events])
            db.execute("DELETE FROM checks WHERE rowid NOT IN (SELECT rowid FROM checks ORDER BY rowid DESC LIMIT ?)",
                       (LIMIT,))
    except (OSError, ValueError, TypeError, AttributeError, sqlite3.Error, RecursionError):
        return


def recall(profile, cwd, project_id, selected_skills):
    """Only fixed labels and time are shown. Never reuse raw values from the DB."""
    try:
        profile, cwd = Path(profile), Path(cwd)
        if not selected_skills or not _safe(profile / DATABASE) or not (profile / DATABASE).is_file():
            return ""
        context = _context(cwd, project_id)
        lines = []
        with closing(_database(profile, False)) as db:
            db.execute("PRAGMA trusted_schema=OFF")
            for index, skill in enumerate(selected_skills[:2], 1):
                if skill.project_id != project_id and skill.scope != "portable":
                    continue
                row = db.execute("SELECT category,outcome,components,digest,recorded FROM checks "
                                 "WHERE context=? AND skill=? ORDER BY rowid DESC LIMIT 1",
                                 (context, _skill_key(skill))).fetchone()
                if not row:
                    continue
                kind, outcome, components, digest, when = row
                date = datetime.fromtimestamp(when, timezone.utc).strftime("%d.%m.%Y %H:%M UTC")
                lines.append(f"Навык {index}, {date} — {LABELS[kind]}, {OUTCOMES[outcome]}, {_state(cwd, components, digest)}.")
        return "\n".join(lines + ["Прошлый результат не подтверждает текущее состояние."]) if lines else ""
    except (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, sqlite3.Error):
        return ""
