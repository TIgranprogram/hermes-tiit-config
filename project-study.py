#!/usr/bin/env python3
"""Plan and verify one local Hermes study pass."""

import argparse
from collections import Counter, defaultdict
from contextlib import closing, contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import sqlite3
import stat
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
CARD_DIRECTORY = "карточки"
PRODUCT_CATALOGS = {"изделия", "каталог изделий", "products"}
PRODUCT_CONTAINERS = PRODUCT_CATALOGS | {"обмен моделями", "выпуск"}
ENGINEERING_SECTIONS = PRODUCT_CONTAINERS | {"отдел проектирования", "работа инженеров", CARD_DIRECTORY}
DESIGN_SECTION = "отдел проектирования"
ENGINEER_WORK = "работа инженеров"
DESIGN_SUPPORT = {
    "история карточек", "исходники приложения", "клиент обмена", "интерфейс",
    "проверки", "редакции навыков", "предложения команды",
}
ARTICLE = re.compile(r"[a-zа-яё]{1,8}[-_]?\d{3,}(?:[.-]\d+)*", re.IGNORECASE)
CARD_FIELD = re.compile(r"^\s*[-*]\s+(?:\*\*)?(Направление|Артикул|Идентификатор карточки)"
                        r"(?:\*\*)?\s*:\s*(.*?)\s*$", re.IGNORECASE)
SMALL_PROJECT_LIMIT = 40
MAX_INDEXED_TEXT = 2 * 1024 * 1024
DOCUMENT_TYPES = {
    ".md": 0, ".txt": 0, ".pdf": 1, ".docx": 1, ".doc": 1,
    ".xlsx": 2, ".xls": 2, ".csv": 2, ".ods": 2, ".rtf": 1,
}
ASSEMBLIES = {".iam", ".sldasm", ".asm", ".stp", ".step"}
DESIGN_FILES = ASSEMBLIES | {".ipt", ".sldprt", ".idw", ".dwg", ".dxf", ".slddrw"}
TEXT_FINGERPRINT_TYPES = {".md", ".txt", ".csv", ".yaml", ".yml", ".ini", ".toml", ".rst"}
PRIVATE_PATH = re.compile(
    r"(?:^|[\s/_.-])(?:\.?env(?:ironment)?|id_rsa|id_ed25519|credentials?|"
    r"passwords?|secrets?|tokens?|парол\w*|секрет\w*|токен\w*)(?:$|[\s/_.-])"
    r"|\.(?:pem|key|ppk|pfx|kdbx)$", re.IGNORECASE,
)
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
            if linked(info):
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


def linked(info):
    return (stat.S_ISLNK(info.st_mode)
            or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def git_inventory(root):
    if not any((parent / ".git").exists() for parent in (root, *root.parents)):
        return None
    try:
        done = subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
            env=git_environment(), timeout=12,
        )
        if done.returncode == 0:
            return {os.fsdecode(file) for file in done.stdout.split(b"\0") if file}
        raise OSError("project Git inventory unavailable")
    except FileNotFoundError:
        return None


def disk_inventory(root):
    files = {}
    pending = [(root, "")]
    while pending:
        directory, prefix = pending.pop()
        with os.scandir(directory) as entries:
            for entry in entries:
                try:
                    info = entry.stat(follow_symlinks=False)
                except FileNotFoundError:
                    continue
                if linked(info):
                    continue
                relative = prefix + entry.name
                if stat.S_ISDIR(info.st_mode):
                    if not entry.name.startswith(".") and entry.name.casefold() not in FALLBACK_IGNORED:
                        pending.append((entry.path, relative + "/"))
                elif stat.S_ISREG(info.st_mode):
                    files[relative] = info
    return files


def inventory(root):
    tracked = git_inventory(root)
    return tracked if tracked is not None else set(disk_inventory(root))


def indexed_inventory(root):
    tracked = git_inventory(root)
    if tracked is None:
        return disk_inventory(root)
    files = {}
    for path in tracked:
        if project_path(root, path):
            try:
                info = (root / path).lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode) and not linked(info):
                files[path] = info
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


def auto_id(kind, identity):
    return kind + "-" + digest_json(identity.casefold())[:16]


def auto_module(kind, identity, title, purpose, entry=None):
    row_title, row_purpose = (value.replace("|", r"\|") for value in (title, purpose))
    return Module(auto_id(kind, identity), title, f"| {row_title} | {row_purpose} |", entry, set())


def engineer_private_path(path):
    return path.count("/") > 1 and path.split("/", 1)[0].casefold() == ENGINEER_WORK


def document_entry(paths):
    documents = [path for path in paths if not engineer_private_path(path)
                 and Path(path).suffix.casefold() in DOCUMENT_TYPES]
    return min(documents, default=None, key=lambda path: (
        path.count("/"), DOCUMENT_TYPES[Path(path).suffix.casefold()], path.casefold(), path,
    ))


def read_cards(root, files):
    cards = {}
    for path, info in sorted(files.items()):
        parts = path.split("/")
        if (len(parts) != 2 or parts[0].casefold() != CARD_DIRECTORY
                or not path.casefold().endswith(".md") or info.st_size > MAX_INDEXED_TEXT):
            continue
        content = text_file(root / path)
        fields = {}
        for line in content.splitlines():
            if match := CARD_FIELD.match(line):
                fields[match[1].casefold()] = match[2].strip(" *" + chr(96))
        if not fields:
            continue
        stem = Path(path).stem
        heading = re.search(r"^#[ \t]+([^\n]+)", content, re.MULTILINE)
        title = heading[1].strip()[:120] if heading else stem
        direction = fields.get("направление", "")
        article = fields.get("артикул", "")
        identity = fields.get("идентификатор карточки") or stem
        purpose = ". ".join(filter(None, (direction, article))) or "Карточка и документация изделия"
        cards[path] = (title, purpose, identity, stem, article, direction)
    return cards


def article_in(component):
    candidate = re.split(r"\s", component, maxsplit=1)[0].strip("()[]")
    return candidate.casefold() if ARTICLE.fullmatch(candidate) else None


def product_folder(parts, assemblies, has_cards):
    if parts[0].casefold() == CARD_DIRECTORY:
        return None
    if has_cards and parts[0].casefold() not in PRODUCT_CATALOGS:
        return None
    for index, name in enumerate(parts[:-1]):
        if name.casefold() in PRODUCT_CONTAINERS and index + 2 < len(parts):
            folder = parts[index + 1]
            return (article_in(folder) or "/".join(parts[:index + 2]).casefold()), folder
        if not has_cards and (article := article_in(name)):
            return article, name
    if not has_cards and len(parts) > 1 and parts[0] in assemblies:
        return parts[0].casefold(), parts[0]
    return None


def inventory_fingerprint(root, path, info):
    metadata = (info.st_size, info.st_mtime_ns)
    if (info.st_size <= MAX_INDEXED_TEXT and not engineer_private_path(path)
            and Path(path).suffix.casefold() in TEXT_FINGERPRINT_TYPES):
        try:
            with (root / path).open("rb") as stream:
                data = stream.read(MAX_INDEXED_TEXT + 1)
        except FileNotFoundError:
            return None
        if len(data) <= MAX_INDEXED_TEXT:
            return hashlib.sha256(data).hexdigest()
    return metadata


def card_candidates(parts, stems, articles, directions, pattern):
    components = [part.casefold() for part in parts]
    if len(parts) > 2 and components[0] == "обмен моделями" and components[1] in stems:
        return stems[components[1]]
    if len(parts) > 2 and components[0] == "выпуск":
        article = components[1]
        if article in articles:
            return articles[article]
    if pattern is None:
        return set()
    if len(parts) > 2 and components[0] == DESIGN_SECTION and components[1] in DESIGN_SUPPORT:
        return set()
    file = Path(components.pop())
    names = {alias for component in components for alias in pattern.findall(component)}
    if not names and (file.suffix in DOCUMENT_TYPES or file.suffix in DESIGN_FILES):
        names.update(pattern.findall(file.stem))
    candidates = {owner for alias in names for owner in (*stems.get(alias, ()), *articles.get(alias, ()))}
    if len(candidates) > 1:
        in_direction = {owner for owner in candidates if directions[owner] in components}
        if len(in_direction) == 1:
            return in_direction
    return candidates


def automatic_plan(root):
    files = {path: info for path, info in indexed_inventory(root).items() if not PRIVATE_PATH.search(path)}
    cards = read_cards(root, files)
    identities = Counter(values[2].casefold() for values in cards.values())
    directions = {}
    stems = defaultdict(set)
    articles = defaultdict(set)
    products = {}
    by_card = {}
    for path, (title, purpose, card_id, stem, article, direction) in cards.items():
        identity = path if identities[card_id.casefold()] > 1 else card_id
        item = auto_module("product", identity, title, purpose, path)
        by_card[path] = item.id
        products[item.id] = item
        directions[item.id] = direction.casefold()
        stems[stem.casefold()].add(item.id)
        stems[card_id.casefold()].add(item.id)
        if article:
            articles[article.casefold()].add(item.id)
    aliases = {alias for alias in {*stems, *articles} if any(character.isdigit() for character in alias)}
    alias_pattern = re.compile(r"(?<![^\W_])(?:" + "|".join(
        re.escape(alias) for alias in sorted(aliases, key=lambda value: (-len(value), value))
    ) + r")(?![^\W_]|[-.]\d)") if aliases else None

    assemblies = {path.split("/")[0] for path in files if path.count("/") == 1
                  and Path(path).suffix.casefold() in ASSEMBLIES
                  and path.split("/")[0].casefold() not in ENGINEERING_SECTIONS}
    sections = {}
    for path in sorted(files, key=lambda value: (value.casefold(), value)):
        parts = path.split("/")
        owner = by_card.get(path)
        candidates = set()
        if not owner and not engineer_private_path(path) and parts[0].casefold() != CARD_DIRECTORY and cards:
            candidates = card_candidates(parts, stems, articles, directions, alias_pattern)
            if len(candidates) == 1:
                owner = next(iter(candidates))
        if owner:
            products[owner].refs.add(path)
            continue
        if (not candidates and not engineer_private_path(path)
                and (folder := product_folder(parts, assemblies, bool(cards)))):
            identity, title = folder
            key = auto_id("product", "folder/" + identity)
            if key not in products:
                products[key] = auto_module("product", "folder/" + identity, title, "Документация и файлы изделия")
            products[key].refs.add(path)
            continue
        depth = 2 if len(parts) > 2 and parts[0].casefold() == DESIGN_SECTION else 1
        hierarchy = parts[:min(depth, len(parts) - 1)]
        section = "/".join(hierarchy).casefold()
        if section not in sections:
            title = " / ".join(hierarchy) if hierarchy else "Документы в корне"
            sections[section] = auto_module("section", section, title, "Материалы раздела")
        sections[section].refs.add(path)

    modules = [*products.values(), *sections.values()]
    source = "auto"
    if (not products and not any(section.split("/")[0] in ENGINEERING_SECTIONS for section in sections)
            and (len(files) <= SMALL_PROJECT_LIMIT or len(sections) <= 1)):
        source = "fallback"
        modules = [Module("project-overview", "Обзор проекта", "", None, set(files))]
    for module in modules:
        if source == "auto" and module.entry is None:
            module.entry = document_entry(module.refs)
        direct = [(path, inventory_fingerprint(root, path, files[path])) for path in sorted(module.refs)]
        module.fingerprint = digest_json([source, module.row, direct])
    return source, modules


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

    if not modules:
        return automatic_plan(root)
    source = "map"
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


AUTO_BATCH_SIZE = 3
AUTO_REFERENCE_LIMIT = 10
SIM_PATH_ID = re.compile(r"(?i)(^|/)sim-[0-9a-f]{32}(?=$|[./])")
AUTO_PERSONAL_PATH = re.compile(r"(?i)работа[\s_-]+инженеров|уч[её]тные[\s_-]+данные")
HISTORY_PATH = re.compile(r"(?i)истори|history|changelog|журнал[\s_-]+изменений")
AUTO_REFERENCE_TYPES = (
    {".md", ".txt", ".pdf", ".docx", ".rtf", ".doc"},
    {".idw", ".dwg", ".dxf", ".slddrw"},
    {".xlsx", ".csv", ".xls"},
    {".iam", ".ipt", ".step", ".stp", ".sldasm", ".sldprt"},
)
AUTO_READABLE_TYPES = {".md", ".txt", ".pdf", ".docx", ".rtf", ".csv", ".tsv", ".xlsx", ".dxf"}


def safe_study_path(path, automatic=False):
    if not path:
        return False
    if automatic and (PRIVATE_PATH.search(path) or AUTO_PERSONAL_PATH.search(path)):
        return False
    checked = SIM_PATH_ID.sub(r"\1sim-item", path) if automatic else path
    return len(path) <= 420 and sanitized(checked) == checked


def automatic_details(root, item, describe):
    refs = {path for path in item.refs if safe_study_path(path, automatic=True)}
    entry = item.entry if safe_study_path(item.entry, automatic=True) else None
    materials = describe(root, Module(item.id, item.title, item.row, entry, refs, item.fingerprint))
    candidates = sorted(refs - {item.entry}, key=lambda path: (bool(HISTORY_PATH.search(Path(path).stem)), path))
    # Show each kind of material before filling the remaining places with documents.
    by_type = [[path for path in candidates if Path(path).suffix.casefold() in extensions]
               for extensions in AUTO_REFERENCE_TYPES]
    samples = [paths[0] for paths in by_type if paths]
    refs = list(dict.fromkeys(samples + [path for paths in by_type for path in paths] + candidates))
    return {"references": refs[:AUTO_REFERENCE_LIMIT], "materials": materials}


def query_for(template, project_id, modules, nonce, comment="", root=None):
    queue = []
    describe = None
    if root is not None and any(item.id.startswith(("product-", "section-")) for item in modules):
        describe = runpy.run_path(str(Path(__file__).with_name("study-materials.py")))["describe"]
    for item in modules:
        cells = CELL.split(item.row.strip().strip("|"))
        automatic = describe is not None and item.id.startswith(("product-", "section-"))
        entry = item.entry if safe_study_path(item.entry, automatic) else None
        row = {"id": item.id, "title": sanitized(item.title), "entry": entry,
               "purpose": sanitized(cells[1]) if len(cells) > 1 else ""}
        if automatic:
            row.update(automatic_details(root, item, describe))
        else:
            row["references"] = [ref for ref in sorted(item.refs) if safe_study_path(ref)][:12] if entry else []
        queue.append(row)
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


def skill_operations(arguments, reply):
    def confirmed(row):
        return (isinstance(row, dict) and row.get("success") is True
                and not any(row.get(key) for key in ("error", "staged", "pending_id")))

    if not confirmed(reply):
        return
    rows = [arguments]
    if "operations" in arguments:
        rows, results = arguments["operations"], reply.get("results")
        if not isinstance(rows, list) or not isinstance(results, list) or len(rows) != len(results):
            return
        for row, result in zip(rows, results):
            if (not isinstance(row, dict) or not confirmed(result)
                    or row.get("action") != result.get("action")
                    or (row.get("name") or arguments.get("name")) != result.get("name")
                    or row.get("file_path") != result.get("file_path")):
                return
    for row in rows:
        if not isinstance(row, dict) or row.get("action") not in ("create", "edit", "patch", "write_file"):
            continue
        name = row.get("name") or arguments.get("name")
        file_path = row.get("file_path") or "SKILL.md"
        if isinstance(name, str) and KEY.fullmatch(name) and isinstance(file_path, str):
            yield name, file_path


def run_hermes(hermes, root, query, provider, model, modules, automatic=False):
    toolsets = "tiit_study" if automatic else "file,terminal,skills,todo"
    command = [hermes, "-p", "tiit", "--cli", "chat", "--in", ".", "--query-file", "-",
               "--oneshot", "--format", "stream-json", "--toolsets", toolsets]
    if automatic:
        command.extend(("--max-turns", "32"))
    if provider:
        command.extend(("--provider", provider, "--model", model))
    env = {**git_environment(), "HERMES_YOLO_MODE": "0", "TIIT_LEARNING_OFF": "1", "PYTHONIOENCODING": "utf-8"}
    env.pop(COMMENT_ENV, None)
    if automatic:
        # Current Hermes runs one-shot chats on a separate gateway. Its native
        # per-session prompt override carries the marker to that process.
        env.pop("TIIT_LEARNING_OFF", None)
        key = "HERMES_EPHEMERAL_SYSTEM_PROMPT"
        marker = "[TIIT:automatic-study] Доступны чтение проекта и личная библиотека TIIT."
        env[key] = "\n".join(filter(None, (marker, env.get(key))))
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
                    path = (project_path(root, arguments.get("path"), absolute=True)
                            if actual_read(event["output"]) else None)
                    if path and (not automatic or safe_study_path(path, True)):
                        read_files[os.path.normcase(path)] = path
                        for item in modules:
                            if item.id not in offered and path in item.refs:
                                print(f"Прочитан источник для модуля «{sanitized(item.title)}»", flush=True)
                                offered.add(item.id)
                elif name == "skills_list":
                    checked_library |= actual_library(event["output"])
                elif name == "skill_manage":
                    # A pending approval or a rolled-back batch is not a successful write.
                    try:
                        reply = json.loads(event["output"])
                    except (TypeError, ValueError):
                        continue
                    for operation in skill_operations(arguments, reply):
                        wrote.add(operation)
                        read_back.discard(operation)
                elif name == "skill_view":
                    operation = (arguments.get("name"), arguments.get("file_path") or "SKILL.md")
                    if (all(isinstance(value, str) for value in operation) and operation in wrote
                            and actual_read(event["output"], skill=True)):
                        read_back.add(operation)
        except BaseException:
            process.kill()
            raise
        code = process.wait()

    error = results[0].get("error") if len(results) == 1 else None
    if (automatic and isinstance(error, str) and (error == "invalid_params" or
            ("tiit_study" in error and "toolset" in error.casefold()))):
        print("Hermes отклонил параметры автоматического изучения. Проверьте, что загружена актуальная версия "
              "плагина tiit-learning и доступен набор инструментов tiit_study.",
              flush=True)
    if code or len(results) != 1 or results[0].get("exit_code") != 0 or error:
        return None, {}, False, set()
    return results[0], read_files, checked_library, {
        name for name, _ in wrote if all(pair in read_back for pair in wrote if pair[0] == name)
    }


def actual_read(output, skill=False):
    """Hermes reports directories, empty extracts and dedup stubs as tool results too."""
    if not isinstance(output, str):
        return False
    try:
        data, _ = json.JSONDecoder().raw_decode(output.lstrip())
    except ValueError:
        # stream-json caps the preview at 5000 characters. A substantial
        # content field can be cut before its closing quote or object brace.
        prefix = r'^\s*\{"success":\s*true,.*"content":\s*"[^"]' if skill else r'^\s*\{"content":\s*"[^"]'
        return output.endswith("...") and re.match(prefix, output) is not None
    if (not isinstance(data, dict) or data.get("error") or data.get("success") is False
            or data.get("is_binary") or data.get("is_directory") or data.get("dedup")):
        return False
    content = data.get("content")
    return (not skill or data.get("success") is True) and isinstance(content, str) and bool(content.strip())


def actual_library(output):
    if not isinstance(output, str):
        return False
    try:
        data = json.loads(output)
    except ValueError:
        # A large list can also reach the stream-json preview limit.
        return output.endswith("...") and re.match(r'^\s*\{"success":\s*true,\s*"skills":\s*\[\s*\{', output) is not None
    return (isinstance(data, dict) and data.get("success") is True and not data.get("error")
            and isinstance(data.get("skills"), list))


def validated_rows(result, modules, nonce, read_files, checked_library, saved, automatic=False):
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
        if (not isinstance(status, str) or not scenario.strip()
                or not isinstance(evidence, list) or not isinstance(names, list)):
            continue
        if not all(isinstance(name, str) and name in saved for name in names):
            continue
        if not all(isinstance(path, str) and os.path.normcase(path) in read_files for path in evidence):
            continue
        if automatic and not all(safe_study_path(path, True) for path in evidence):
            continue
        if status in {"verified", "reviewed"} and checked_library and gaps.strip() and library.strip():
            if module.entry and os.path.normcase(module.entry) not in read_files:
                continue
            sources = {os.path.normcase(path) for path in evidence} - {os.path.normcase(MAP)}
            if automatic:
                sources = {path for path in sources if not HISTORY_PATH.search(Path(path).stem)}
                direct_sources = sources & {os.path.normcase(path) for path in module.refs
                                            if path.split("/", 1)[0].casefold() != CARD_DIRECTORY}
            else:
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


def show_summary(item, outcome, automatic=False):
    status, row = outcome if outcome else ("incomplete", None)
    title = sanitized(item.title)
    if status in COMPLETE:
        reviewed_label = "Изучен по материалам" if automatic else "Изучен по коду"
        label = "Подтверждён" if status == "confirmed" else reviewed_label
        print(f"{label} «{title}». {sanitized(row['scenario'])}")
        evidence = [path for path in row["evidence"] if safe_study_path(path, automatic)]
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
        return False
    prefix = "TIIT_ADVICE " + nonce + " "
    lines = result["text"].rstrip().splitlines()
    proposals = [line[len(prefix):] for line in lines[:-1] if line.startswith(prefix)]
    if len(proposals) != 1:
        return False
    try:
        advice = json.loads(proposals[0])
        helper = Path(__file__).with_name("study-advice.py")
        runpy.run_path(str(helper))["save_advice"](profile, project_id, nonce, advice)
    except (OSError, ValueError, sqlite3.Error, TypeError, KeyError, ImportError, SyntaxError):
        print("Совет по проекту не сохранён.")
        return False
    return True


def study(root, profile, project_id, hermes, provider=None, model=None, force=False, comment=""):
    path = state_path(profile, project_id)
    with project_lock(path):
        previous, learned = read_state(profile, project_id)
        source, modules = plan(root, learned)
        automatic = source == "auto"
        active_ids = {item.id for item in modules}
        queued = [item for item in modules if force or comment or progress_for(item, previous) not in COMPLETE]
        reviewed = {item.id for item in queued}
        reviewed_label = "изучен по материалам" if automatic else "изучен по коду"
        for item in modules:
            if item.id not in reviewed:
                label = "подтверждён" if progress_for(item, previous) == "confirmed" else reviewed_label
                print(f"Пропущен неизменившийся модуль «{sanitized(item.title)}» ({label}).")
        if not queued:
            if previous.keys() - active_ids:
                save(path, [], {}, active_ids)
            print("Изученные модули без изменений. Для полной проверки запустите «Изучить заново».")
            return 3 if any(progress_for(item, previous) == "reviewed" for item in modules) else 0
        print(f"В очереди {len(queued)} из {len(modules)}.", flush=True)
        template = Path(__file__).with_name("prompts").joinpath("study-project.md").read_text(encoding="utf-8-sig")
        batch_size = AUTO_BATCH_SIZE if automatic else len(queued)
        accepted = {}
        read_sources = {}
        advice_candidates = []
        failed = False
        any_reads = False
        save(path, queued, {}, active_ids)
        for offset in range(0, len(queued), batch_size):
            batch = queued[offset:offset + batch_size]
            print(f"Изучение модулей {offset + 1}–{offset + len(batch)} из {len(queued)}. "
                  + ", ".join(sanitized(item.title) for item in batch), flush=True)
            nonce = uuid4().hex
            query = query_for(template, project_id, batch, nonce, comment, root if automatic else None)
            try:
                options = {"automatic": True} if automatic else {}
                result, reads, library_checked, saved = run_hermes(hermes, root, query, provider, model, batch, **options)
            except (OSError, subprocess.SubprocessError):
                result = None
            if not result:
                failed = True
                print("Hermes прервал изучение. Остальные модули сохранены в очереди.", flush=True)
                break
            any_reads = any_reads or bool(reads)
            outcomes = validated_rows(result, batch, nonce, reads, library_checked, saved, automatic)
            accepted.update(outcomes)
            advice_candidates.append((nonce, result, outcomes.keys()))
            if not automatic:
                read_sources.update({key: {reads[os.path.normcase(value)] for value in row["evidence"]}
                                     for key, (status, row) in outcomes.items() if status in COMPLETE})
            elif not reads and any(safe_study_path(ref, True) and Path(ref).suffix.casefold() in AUTO_READABLE_TYPES
                                   for item in batch for ref in item.refs):
                failed = True
                print("Hermes не подтвердил чтение файлов в текущей порции. "
                      "Проверьте доступ к папке и инструмент read_file. Остальные модули сохранены в очереди.", flush=True)
                break

        # Recheck the snapshot after all batches, without rehashing the project for every request.
        current = {item.id: item.fingerprint for item in plan(root, learned)[1]}
        unchanged = {item.id for item in modules if current.get(item.id) == item.fingerprint}
        accepted = {key: outcome for key, outcome in accepted.items() if key in unchanged}
        updated = dict(learned)
        for key, sources in read_sources.items():
            if key in accepted:
                updated[key] = learned.get(key, set()) | sources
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
        for nonce, result, keys in advice_candidates:
            batch_outcomes = {key: accepted[key] for key in keys if key in accepted}
            if store_advice(profile, project_id, nonce, result, batch_outcomes):
                break
        for item in queued:
            show_summary(item, accepted.get(item.id), automatic)
        if not failed and not any_reads and any(item.id not in accepted for item in queued):
            print("Hermes не подтвердил чтение файлов. Проверьте доступ к папке и наличие инструмента "
                  "read_file в настройках Hermes, затем повторите изучение.")
        if failed:
            return 1
        if (len(accepted) < len(queued) or current.keys() != active_ids or unchanged != active_ids
                or any(status == "blocked" for status, _ in accepted.values())):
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
