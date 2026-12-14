#!/usr/bin/env python3
"""Local, explicitly authorized TIIT profile transfer."""

import argparse
from contextlib import ExitStack, closing, contextmanager
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import sqlite3
import stat
import sys
import tempfile
import time
from uuid import uuid4
from zipfile import BadZipFile, ZIP_DEFLATED, ZIP_STORED, ZipFile


MANIFEST = "tiit-transfer.json"
ENCRYPTED = "tiit-private.aesgcm"
FORMAT = "hermes-tiit-transfer"
VERSION = 1
MIB = 1024 * 1024
FILE_LIMIT = 192 * MIB
ARCHIVE_LIMIT = 256 * MIB
PUBLIC_LIMIT = 32 * MIB
PUBLIC_FILE_LIMIT = 2 * MIB
ENTRY_LIMIT = 4096
AUTH = {"auth.json", ".env"}
MEMORY = {"memories/MEMORY.md", "memories/USER.md"}
DATABASES = {"state.db": {"sessions", "messages"}, ".tiit-study-advice.sqlite3": {"advice"}}
GRANTS_FILE = "vault-grants.json"
PRIVATE_FIXED = AUTH | MEMORY | DATABASES.keys() | {"portable-settings.json", "vault.json", GRANTS_FILE}
VAULT_FILE = ".tiit-vault.json"
CONTENT_SUFFIXES = {".md", ".txt", ".yaml", ".yml", ".json", ".toml", ".py", ".ps1", ".sh",
                    ".js", ".ts", ".html", ".css"}
CONFIG_KEYS = {"display": {"language": str}, "memory": {"memory_enabled": bool, "user_profile_enabled": bool},
               "sessions": {"auto_archive": bool, "auto_prune": bool}}
BACKUPS = ".tiit-transfer-backups"
PENDING = ".tiit-transfer-pending"
HEX = re.compile(r"[a-f0-9]{64}\Z")
PRIVATE_PATH = re.compile(r"(?i)(?:\b[A-Z]:[\\/]|\\\\[^\\\s]+\\|/(?:home|Users)/[^\s]+)")
MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,159}\Z")
PROVIDER = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}\Z")
PROVIDER_ENV_PREFIX = (
    r"(?:OPENAI|AZURE_OPENAI|ANTHROPIC|GOOGLE|GEMINI|OPENROUTER|NOUS|HF|HUGGINGFACE|XAI|GROQ|"
    r"DEEPSEEK|KIMI|MOONSHOT|ZAI|QWEN|DASHSCOPE|MINIMAX|MISTRAL|COHERE|CEREBRAS|NVIDIA|"
    r"DEEPINFRA|TOGETHER|FIREWORKS|VENICE|NOVITA|SAMBANOVA|OLLAMA|OPENAI_CODEX|CODEX)"
)
PROVIDER_KEY = re.compile(PROVIDER_ENV_PREFIX + r"_(?:API_KEY|ACCESS_TOKEN|AUTH_TOKEN|OAUTH_TOKEN)\Z")
ENV_LINE = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$")
CREDENTIAL = re.compile(r"[A-Za-z0-9._~+/\-=:]{1,8192}\Z")
ENDPOINT_ENV = re.compile(r"(?:HERMES_)?" + PROVIDER_ENV_PREFIX +
                          r"(?:_(?:PORTAL|INFERENCE|OAUTH))?_(?:BASE_URL|API_URL|API_BASE|ENDPOINT|TOKEN_URL)\Z")
ENDPOINT_FIELD = re.compile(r"(?i)(?:^|_)(?:url|endpoint|host|issuer|path)\Z")
MODEL_ENDPOINTS = {"base_url", "api_base", "inference_base_url"}
MESSAGES = {
    "invalid_request": "Некорректная команда переноса профиля.",
    "invalid_profile": "Требуется установленный собственный профиль tiit.",
    "invalid_archive": "Архив повреждён или содержит неподдерживаемые данные.",
    "authentication": "Пароль неверен или архив был изменён.",
    "auth_route": "Отключите перенос авторизаций или проверьте адрес провайдера в профиле назначения.",
    "vault_conflict": "Отключите доступ к сайту у изменённой записи или восстановите профиль без паролей.",
    "vault_unavailable": "Проверьте доступ к хранилищу в разделе «Пароли» или повторите перенос без паролей.",
    "confirmation": "Подтвердите восстановление после предварительного просмотра этого ZIP.",
    "busy": "Закройте чаты и фоновые сеансы tiit, затем повторите перенос.",
    "conflict": "В библиотеке есть другой навык с таким расположением. Файлы сохранены.",
    "dependency": "В среде Hermes отсутствует компонент переноса.",
    "failed": "Не удалось выполнить перенос профиля.",
    "recovery": "Повторите подтверждённое восстановление из того же ZIP для завершения отката.",
    "exists": "Выберите новое имя файла ZIP.",
}


class TransferError(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


def sha(data):
    return hashlib.sha256(data).hexdigest()


def pack_json(value):
    return json.dumps(value, ensure_ascii=True, separators=(",", ":"), sort_keys=True).encode("ascii")


def safe_path(path):
    path = Path(path).absolute()
    for entry in (path, *path.parents):
        try:
            properties = entry.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(properties.st_mode) or getattr(properties, "st_file_attributes", 0) & 0x400:
            raise TransferError("invalid_archive")
    return path


def read_file(path, limit=FILE_LIMIT):
    path = safe_path(path)
    try:
        properties = path.stat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(properties.st_mode) or properties.st_nlink > 1 or properties.st_size > limit:
        raise TransferError("invalid_archive")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise TransferError("invalid_archive")
    return data


def owned_profile(path):
    try:
        root = safe_path(path)
        marker = read_file(root / "distribution.yaml", MIB)
        if root.name.casefold() == "tiit" and root.is_dir() and marker:
            if re.search(r"""(?m)^name:\s*['"]?tiit['"]?\s*(?:#[^\r\n]*)?$""", marker.decode("utf-8-sig")):
                return root
    except (OSError, UnicodeError, TransferError):
        pass
    raise TransferError("invalid_profile")


def shipped_helper(name, profile):
    helper = safe_path(Path(__file__).absolute().parent / name)
    if profile in helper.parents or not helper.is_file():
        raise TransferError("dependency")
    return runpy.run_path(str(helper))


def public_rules(profile):
    return shipped_helper("experience-data.py", profile)


def vault_helpers(profile):
    return shipped_helper("vault.py", profile)


@contextmanager
def guarded_vault(profile, vault):
    try:
        with vault["vault_lock"](profile):
            yield
    except vault["VaultError"]:
        raise TransferError("vault_unavailable") from None


@contextmanager
def lock_file(path):
    safe_path(path)
    path.parent.mkdir(exist_ok=True, parents=True)
    with path.open("a+b") as stream:
        if stream.tell() == 0:
            stream.write(b" ")
            stream.flush()
        stream.seek(0)
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            raise TransferError("busy") from error
        yield


def live_pid(pid):
    if type(pid) is not int or not 1 <= pid <= 0x7fffffff:
        raise TransferError("busy")
    if os.name == "nt":
        import ctypes
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
        kernel.OpenProcess.restype = wintypes.HANDLE
        kernel.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
        kernel.CloseHandle.argtypes = [wintypes.HANDLE]
        handle = kernel.OpenProcess(0x1000, False, pid)
        if not handle:
            return ctypes.get_last_error() != 87
        try:
            status = wintypes.DWORD()
            return not kernel.GetExitCodeProcess(handle, ctypes.byref(status)) or status.value == 259
        finally:
            kernel.CloseHandle(handle)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def assert_idle(profile):
    try:
        registry = read_file(profile / "runtime" / "active_sessions.json", MIB)
        if registry is not None:
            rows = json.loads(registry)
            rows = rows.get("entries") if isinstance(rows, dict) else rows
            if not isinstance(rows, list) or any(live_pid(row.get("pid")) for row in rows):
                raise TransferError("busy")
        gateway = read_file(profile / "gateway.pid", MIB)
        if gateway is not None:
            row = json.loads(gateway)
            if live_pid(row.get("pid") if isinstance(row, dict) else row):
                raise TransferError("busy")
    except (ValueError, AttributeError) as error:
        raise TransferError("busy") from error


@contextmanager
def idle_profile(profile):
    # Match the one-byte Hermes CLI registry lock while admitting no new CLI session.
    with lock_file(profile / ".tiit-transfer.lock"), lock_file(profile / "runtime" / "active_sessions.lock"):
        assert_idle(profile)
        yield


def db_sidecars(path):
    for suffix in ("-wal", "-shm", "-journal"):
        sidecar = safe_path(path.with_name(path.name + suffix))
        if sidecar.exists() and (not sidecar.is_file() or sidecar.stat().st_size > FILE_LIMIT):
            raise TransferError("invalid_archive")


def bounded_backup(source, destination):
    deadline = time.monotonic() + 2

    def progress(status, remaining, total):
        if time.monotonic() > deadline and status in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
            raise TransferError("busy")

    source.backup(destination, pages=256, progress=progress, sleep=0.02)


def snapshot_db(path):
    db_sidecars(path)
    if not path.exists():
        return None
    if path.stat().st_size > FILE_LIMIT or path.stat().st_nlink > 1 or not path.is_file():
        raise TransferError("invalid_archive")
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as source:
        with closing(sqlite3.connect(":memory:")) as copy:
            bounded_backup(source, copy)
            if copy.execute("PRAGMA page_count").fetchone()[0] * copy.execute("PRAGMA page_size").fetchone()[0] > FILE_LIMIT:
                raise TransferError("invalid_archive")
            encoded = copy.serialize()
    # The in-memory snapshot has no WAL. Normalize SQLite's file-format journal bytes.
    if encoded[18:20] == b"\x02\x02":
        encoded = encoded[:18] + b"\x01\x01" + encoded[20:]
    return encoded


@contextmanager
def restored_db(data, tables):
    try:
        with closing(sqlite3.connect(":memory:")) as connection:
            connection.deserialize(data)
            connection.execute("PRAGMA trusted_schema=OFF")
            found = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if tables - found or connection.execute("PRAGMA quick_check(1)").fetchone() != ("ok",):
                raise TransferError("invalid_archive")
            yield connection
    except (sqlite3.Error, ValueError) as error:
        raise TransferError("invalid_archive") from error


def yaml_runtime():
    try:
        import hermes_yaml as yaml
    except ImportError:
        import yaml
    return yaml


def portable_settings(data):
    yaml = yaml_runtime()
    loaded = yaml.safe_load(data) if data is not None else {}
    if not isinstance(loaded, dict):
        raise TransferError("invalid_profile")
    chosen = {}
    for section, permitted in CONFIG_KEYS.items():
        scope = loaded.get(section)
        if not isinstance(scope, dict):
            continue
        values = {key: scope[key] for key, expected in permitted.items() if type(scope.get(key)) is expected
                  and (expected is not str or re.fullmatch(r"[A-Za-z0-9_-]{1,24}", scope[key]))}
        if values:
            chosen[section] = values
    model = loaded.get("model")
    model = {"default": model} if isinstance(model, str) else model
    if isinstance(model, dict):
        selected = {key: model[key] for key, pattern in (("default", MODEL), ("provider", PROVIDER))
                    if isinstance(model.get(key), str) and pattern.fullmatch(model[key])
                    and not PRIVATE_PATH.search(model[key])}
        if selected:
            chosen["model"] = selected
    return loaded, chosen


def preserve_settings(profile, data):
    yaml = yaml_runtime()
    properties = json.loads(data)
    permitted = portable_settings(data)[1]
    if properties != permitted:
        raise TransferError("invalid_archive")
    original = read_file(profile / "config.yaml", MIB)
    config, existing = portable_settings(original)
    if all(existing.get(section, {}).get(key) == value
           for section, values in permitted.items() for key, value in values.items()):
        return None
    editor = yaml.roundtrip_yaml() if original and hasattr(yaml, "roundtrip_yaml") else None
    if editor:
        config = editor.load(original.decode("utf-8-sig"))
    incoming_provider = permitted.get("model", {}).get("provider")
    old_provider = existing.get("model", {}).get("provider")
    if incoming_provider and incoming_provider != old_provider and isinstance(config.get("model"), dict):
        for field in MODEL_ENDPOINTS | {"api_key", "auth_header"}:
            config["model"].pop(field, None)
    for section, values in permitted.items():
        if section not in config:
            config[section] = {}
        if section == "model" and isinstance(config[section], str):
            config[section] = {"default": config[section]} if config[section] else {}
        if not isinstance(config[section], dict):
            raise TransferError("invalid_profile")
        config[section].update(values)
    if editor:
        formatted = io.StringIO()
        editor.dump(config, formatted)
        return formatted.getvalue().encode("utf-8")
    return yaml.safe_dump(config, allow_unicode=True, sort_keys=False).encode("utf-8")


def public_files(profile):
    rules = public_rules(profile)
    root = safe_path(profile / "skills")
    bundled, hub = rules["parse_skill_metadata"](profile)
    result = {}
    for locator in rules["local_skill_roots"](root):
        directory = safe_path(root / locator)
        if directory.name.casefold() in ((bundled or set()) | (hub or set()) | {"project-start"}):
            continue
        # Fail explicitly for a skill too large to fit, even when the sync reader would omit it.
        read_file(directory / "SKILL.md", PUBLIC_FILE_LIMIT)
        data = rules["read_text"](directory / "SKILL.md")
        name = rules["skill_display_name"](data, directory.name)
        if name is None:
            continue
        available = rules["owned_skill_files"](root, directory, name, bundled, hub)
        if not available:
            continue
        if rules["is_mcp"](locator, available) and (
                not rules["mcp_kind"](locator, available) or rules["read_mcp"](directory) != available):
            raise TransferError("invalid_profile")
        for current, dirs, filenames in os.walk(directory, followlinks=False):
            base = Path(current)
            dirs[:] = [value for value in dirs if not value.startswith(".") and not rules["is_link"](base / value)]
            for filename in filenames:
                path = base / filename
                relative = path.relative_to(directory).as_posix()
                if (rules["safe_rel"](relative) and path.suffix.casefold() in CONTENT_SUFFIXES
                        and filename.casefold() not in rules["SENSITIVE_NAMES"] and not rules["is_link"](path)):
                    read_file(path, PUBLIC_FILE_LIMIT)
        for suffix, text in available.items():
            if len(text.encode("utf-8")) <= PUBLIC_FILE_LIMIT and not PRIVATE_PATH.search(text):
                result[f"skills/{locator}/{suffix}"] = text.encode("utf-8")
    roots = {name.removesuffix("/SKILL.md") for name in result if name.endswith("/SKILL.md")}
    result = {name: data for name, data in result.items() if any(name.startswith(root + "/") for root in roots)}
    check_public(result, rules)
    return result


def check_public(entries, rules):
    roots = set()
    for name, data in entries.items():
        root = name.removesuffix("/SKILL.md")
        if not rules["safe_rel"](name) or not name.startswith("skills/") or len(name.split("/")) < 3:
            raise TransferError("invalid_archive")
        if name.endswith("/SKILL.md"):
            if root.rsplit("/", 1)[-1].casefold() == "project-start":
                raise TransferError("invalid_archive")
            roots.add(root)
        if Path(name).suffix.lower() not in CONTENT_SUFFIXES or Path(name).name.casefold() in rules["SENSITIVE_NAMES"]:
            raise TransferError("invalid_archive")
        text = data.decode("utf-8")
        if "\x00" in text or rules["has_secret"](text) or PRIVATE_PATH.search(text):
            raise TransferError("invalid_archive")
    if sum(map(len, entries.values())) > PUBLIC_LIMIT:
        raise TransferError("invalid_archive")
    indexed = {}
    for name in entries:
        qualifiers = [root for root in roots if name.startswith(root + "/")]
        if len(qualifiers) != 1:
            raise TransferError("invalid_archive")
        indexed.setdefault(qualifiers[0], []).append(name)
    for root, names in indexed.items():
        locator = root.removeprefix("skills/")
        files = {name[len(root) + 1:]: entries[name].decode("utf-8") for name in names}
        if rules["is_mcp"](locator, files) and not rules["mcp_kind"](locator, files):
            raise TransferError("invalid_archive")
    return indexed


def private_files(profile, include_auth, include_vault):
    data = {}
    for name in sorted(MEMORY | DATABASES.keys() | (AUTH if include_auth else set())):
        path = safe_path(profile / name)
        value = snapshot_db(path) if name in DATABASES else read_file(path)
        if value is not None:
            if name == ".env":
                providers = provider_environment(value)
                if providers:
                    data[name] = env_text(providers)
                continue
            if name == "auth.json":
                value = portable_auth(value)
            if name in DATABASES:
                with restored_db(value, DATABASES[name]):
                    pass
            data[name] = value
    _, settings = portable_settings(read_file(profile / "config.yaml", MIB))
    if settings:
        data["portable-settings.json"] = pack_json(settings)
    if include_vault:
        vault = vault_helpers(profile)
        grants = {}
        with guarded_vault(profile, vault):
            entries = vault["transfer_entries"](profile, grants=grants)
            if grants:
                vault["validate_grants"](entries, grants)
                data[GRANTS_FILE] = pack_json(grants)
        if entries:
            data["vault.json"] = pack_json(entries)
    return data


def provider_environment(data):
    values = {}
    for line in data.decode("utf-8-sig").splitlines():
        entry = ENV_LINE.fullmatch(line)
        if entry and PROVIDER_KEY.fullmatch(entry[1]):
            value = entry[2].strip()
            if value.startswith(("'", '"')) and value.endswith(value[0]):
                value = value[1:-1]
            if not CREDENTIAL.fullmatch(value):
                if value:
                    raise TransferError("invalid_archive")
                continue
            values[entry[1]] = value
    return values


def env_text(values):
    return "".join(f"{key}={value}\n" for key, value in sorted(values.items())).encode("utf-8")


def merged_environment(profile, data):
    approved = provider_environment(data)
    if data != env_text(approved):
        raise TransferError("invalid_archive")
    existing = read_file(profile / ".env", 4 * MIB) or b""
    lines = existing.decode("utf-8-sig").splitlines(keepends=True)
    retained = "".join(line for line in lines if not ((match := ENV_LINE.fullmatch(line.strip())) and match[1] in approved))
    if retained and not retained.endswith(("\n", "\r")):
        retained += "\n"
    prefix = b"\xef\xbb\xbf" if existing.startswith(b"\xef\xbb\xbf") else b""
    return prefix + retained.encode("utf-8") + data


def portable_auth(data):
    records = json.loads(data)
    if not isinstance(records, dict):
        raise TransferError("invalid_archive")

    def without_routes(value):
        if isinstance(value, dict):
            return {key: without_routes(item) for key, item in value.items() if not ENDPOINT_FIELD.search(key)}
        if isinstance(value, list):
            return [without_routes(item) for item in value]
        return value

    return pack_json(without_routes(records))


def require_standard_auth_route(profile, changes):
    config_data = changes.get("config.yaml")
    if config_data is None:
        config_data = read_file(profile / "config.yaml", MIB)
    config, settings = portable_settings(config_data)
    model = config.get("model")
    provider = settings.get("model", {}).get("provider")
    if (provider == "custom" or
            isinstance(model, dict) and any(model.get(field) for field in MODEL_ENDPOINTS) or
            any(config.get(field) for field in MODEL_ENDPOINTS)):
        raise TransferError("auth_route")
    custom = config.get("custom_providers")
    if provider and isinstance(custom, list) and any(
        isinstance(entry, dict) and provider in (entry.get("name"), entry.get("id")) for entry in custom
    ):
        raise TransferError("auth_route")
    if provider and isinstance(custom, dict) and provider in custom:
        raise TransferError("auth_route")
    destination = read_file(profile / ".env", 4 * MIB) or b""
    for line in destination.decode("utf-8-sig").splitlines():
        entry = ENV_LINE.fullmatch(line)
        if entry and ENDPOINT_ENV.fullmatch(entry[1]) and entry[2]:
            raise TransferError("auth_route")
    if any(value and ENDPOINT_ENV.fullmatch(key) for key, value in os.environ.items()):
        raise TransferError("auth_route")


def zip_bytes(entries):
    if len(entries) > ENTRY_LIMIT or sum(map(len, entries.values())) > ARCHIVE_LIMIT:
        raise TransferError("invalid_archive")
    output = io.BytesIO()
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
        for name, data in sorted(entries.items()):
            archive.writestr(name, data, compress_type=ZIP_STORED if name == ENCRYPTED else ZIP_DEFLATED)
    encoded = output.getvalue()
    if len(encoded) > ARCHIVE_LIMIT:
        raise TransferError("invalid_archive")
    return encoded


def read_zip(blob, limit=ARCHIVE_LIMIT):
    files, seen = {}, set()
    with ZipFile(io.BytesIO(blob)) as archive:
        infos = archive.infolist()
        if len(infos) > ENTRY_LIMIT or sum(info.file_size for info in infos) > limit:
            raise TransferError("invalid_archive")
        for info in infos:
            name = info.filename
            kind = stat.S_IFMT(info.external_attr >> 16)
            size = (PUBLIC_FILE_LIMIT if name.startswith("skills/") else 16 * 1024 if name == MANIFEST else
                    ARCHIVE_LIMIT if name == ENCRYPTED else FILE_LIMIT)
            if (name != info.orig_filename or not name or len(name) > 240 or name.casefold() in seen or
                    info.is_dir() or kind not in (0, stat.S_IFREG) or info.flag_bits & 1 or info.file_size > size):
                raise TransferError("invalid_archive")
            seen.add(name.casefold())
            files[name] = archive.read(info)
    return files


def public_hash(public):
    return sha(pack_json({name: sha(value) for name, value in public.items()}))


def cipher(password, salt):
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.scrypt import Scrypt
    secret = password.encode("utf-8")
    return AESGCM(Scrypt(salt=salt, length=32, n=2**17, r=8, p=1).derive(secret))


def encrypt_archive(public, private, password, mode):
    header = {"format": FORMAT, "version": VERSION, "mode": mode, "public_sha256": public_hash(public)}
    files = dict(public)
    if mode == "full":
        salt, nonce = os.urandom(16), os.urandom(12)
        header.update(salt=salt.hex(), nonce=nonce.hex())
        files[ENCRYPTED] = cipher(password, salt).encrypt(nonce, zip_bytes(private), pack_json(header))
        if len(files[ENCRYPTED]) > ARCHIVE_LIMIT:
            raise TransferError("invalid_archive")
    files[MANIFEST] = pack_json(header)
    return zip_bytes(files)


def decrypted_archive(blob, password, mode, valid_private):
    outer = read_zip(blob)
    header = json.loads(outer.pop(MANIFEST))
    encrypted = outer.pop(ENCRYPTED, None)
    if (not isinstance(header, dict) or header.get("format") != FORMAT or header.get("version") != VERSION or
            header.get("mode") not in {"skills", "full"} or header.get("public_sha256") != public_hash(outer)):
        raise TransferError("invalid_archive")
    required = {"format", "version", "mode", "public_sha256"}
    if header["mode"] == "full":
        required |= {"salt", "nonce"}
    if set(header) != required or (header["mode"] == "full") != (encrypted is not None):
        raise TransferError("invalid_archive")
    if mode == "skills":
        return outer, {}
    if encrypted is None:
        raise TransferError("invalid_archive")
    salt, nonce = bytes.fromhex(header["salt"]), bytes.fromhex(header["nonce"])
    if len(salt) != 16 or len(nonce) != 12:
        raise TransferError("invalid_archive")
    from cryptography.exceptions import InvalidTag
    try:
        payload = cipher(password, salt).decrypt(nonce, encrypted, pack_json(header))
    except InvalidTag as error:
        raise TransferError("authentication") from error
    private = read_zip(payload)
    if valid_private is not None and set(private) - valid_private:
        raise TransferError("invalid_archive")
    return outer, private


def archive_path(value, profile):
    if not isinstance(value, str) or not value or "\x00" in value:
        raise TransferError("invalid_request")
    path = Path(value)
    if not path.is_absolute() or str(path).startswith(("\\\\", "//")) or path.suffix.casefold() != ".zip":
        raise TransferError("invalid_request")
    path = safe_path(path)
    if profile in path.parents or ".." in path.parts:
        raise TransferError("invalid_request")
    return path


def place(path, data, *, new=False):
    safe_path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".tiit-transfer-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if new and os.name != "nt":
            os.link(temporary, path)
        elif new:
            os.rename(temporary, path)
        else:
            os.replace(temporary, path)
    except FileExistsError as error:
        raise TransferError("exists") from error
    finally:
        Path(temporary).unlink(missing_ok=True)


def public_plan(profile, public, indexed, mode, rules):
    bundled, hub = rules["parse_skill_metadata"](profile)
    protected = (bundled or set()) | (hub or set()) | {"project-start"}
    changes = {}
    for root, names in indexed.items():
        directory = safe_path(profile / root)
        if directory.name.casefold() in protected:
            raise TransferError("conflict")
        for parent in directory.parents:
            if parent == profile / "skills":
                break
            if (parent / "SKILL.md").exists():
                raise TransferError("conflict")
        existing_skill = read_file(directory / "SKILL.md", PUBLIC_FILE_LIMIT)
        if directory.exists() and existing_skill is None:
            if mode == "skills" or any(files or any((Path(folder) / part).is_symlink() for part in dirs)
                                       for folder, dirs, files in os.walk(directory, followlinks=False)):
                raise TransferError("conflict")
        for name in names:
            value = read_file(profile / name, PUBLIC_FILE_LIMIT)
            if value is not None and value.replace(b"\r\n", b"\n") == public[name]:
                continue
            if mode == "skills" and directory.exists():
                raise TransferError("conflict")
            changes[name] = public[name]
    return changes


def unique_object(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise TransferError("invalid_archive")
    return fields


def checked_grants(private, vault):
    """Only the encrypted permission map carries consent. A saved site alone never does."""
    if GRANTS_FILE not in private:
        return None, {}
    try:
        entries = json.loads(private["vault.json"], object_pairs_hook=unique_object)
        grants = json.loads(private[GRANTS_FILE], object_pairs_hook=unique_object)
        if not isinstance(grants, dict) or not grants:
            raise TransferError("invalid_archive")
        vault["validate_grants"](entries, grants)
        return vault["portable_entries"](entries), grants
    except (KeyError, TypeError, ValueError, RecursionError, vault["VaultError"]):
        raise TransferError("invalid_archive") from None


def private_plan(profile, private, include_auth, include_vault, vault, *, summary=None, incoming=None):
    changes = {}
    for name, data in private.items():
        if name == GRANTS_FILE or (name in AUTH and not include_auth):
            continue
        if name == ".env":
            changes[name] = merged_environment(profile, data)
            continue
        if name == "auth.json":
            data = portable_auth(data)
        if name == "portable-settings.json":
            config = preserve_settings(profile, data)
            if config is not None:
                changes["config.yaml"] = config
        elif name == "vault.json":
            if include_vault:
                if incoming is None:
                    try:
                        incoming = vault["portable_entries"](json.loads(data))
                    except vault["VaultError"]:
                        raise TransferError("invalid_archive") from None
                existing = vault["export_entries"](profile)
                known = {entry["id"]: entry for entry in existing}
                combined = dict(known)
                native_ids = vault["native_login_ids"](profile)
                for entry in incoming:
                    # Restoring a ZIP back to its original PC must not shadow a live Hermes login.
                    if entry["id"] in native_ids:
                        if summary is not None:
                            summary["native_preserved"] += 1
                        continue
                    local = known.get(entry["id"])
                    if local and local["native_handle"]:
                        # An import must not replace or revoke an unrelated local permission.
                        linked = {**local, "saved_origin": local.get("saved_origin") or local["origin"]}
                        if any(linked[key] != value for key, value in entry.items() if key != "updated"):
                            raise TransferError("vault_conflict")
                        continue
                    if local and local.get("saved_origin") and not entry.get("saved_origin"):
                        # Older exports did not include the site. Keep the local hint, never permission.
                        entry = {**entry, "saved_origin": local["saved_origin"]}
                    combined[entry["id"]] = {**entry, "origin": "", "native_handle": ""}
                if combined != known:
                    changes[VAULT_FILE] = vault["encode_entries"](list(combined.values()))
        else:
            if name in DATABASES:
                with restored_db(data, DATABASES[name]):
                    pass
            changes[name] = data
    if AUTH & changes.keys():
        require_standard_auth_route(profile, changes)
    return changes


def existing_value(profile, name):
    path = safe_path(profile / name)
    return snapshot_db(path) if name in DATABASES else read_file(path)


def write_value(profile, name, data):
    path = safe_path(profile / name)
    if data is None:
        path.unlink(missing_ok=True)
    elif name in DATABASES:
        db_sidecars(path)
        with restored_db(data, DATABASES[name]) as source:
            with closing(sqlite3.connect(path, timeout=0.2)) as destination:
                bounded_backup(source, destination)
    else:
        place(path, data)


def install_public_roots(profile, changes, indexed):
    """Publish each new skill as a complete directory."""
    for root, names in indexed.items():
        if not any(name in changes for name in names):
            continue
        destination = safe_path(profile / root)
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".tiit-transfer-", dir=destination.parent) as staging:
            ready = Path(staging) / "skill"
            for name in names:
                place(ready / Path(name).relative_to(root), changes[name])
            if destination.exists():
                raise TransferError("conflict")
            ready.rename(destination)


def allowed_restore_name(name, rules):
    return (name in AUTH | MEMORY | DATABASES.keys() | {"config.yaml", VAULT_FILE}
            or name.startswith("skills/") and len(name.split("/")) >= 3 and rules["safe_rel"](name))


def restore_pending(profile, password, archive_id, rules):
    marker = read_file(profile / PENDING, MIB)
    if marker is None:
        return
    record = json.loads(marker)
    if (not isinstance(record, dict) or record.get("archive_id") != archive_id or
            not re.fullmatch(r"[a-f0-9]{32}", record.get("backup", ""))):
        raise TransferError("recovery")
    path = profile / BACKUPS / (record["backup"] + ".zip")
    encoded = read_file(path, ARCHIVE_LIMIT)
    if encoded is None:
        raise TransferError("recovery")
    # The rollback file names and archive identity are authenticated inside the backup.
    _, contents = decrypted_archive(encoded, password, "full", None)
    manifest = json.loads(contents.pop("restore.json"))
    paths, missing = manifest.get("paths"), manifest.get("absent")
    if (manifest.get("archive_id") != archive_id or not isinstance(paths, list) or not isinstance(missing, list)
            or not all(isinstance(name, str) and allowed_restore_name(name, rules) for name in paths)
            or len(paths) != len(set(paths)) or set(missing) & contents.keys()
            or set(missing) | set(contents) != set(paths)):
        raise TransferError("recovery")
    for name in reversed(paths):
        write_value(profile, name, contents.get(name))
    (profile / PENDING).unlink()


def install_full(profile, changes, password, archive_id, rules):
    if not changes:
        return None
    originals = {name: existing_value(profile, name) for name in changes}
    originals = {name: value for name, value in originals.items() if value != changes[name]}
    if not originals:
        return None
    changed = dict((name, changes[name]) for name in originals)
    marker = profile / PENDING
    backup = uuid4().hex
    absent = [name for name, value in originals.items() if value is None]
    contents = {name: value for name, value in originals.items() if value is not None}
    contents["restore.json"] = pack_json({"archive_id": archive_id, "paths": list(changed), "absent": absent})
    place(profile / BACKUPS / (backup + ".zip"), encrypt_archive({}, contents, password, "full"), new=True)
    place(marker, pack_json({"archive_id": archive_id, "backup": backup}), new=True)
    applied = []
    try:
        for name, data in changed.items():
            if existing_value(profile, name) != originals[name]:
                raise TransferError("busy")
            applied.append(name)
            write_value(profile, name, data)
        marker.unlink()
    except BaseException:
        try:
            for name in reversed(applied):
                write_value(profile, name, originals[name])
            marker.unlink()
        except Exception as error:
            raise TransferError("recovery") from error
        raise
    return backup


def describe(action, mode, blob, public, private):
    groups = []
    for label, selected in (("skills", bool(public)), ("settings", "portable-settings.json" in private),
                            ("history", "state.db" in private), ("memory", bool(MEMORY & private.keys())),
                            ("advice", ".tiit-study-advice.sqlite3" in private),
                            ("auth", bool(AUTH & private.keys())), ("vault", "vault.json" in private)):
        if selected:
            groups.append(label)
    return {"ok": True, "action": action, "mode": mode, "archive_id": sha(blob), "groups": groups,
            "files": len(public) + len(private), "bytes": sum(map(len, public.values())) + sum(map(len, private.values())),
            "includes_auth": "auth" in groups, "includes_vault": "vault" in groups}


def transfer(profile, request):
    action = request.get("action")
    if isinstance(action, str) and action.startswith("vault-"):
        return vault_helpers(profile)["handle_request"](profile, {**request, "action": action[6:]})
    mode = request.get("mode")
    if action not in {"export", "preview", "import"} or mode not in {"skills", "full"}:
        raise TransferError("invalid_request")
    path = archive_path(request.get("path"), profile)
    pending_path = profile / PENDING
    password = request.get("password", "")
    if mode == "full" and (not isinstance(password, str) or not 1 <= len(password) <= 512):
        raise TransferError("invalid_request")
    include_auth = mode == "full" and request.get("include_auth") is True
    include_vault = mode == "full" and request.get("include_vault") is True
    restore_grants = request.get("restore_grants", False)
    if type(restore_grants) is not bool or (restore_grants and (action != "import" or not include_vault)):
        raise TransferError("invalid_request")
    if action == "export":
        if path.exists():
            raise TransferError("exists")
        with idle_profile(profile):
            if os.path.lexists(pending_path):
                raise TransferError("recovery")
            public = public_files(profile)
            private = private_files(profile, include_auth, include_vault) if mode == "full" else {}
            blob = encrypt_archive(public, private, password, mode)
            read_zip(blob)
            place(path, blob, new=True)
        return describe(action, mode, blob, public, private)

    blob = read_file(path, ARCHIVE_LIMIT)
    if blob is None:
        raise TransferError("invalid_archive")
    archive_id = sha(blob)
    if action == "import" and (request.get("confirm") is not True or request.get("archive_id") != archive_id):
        raise TransferError("confirmation")
    public, private = decrypted_archive(blob, password, mode, PRIVATE_FIXED)
    rules = public_rules(profile)
    indexed = check_public(public, rules)
    response = describe(action, mode, blob, public, private)
    vault = vault_helpers(profile) if GRANTS_FILE in private or include_vault else {}
    incoming, grants = checked_grants(private, vault)
    response["grant_count"] = len(grants)
    if action == "preview":
        return response
    if restore_grants and not grants:
        raise TransferError("invalid_request")
    response.update(native_preserved=0, grants_restored=0, grants_existing=0, grants_failed=0)
    with idle_profile(profile), ExitStack() as locks:
        recovery_pending = os.path.lexists(pending_path)
        if recovery_pending and mode != "full":
            raise TransferError("recovery")
        if include_vault or recovery_pending:
            locks.enter_context(guarded_vault(profile, vault or vault_helpers(profile)))
        if recovery_pending:
            restore_pending(profile, password, archive_id, rules)
        changes = public_plan(profile, public, indexed, mode, rules)
        if mode == "skills":
            install_public_roots(profile, changes, indexed)
            response["backup"] = None
        else:
            changes.update(private_plan(profile, private, include_auth, include_vault, vault, summary=response,
                                        incoming=incoming))
            response["backup"] = install_full(profile, changes, password, archive_id, rules)
            if restore_grants:
                # Only after commit. An unavailable native store cannot undo an imported profile.
                try:
                    counts = vault["restore_grants"](profile, incoming, grants)
                    for key in ("grants_restored", "grants_existing", "grants_failed"):
                        response[key] = counts[key]
                except Exception:
                    response.update(grants_restored=0, grants_existing=0, grants_failed=len(grants))
    return response


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True)
    args = parser.parse_args()
    try:
        payload = sys.stdin.buffer.read(MIB + 1)
        if len(payload) > MIB:
            raise TransferError("invalid_request")
        request = json.loads(payload.decode("utf-8-sig"))
        if not isinstance(request, dict):
            raise TransferError("invalid_request")
        result = transfer(owned_profile(args.profile), request)
    except TransferError as error:
        result = {"ok": False, "error": error.code, "message": MESSAGES[error.code]}
    except (KeyError, ValueError, TypeError, UnicodeError, BadZipFile, RuntimeError):
        result = {"ok": False, "error": "invalid_archive", "message": MESSAGES["invalid_archive"]}
    except ImportError:
        result = {"ok": False, "error": "dependency", "message": MESSAGES["dependency"]}
    except Exception:
        result = {"ok": False, "error": "failed", "message": MESSAGES["failed"]}
    print(pack_json(result).decode("ascii"))
    return 0 if result.get("ok") is True else 1


if __name__ == "__main__":
    sys.exit(main())
