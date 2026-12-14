#!/usr/bin/env python3
"""Plan and verify one local Hermes study pass."""

import argparse
from collections import Counter
from contextlib import closing, contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import sqlite3
import subprocess
from urllib.parse import unquote
from uuid import uuid4


MAP = "docs/modules/README.md"
LINK = re.compile(r"\[([^\]\n]+)\]\(\s*(<[^>\n]+>|(?:[^()\s]+|\([^()\n]*\))+)\s*(?:[\x22'][^\n]*?[\x22']\s*)?\)")
CODE_PATH = re.compile(r"\x60([\w./\\-]+\.[\w-]+)\x60")
CELL = re.compile(r"(?<!\\)\|")
DIVIDER = re.compile(r":?-{3,}:?")
KEY = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}\Z")
PROJECT_ID = re.compile(r"[a-f0-9]{12}\Z")
RECEIPT = "TIIT_STUDY_RECEIPT "
COMMENT_ENV = "TIIT_STUDY_COMMENT"
COMMENT_LIMIT = 4000
COMPLETE = {"confirmed", "reviewed"}
IGNORED = {".git", ".hermes", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache"}
FALLBACK_IGNORED = IGNORED | {".venv", "node_modules", "venv", ".cache", "bin", "obj"}
GIT_LOCATION = {
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CEILING_DIRECTORIES",
    "GIT_DISCOVERY_ACROSS_FILESYSTEM",
}
TEXT_RISK = re.compile(
    r"(?i)(?:[a-z]:[\\/]|\\\\|(?:^|\s)/[^\s]+|(?:https?|ssh|file)://|"
    r"[\w.+-]+@[\w.-]+\.[a-z]{2,}|-----BEGIN |[A-Za-z0-9_+=-]{32,}|"
    r"\b(?:bearer\s+|(?:password|passwd|secret|token|api[_-]?key|парол\w*|токен\w*)\s*[:=]))"
)


@dataclass
class Module:
    id: str
    title: str
    row: str
    entry: str | None
    refs: set
    fingerprint: str = ""


def project_path(root, value, base=None, *, absolute=False):
    """Return an in-project relative path without following links or junctions."""
    if not isinstance(value, str) or not value or "\x00" in value or value.startswith("~"):
        return None
    candidate = Path(value)
    if value.replace("/", "\\").startswith("\\\\"):
        # A normal UNC read can be evidence for the selected UNC root. Reject
        # foreign shares and Win32 namespaces before any filesystem checks.
        if (os.name != "nt" or not absolute or not candidate.is_absolute()
                or not candidate.drive.startswith("\\\\") or candidate.drive.startswith(("\\\\?\\", "\\\\.\\"))
                or candidate.drive.casefold() != root.drive.casefold()):
            return None
    if not absolute and (candidate.anchor or re.match(r"^[A-Za-z]:", value)):
        return None
    candidate = Path(os.path.abspath((base or root) / candidate))
    try:
        relative = candidate.relative_to(root)
        if not relative.parts or any(part.casefold() in IGNORED for part in relative.parts):
            return None
        current = root
        for part in relative.parts:
            current = current / part
            try:
                info = current.lstat()
            except FileNotFoundError:
                break
            if current.is_symlink() or getattr(info, "st_file_attributes", 0) & 0x400:
                return None
        return relative.as_posix()
    except (OSError, ValueError):
        return None


def links(root, markdown, parent):
    result = []
    for label, location in LINK.findall(markdown):
        location = unquote(re.split(r"[#?]", location.strip("<>"), maxsplit=1)[0])
        if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", location):
            continue
        path = project_path(root, location, parent)
        if path:
            result.append((label, path))
    return result


def text_file(path):
    try:
        if path.stat().st_size <= 2 * 1024 * 1024:
            return path.read_text(encoding="utf-8-sig")
    except (FileNotFoundError, IsADirectoryError, UnicodeError):
        pass
    return ""


def module_rows(markdown):
    """Take the first module table, including rows without hyperlinks."""
    table = False
    previous = []
    for line in markdown.splitlines():
        cells = CELL.split(line.strip().strip("|")) if "|" in line else []
        cells = [cell.strip() for cell in cells]
        if not table:
            table = (len(cells) >= 2 and len(cells) == len(previous)
                     and all(DIVIDER.fullmatch(cell) for cell in cells)
                     and re.search(r"(?i)область|модул|компонент|раздел|area|module|component|section|name",
                                   previous[0]))
            previous = cells
            continue
        if not cells or len(cells) < 2:
            break
        if cells[0]:
            yield cells[0], line.strip()


def git_environment():
    return {**{key: value for key, value in os.environ.items()
               if key not in GIT_LOCATION and not key.startswith("GIT_CONFIG")}, "GIT_OPTIONAL_LOCKS": "0"}


def inventory(root):
    try:
        done = subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
            env=git_environment(), timeout=12,
        )
        if done.returncode == 0:
            return {os.fsdecode(file) for file in done.stdout.split(b"\0") if file}
        if any((parent / ".git").exists() for parent in (root, *root.parents)):
            raise OSError("project Git inventory unavailable")
    except FileNotFoundError:
        pass
    files = set()
    for directory, dirs, names in os.walk(root):
        parent = Path(directory)
        dirs[:] = [name for name in dirs if name.casefold() not in FALLBACK_IGNORED
                   and not name.startswith(".") and project_path(root, name, parent)]
        files.update((parent / name).relative_to(root).as_posix() for name in names)
    return files


def digest_json(obj):
    return hashlib.sha256(json.dumps(obj, ensure_ascii=True, sort_keys=True).encode()).hexdigest()


def content_digest(path):
    if not path.is_file():
        return None
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def normalized(name):
    return "".join(character for character in name.casefold() if character.isalnum())


def plan(root, learned=None):
    root = root.resolve(strict=True)
    map_path = root / MAP
    markdown = text_file(map_path) if project_path(root, MAP) else ""
    modules = []
    used = set()
    for label, row in module_rows(markdown):
        anchors = links(root, label, map_path.parent)
        title = LINK.sub(r"\1", label)
        title = title.replace(r"\|", "|").strip(" *_" + chr(96))[:120]
        key = Path(anchors[0][1]).stem.casefold() if anchors else normalized(title)
        if not KEY.fullmatch(key) or sanitized(key) != key:
            key = "module-" + digest_json(label)[:12]
        if key in used:
            key = "module-" + digest_json([label, row, len(modules)])[:12]
        used.add(key)
        entry = anchors[0][1] if anchors else None
        refs = {path for _, path in links(root, row, map_path.parent)}
        for path in tuple(refs):
            document = root / path
            if document.suffix.casefold() == ".md":
                content = text_file(document)
                refs.update(found for _, found in links(root, content, document.parent))
                for value in CODE_PATH.findall(content):
                    if "/" not in value and "\\" not in value:
                        continue
                    for parent in (root, document.parent):
                        found = project_path(root, value.replace("\\", "/"), parent)
                        if found and (root / found).is_file():
                            refs.add(found)
                            break
        refs.update(found for path in (learned or {}).get(key, ()) if (found := project_path(root, path)))
        modules.append(Module(key, title, row, entry, refs))

    source = "map" if modules else "fallback"
    if not modules:
        modules = [Module("project-overview", "Обзор проекта", "", None, set())]
    hashes = {}
    shared = set()
    keys = [(module, normalized(module.id)) for module in modules if not module.id.startswith("module-")]
    for value in sorted(inventory(root) | set().union(*(module.refs for module in modules))):
        path = project_path(root, value)
        if not path or (source == "map" and path == MAP):
            continue
        hashes[path] = content_digest(root / path)
        owners = [module for module in modules if path in module.refs or
                  any(path.startswith(ref + "/") for ref in module.refs)]
        if not owners:
            components = {normalized(Path(part).stem) for part in Path(path).parts}
            owners = [module for module, key in keys if key in components]
        if owners:
            for module in owners:
                module.refs.add(path)
        else:
            shared.add(path)

    direct = {item.id: [item.row, sorted((p, hashes.get(p)) for p in item.refs)] for item in modules}
    shared_hash = digest_json(sorted((path, hashes[path]) for path in shared))
    for item in modules:
        dependencies = {item.id}
        pending = [item]
        while pending:
            current = pending.pop()
            for other in modules:
                if other.id not in dependencies and other.entry in current.refs:
                    dependencies.add(other.id)
                    pending.append(other)
        item.fingerprint = digest_json([source, shared_hash, {key: direct[key] for key in dependencies}])
    return source, modules


def state_path(profile, project_id):
    if not PROJECT_ID.fullmatch(project_id or ""):
        raise ValueError("invalid project id")
    return profile / "tiit-project-study" / (project_id + ".sqlite3")


def read_state(profile, project_id):
    path = state_path(profile, project_id)
    if not path.is_file():
        return {}, {}
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)) as connection:
        previous = {row[0]: (row[1], row[2]) for row in connection.execute(
            "SELECT module, fingerprint, status FROM modules"
        )}
        if not connection.execute("SELECT 1 FROM sqlite_master WHERE name = 'sources'").fetchone():
            return previous, {}
        learned = {}
        for module, path in connection.execute("SELECT module, path FROM sources"):
            learned.setdefault(module, set()).add(path)
        return previous, learned


def progress_for(module, previous):
    fingerprint, status = previous.get(module.id, (None, None))
    if fingerprint == module.fingerprint and status in COMPLETE | {"blocked", "incomplete"}:
        return status
    return "pending"


def read_progress(profile, project_directory, project_id):
    """Return privacy-safe current statuses without writing files or calling Hermes."""
    try:
        previous, learned = read_state(Path(profile).resolve(), project_id)
        source, modules = plan(Path(project_directory), learned)
        return {"status": "available", "source": source, "modules": [
            {"id": module.id, "title": sanitized(module.title), "status": progress_for(module, previous)}
            for module in modules
        ]}
    except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError):
        return {"status": "unknown", "source": None, "modules": []}


@contextmanager
def project_lock(path):
    """An OS-held lock releases when the study process exits or is interrupted."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.with_suffix(".lock").open("a+b") as stream:
        stream.seek(0)
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def save(path, modules, statuses, active_ids, learned=None):
    with closing(sqlite3.connect(path)) as connection, connection:
        connection.execute("CREATE TABLE IF NOT EXISTS modules "
                           "(module TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, status TEXT NOT NULL)")
        connection.execute("CREATE TABLE IF NOT EXISTS sources "
                           "(module TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY(module, path))")
        connection.executemany("INSERT OR REPLACE INTO modules VALUES (?, ?, ?)", [
            (module.id, module.fingerprint, statuses.get(module.id, "incomplete"))
            for module in modules
        ])
        obsolete = [(item,) for item, in connection.execute("SELECT module FROM modules") if item not in active_ids]
        connection.executemany("DELETE FROM modules WHERE module = ?", obsolete)
        connection.executemany("DELETE FROM sources WHERE module = ?", obsolete)
        if learned:
            connection.executemany("INSERT OR IGNORE INTO sources VALUES (?, ?)", [
                (key, value) for key, values in learned.items() for value in values if key in active_ids
            ])


def query_for(template, project_id, modules, nonce, comment=""):
    queue = []
    for item in modules:
        cells = CELL.split(item.row.strip().strip("|"))
        entry = item.entry if item.entry and sanitized(item.entry) == item.entry else None
        refs = [ref for ref in sorted(item.refs) if sanitized(ref) == ref]
        queue.append({"id": item.id, "title": sanitized(item.title), "entry": entry,
                      "purpose": sanitized(cells[1]) if len(cells) > 1 else "",
                      "references": refs[:12] if entry else []})
    comment_block = (
        "Дополнительная задача пользователя для этого изучения (строка JSON)\n\n"
        + json.dumps(comment, ensure_ascii=False) + "\n\n"
        if comment else ""
    )
    tokens = {"TIIT_PROJECT_ID": project_id, "TIIT_MODULE_QUEUE": json.dumps(queue, ensure_ascii=False),
              "TIIT_RECEIPT_TOKEN": nonce, "TIIT_STUDY_COMMENT_BLOCK": comment_block}
    pattern = re.compile(r"\{\{(TIIT_[A-Z_]+)\}\}")
    if set(pattern.findall(template)) != tokens.keys():
        raise ValueError("invalid study template")
    return pattern.sub(lambda match: tokens[match[1]], template)


def sanitized(value):
    value = " ".join(value.split())
    return "Подробности доступны в сеансе Hermes." if TEXT_RISK.search(value) else value[:420]


def skill_operations(arguments):
    rows = arguments.get("operations")
    if not isinstance(rows, list):
        rows = [arguments]
    for row in rows:
        if not isinstance(row, dict) or row.get("action") not in {"create", "patch", "write_file"}:
            continue
        name = row.get("name") or arguments.get("name")
        if isinstance(name, str) and KEY.fullmatch(name):
            yield name, row.get("file_path") or "SKILL.md"


def run_hermes(hermes, root, query, provider, model, modules):
    command = [hermes, "-p", "tiit", "--cli", "chat", "--in", ".", "--query-file", "-",
               "--oneshot", "--format", "stream-json", "--toolsets", "file,terminal,skills,todo"]
    if provider:
        command.extend(("--provider", provider, "--model", model))
    env = {**git_environment(), "HERMES_YOLO_MODE": "0", "TIIT_LEARNING_OFF": "1", "PYTHONIOENCODING": "utf-8"}
    env.pop(COMMENT_ENV, None)
    calls = {}
    read_files = {}
    wrote = set()
    read_back = set()
    offered = set()
    checked_library = False
    results = []
    with subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        try:
            with process.stdin as stdin:
                stdin.write(query.encode("utf-8"))
            for line in process.stdout:
                try:
                    event = json.loads(line.decode("utf-8", errors="replace"))
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                kind, name = event.get("type"), event.get("name")
                if kind == "result":
                    results.append(event)
                    continue
                if name not in {"read_file", "skills_list", "skill_view", "skill_manage"}:
                    continue
                key = (name, str(event.get("tool_call_id", "")))
                if kind == "tool_use" and isinstance(event.get("input"), dict):
                    calls[key] = event["input"]
                    continue
                if kind != "tool_result":
                    continue
                arguments = calls.pop(key, None)
                if arguments is None or event.get("is_error") is not False or not event.get("output"):
                    continue
                if name == "read_file":
                    path = project_path(root, arguments.get("path"), absolute=True)
                    if path:
                        read_files[os.path.normcase(path)] = path
                        for item in modules:
                            if item.id not in offered and path in item.refs:
                                print(f"Прочитан источник для модуля «{sanitized(item.title)}»", flush=True)
                                offered.add(item.id)
                elif name == "skills_list":
                    checked_library = True
                elif name == "skill_manage":
                    # A pending approval or a rolled-back batch is not a successful write.
                    try:
                        reply = json.loads(event["output"])
                    except (TypeError, ValueError):
                        continue
                    if isinstance(reply, dict) and reply.get("success") is True and not reply.get("staged"):
                        for operation in skill_operations(arguments):
                            wrote.add(operation)
                            read_back.discard(operation)
                elif name == "skill_view":
                    operation = (arguments.get("name"), arguments.get("file_path") or "SKILL.md")
                    if all(isinstance(value, str) for value in operation) and operation in wrote:
                        read_back.add(operation)
        except BaseException:
            process.kill()
            raise
        code = process.wait()

    if code or len(results) != 1 or results[0].get("exit_code") != 0 or results[0].get("error"):
        return None, {}, False, set()
    return results[0], read_files, checked_library, {
        name for name, _ in wrote if all(pair in read_back for pair in wrote if pair[0] == name)
    }


def validated_rows(result, modules, nonce, read_files, checked_library, saved):
    text = result.get("text") if result else None
    if not isinstance(text, str) or not text.strip():
        return {}
    prefix = RECEIPT + nonce + " "
    matches = [line for line in text.splitlines() if line.startswith(prefix)]
    if len(matches) != 1 or matches[0] != text.rstrip().splitlines()[-1]:
        return {}
    try:
        rows = json.loads(matches[0][len(prefix):])
    except ValueError:
        return {}
    if not isinstance(rows, list):
        return {}
    by_id = {module.id: module for module in modules}
    counts = Counter(row.get("id") for row in rows if isinstance(row, dict) and isinstance(row.get("id"), str))
    accepted = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str):
            continue
        module = by_id.get(row["id"])
        if module is None or counts[module.id] != 1:
            continue
        status = row.get("status")
        scenario, gaps, library, blocker = (row.get(key) for key in ("scenario", "gaps", "library", "blocker"))
        evidence, names = row.get("evidence"), row.get("saved")
        if not all(isinstance(value, str) and len(value) <= 1500 for value in (scenario, gaps, library, blocker)):
            continue
        if not scenario.strip() or not isinstance(evidence, list) or not isinstance(names, list):
            continue
        if not all(isinstance(name, str) and name in saved for name in names):
            continue
        if not all(isinstance(path, str) and os.path.normcase(path) in read_files for path in evidence):
            continue
        if status in {"verified", "reviewed"} and checked_library and gaps.strip() and library.strip():
            if module.entry and os.path.normcase(module.entry) not in read_files:
                continue
            sources = {os.path.normcase(path) for path in evidence} - {os.path.normcase(MAP)}
            direct_sources = sources - {os.path.normcase(module.entry or "")}
            if not direct_sources:
                continue
            if status == "verified" and not blocker.strip():
                accepted[module.id] = ("confirmed", row)
            elif status == "reviewed" and len(sources) >= 2 and blocker.strip():
                accepted[module.id] = ("reviewed", row)
        elif status == "blocked" and blocker.strip():
            accepted[module.id] = ("blocked", row)
    return accepted


def show_summary(item, outcome):
    status, row = outcome if outcome else ("incomplete", None)
    title = sanitized(item.title)
    if status in COMPLETE:
        label = "Подтверждён" if status == "confirmed" else "Изучен по коду"
        print(f"{label} «{title}». {sanitized(row['scenario'])}")
        evidence = [path for path in row["evidence"] if sanitized(path) == path]
        if evidence:
            print("  Источники. " + ", ".join(evidence))
        print(f"  Сравнение с библиотекой. {sanitized(row['library'])}")
        print(f"  Пробелы. {sanitized(row['gaps'])}")
        if status == "reviewed":
            print(f"  Блокер рабочего прогона. {sanitized(row['blocker'])}")
    elif status == "blocked":
        print(f"Блокер в «{title}». {sanitized(row['blocker'])}")
    else:
        print(f"«{title}» остался в очереди. Подтверждение не получено.")
    if row and row["saved"]:
        print("  Сохранено и перечитано. " + ", ".join(sanitized(name) for name in row["saved"]))


def store_advice(profile, project_id, nonce, result, accepted):
    if not any(status in COMPLETE for status, _ in accepted.values()):
        return
    prefix = "TIIT_ADVICE " + nonce + " "
    lines = result["text"].rstrip().splitlines()
    proposals = [line[len(prefix):] for line in lines[:-1] if line.startswith(prefix)]
    if len(proposals) != 1:
        return
    try:
        advice = json.loads(proposals[0])
        helper = Path(__file__).with_name("study-advice.py")
        runpy.run_path(str(helper))["save_advice"](profile, project_id, nonce, advice)
    except (OSError, ValueError, sqlite3.Error, TypeError, KeyError, ImportError, SyntaxError):
        print("Совет по проекту не сохранён.")


def study(root, profile, project_id, hermes, provider=None, model=None, force=False, comment=""):
    path = state_path(profile, project_id)
    with project_lock(path):
        previous, learned = read_state(profile, project_id)
        _, modules = plan(root, learned)
        active_ids = {item.id for item in modules}
        queued = [item for item in modules if force or comment or progress_for(item, previous) not in COMPLETE]
        for item in modules:
            if item not in queued:
                label = "подтверждён" if progress_for(item, previous) == "confirmed" else "изучен по коду"
                print(f"Пропущен неизменившийся модуль «{sanitized(item.title)}» ({label}).")
        if not queued:
            if previous.keys() - active_ids:
                save(path, [], {}, active_ids)
            print("Изученные модули без изменений. Для полной проверки запустите «Изучить заново».")
            return 3 if any(progress_for(item, previous) == "reviewed" for item in modules) else 0
        print(f"В очереди {len(queued)} из {len(modules)}. "
              + ", ".join(sanitized(item.title) for item in queued), flush=True)
        nonce = uuid4().hex
        template = Path(__file__).with_name("prompts").joinpath("study-project.md").read_text(encoding="utf-8-sig")
        query = query_for(template, project_id, queued, nonce, comment)
        save(path, queued, {}, active_ids)
        result, reads, library_checked, saved = run_hermes(hermes, root, query, provider, model, queued)
        accepted = validated_rows(result, queued, nonce, reads, library_checked, saved)
        current = {item.id: item.fingerprint for item in plan(root, learned)[1]}
        unchanged = {item.id for item in modules if current.get(item.id) == item.fingerprint}
        accepted = {key: outcome for key, outcome in accepted.items() if key in unchanged}
        updated = dict(learned)
        for key, (status, row) in accepted.items():
            if status in COMPLETE:
                updated[key] = learned.get(key, set()) | {reads[os.path.normcase(value)] for value in row["evidence"]}
        reviewed = {item.id for item in queued}
        statuses = {key: status for key, (status, _) in accepted.items()}
        if updated != learned:
            refreshed = plan(root, updated)[1]
            # Learning ownership can remove a path from the shared fingerprint.
            # Carry existing confirmations forward only if the old inputs are unchanged.
            stable = {item.id for item in plan(root, learned)[1] if current.get(item.id) == item.fingerprint}
            if unchanged <= stable:
                for key in unchanged - reviewed:
                    statuses[key] = previous[key][1]
                save(path, [item for item in refreshed if item.id in unchanged], statuses, active_ids, updated)
            else:
                accepted = {key: outcome for key, outcome in accepted.items() if key in stable}
                save(path, queued, {key: status for key, (status, _) in accepted.items()}, active_ids)
        else:
            save(path, queued, statuses, active_ids)
        store_advice(profile, project_id, nonce, result, accepted)
        for item in queued:
            show_summary(item, accepted.get(item.id))
        if not reads and any(item.id not in accepted for item in queued):
            print("Hermes не подтвердил чтение файлов. Проверьте доступ к папке и наличие инструмента "
                  "read_file в настройках Hermes, затем повторите изучение.")
        if not result:
            return 1
        if len(accepted) < len(queued) or any(status == "blocked" for status, _ in accepted.values()):
            return 2
        has_static_review = (any(status == "reviewed" for status, _ in accepted.values())
                             or any(previous[key][1] == "reviewed" for key in unchanged - reviewed))
        return 3 if has_static_review else 0


def main():
    comment = os.environ.pop(COMMENT_ENV, "")[:COMMENT_LIMIT]
    comment = comment if comment.strip() else ""
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--project-directory", type=Path, required=True)
    parser.add_argument("--project-id", required=True)
    parser.add_argument("--hermes")
    parser.add_argument("--provider")
    parser.add_argument("--model")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--status", action="store_true")
    args = parser.parse_args()
    if args.status:
        print(json.dumps(read_progress(args.profile, args.project_directory, args.project_id), ensure_ascii=False))
        return 0
    if not args.hermes or bool(args.provider) != bool(args.model):
        return 2
    try:
        return study(args.project_directory.resolve(strict=True), args.profile.resolve(strict=True),
                     args.project_id, args.hermes, args.provider, args.model, args.force, comment)
    except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError):
        print("Не удалось завершить изучение. Проверьте доступ к папке, профилю и отсутствие другого запуска.")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
