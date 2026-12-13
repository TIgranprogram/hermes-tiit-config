"""TIIT secrets protected by Windows DPAPI and local Hermes website logins."""
import base64
import ctypes
import hashlib
import hmac
import ipaddress
import json
import os
import re
import runpy
import stat
import tempfile
from contextlib import contextmanager
from ctypes import wintypes
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4


VAULT_FILENAME = ".tiit-vault.json"
VAULT_LOCK_FILENAME = ".tiit-vault.lock"
MAX_VAULT_BYTES = 4 * 1024 * 1024
MAX_ENTRIES = 1024
SECRET_LIMIT = 65536
ENTRY_ID = re.compile(r"[0-9a-f]{32}")
TEXT_FIELDS = {"label": 140, "username": 320, "notes": 1000, "secret": SECRET_LIMIT}
ENTRY_FIELDS = {"id", "updated", *TEXT_FIELDS}
LOCAL_FIELDS = {"origin", "native_handle"}
NATIVE_HANDLE = re.compile(r"vault_[0-9a-f]{12}")
HTTPS = re.compile(r"https://([A-Za-z0-9.-]{1,253}|\[[A-Fa-f0-9:.]{2,45}\])(?::([1-9][0-9]{0,4}))?/?",
                   re.ASCII | re.IGNORECASE)
HOST_PART = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
BAD_ORIGIN = "Укажите HTTPS-адрес сайта без пути, например https://example.com."
DPAPI_ENTROPY = b"Hermes TIIT manual vault v1"
PAYLOAD_HEADER = b"TIIT-Vault\0\x01"


class VaultError(ValueError):
    """A message safe to display in a local settings window."""


class _Blob(ctypes.Structure):
    _fields_ = [("size", wintypes.DWORD), ("data", ctypes.POINTER(ctypes.c_ubyte))]


def _dpapi(data, *, protect):
    if os.name != "nt":
        raise VaultError("Локальный сейф доступен только в Windows.")
    crypt = ctypes.WinDLL("crypt32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    pointer = ctypes.POINTER(_Blob)
    crypt.CryptProtectData.argtypes = (pointer, wintypes.LPCWSTR, pointer, ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, pointer)
    crypt.CryptProtectData.restype = wintypes.BOOL
    crypt.CryptUnprotectData.argtypes = (pointer, ctypes.c_void_p, pointer, ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, pointer)
    crypt.CryptUnprotectData.restype = wintypes.BOOL
    kernel.LocalFree.argtypes = (ctypes.c_void_p,)
    kernel.LocalFree.restype = ctypes.c_void_p
    source_buffer = (ctypes.c_ubyte * len(data)).from_buffer_copy(data)
    entropy_buffer = (ctypes.c_ubyte * len(DPAPI_ENTROPY)).from_buffer_copy(DPAPI_ENTROPY)
    source = _Blob(len(source_buffer), source_buffer)
    entropy = _Blob(len(entropy_buffer), entropy_buffer)
    result = _Blob()
    operation = crypt.CryptProtectData if protect else crypt.CryptUnprotectData
    try:
        # UI forbidden, with CurrentUser scope (no CRYPTPROTECT_LOCAL_MACHINE flag).
        if not operation(ctypes.byref(source), None, ctypes.byref(entropy), None, None, 1, ctypes.byref(result)):
            raise VaultError("Windows не смог открыть или защитить записи сейфа для текущего пользователя.")
        return ctypes.string_at(result.data, result.size)
    finally:
        ctypes.memset(source_buffer, 0, len(source_buffer))
        if result.data:
            if not protect:
                ctypes.memset(result.data, 0, result.size)
            kernel.LocalFree(result.data)


def _safe_profile(profile):
    profile = Path(profile)
    if not profile.is_absolute() or ".." in profile.parts or (os.name == "nt" and profile.drive.startswith("\\\\")):
        raise VaultError("Папка профиля недоступна.")
    for parent in (*reversed(profile.parents), profile):
        try:
            info = parent.lstat()
        except FileNotFoundError as exc:
            raise VaultError("Папка профиля недоступна.") from exc
        if not stat.S_ISDIR(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            raise VaultError("Папка профиля должна быть локальным каталогом без ссылок.")
    return profile


def _safe_file(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or getattr(info, "st_file_attributes", 0) & 0x400:
        raise VaultError("Файл сейфа имеет неподдерживаемое расположение.")
    return True


def _field(key, value):
    if (not isinstance(value, str) or len(value) > TEXT_FIELDS[key] or "\0" in value
            or any(0xD800 <= ord(char) <= 0xDFFF for char in value)):
        raise VaultError("Проверьте заполнение и длину полей записи.")
    if key != "secret":
        if any(ord(char) < 32 or ord(char) == 127 for char in value):
            raise VaultError("Название, имя пользователя и примечание должны быть однострочными.")
        value = value.strip()
    if key in ("label", "secret") and not value:
        raise VaultError("Укажите название и секрет.")
    return value


def _origin(value):
    """Only an exact browser origin, never a pattern or a link to a sign-in page."""
    if value == "":
        return ""
    match = HTTPS.fullmatch(value) if isinstance(value, str) else None
    if not match or int(match[2] or 443) > 65535:
        raise VaultError(BAD_ORIGIN)
    host = match[1].lower()
    try:
        if host.startswith("["):
            host = f"[{ipaddress.IPv6Address(host[1:-1])}]"
        elif re.fullmatch(r"(?:[0-9]+|0x[a-f0-9]*)", host.rsplit(".", 1)[-1]):
            # Reject alternate numeric IP spellings that browsers might reinterpret.
            host = str(ipaddress.IPv4Address(host))
        elif not all(HOST_PART.fullmatch(part) for part in host.split(".")):
            raise ValueError
    except ValueError:
        raise VaultError(BAD_ORIGIN) from None
    return "https://" + host + (f":{match[2]}" if match[2] not in (None, "443") else "")


def _saved_origin(value):
    """A display hint, never an authorization. HTTP logins stay inactive."""
    if isinstance(value, str) and value.startswith("http://"):
        # Validate the host as strictly as HTTPS, retaining the HTTP port.
        candidate = "https://" + value[7:]
        match = HTTPS.fullmatch(candidate)
        _origin(candidate)
        port = match[2]
        return "http://" + match[1].lower() + (f":{port}" if port not in (None, "80") else "")
    return _origin(value)


def _validated_entries(entries):
    if not isinstance(entries, list) or len(entries) > MAX_ENTRIES:
        raise VaultError("Неверный формат или размер сейфа.")
    ids = set()
    result = []
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) - {"saved_origin"} not in (ENTRY_FIELDS, ENTRY_FIELDS | LOCAL_FIELDS):
            raise VaultError("В сейфе обнаружена запись неверного формата.")
        entry_id, updated = entry["id"], entry["updated"]
        if not isinstance(entry_id, str) or not ENTRY_ID.fullmatch(entry_id) or entry_id in ids:
            raise VaultError("В сейфе обнаружен неверный идентификатор записи.")
        if not isinstance(updated, str) or len(updated) > 40:
            raise VaultError("В сейфе обнаружена неверная дата записи.")
        try:
            if datetime.fromisoformat(updated).tzinfo is None:
                raise ValueError()
        except ValueError as exc:
            raise VaultError("В сейфе обнаружена неверная дата записи.") from exc
        ids.add(entry_id)
        fields = {key: _field(key, entry[key]) for key in TEXT_FIELDS}
        origin = _origin(entry.get("origin", ""))
        handle = entry.get("native_handle", "")
        if (not isinstance(handle, str) or (handle and not NATIVE_HANDLE.fullmatch(handle))
                or bool(handle) != bool(origin) or (origin and not fields["username"])):
            raise VaultError("Неверная привязка сайта в сейфе.")
        row = {"id": entry_id, "updated": updated, **fields, "origin": origin, "native_handle": handle}
        saved = _saved_origin(entry.get("saved_origin", ""))
        if saved and not origin:
            row["saved_origin"] = saved
        result.append(row)
    return result


def portable_entries(entries):
    """Never transfer authorizations or native handles, even from a crafted archive."""
    return [{key: value for key, value in entry.items() if key not in LOCAL_FIELDS}
            for entry in _validated_entries(entries)]


def _native_rows(profile, local=(), *, transfer=False):
    profile = _safe_profile(profile)
    try:
        info = (profile / "vault").lstat()
    except FileNotFoundError:
        return []
    except OSError:
        raise VaultError("Не удалось прочитать записи Hermes.") from None
    if not stat.S_ISDIR(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
        raise VaultError("Не удалось прочитать записи Hermes.")
    linked = {entry["native_handle"] for entry in local if entry["native_handle"]}
    return _native(profile, "transfer_logins" if transfer else "list_logins", linked)


def native_login_ids(profile):
    """Only identities are needed to preserve the recipient's existing logins."""
    return {row["id"] for row in _native_rows(profile)}


def transfer_entries(profile, *, grants=None):
    """Build the in-memory password section of an explicitly authorized full ZIP."""
    if grants is not None and (not isinstance(grants, dict) or grants):
        raise VaultError("Неверный список разрешений.")
    local = export_entries(profile)
    # With grants requested, verify active panel links against the very same
    # snapshot as native logins. A stale handle or saved_origin is not consent.
    native = _native_rows(profile, local if grants is None else (), transfer=True)
    handles = {row["native_handle"] for row in local if row["native_handle"]}
    active = {row["native_handle"]: row for row in native}
    allowed = {}
    portable = []
    for row in local + [row for row in native if row["native_handle"] not in handles]:
        item = {key: value for key, value in row.items() if key not in LOCAL_FIELDS}
        if row["origin"]:
            item["saved_origin"] = row["origin"]
            linked = active.get(row["native_handle"])
            if (grants is not None and row["origin"].startswith("https://") and linked
                    and all(row[key] == linked[key] for key in ("origin", "label", "username", "secret"))):
                allowed[row["id"]] = row["origin"]
        portable.append(item)
    result = portable_entries(portable)
    if grants is not None:
        validate_grants(result, allowed)
        grants.update(allowed)
    return result


def validate_grants(entries, grants):
    """Reject the entire grant set before import if any binding is ambiguous."""
    if not isinstance(grants, dict) or len(grants) > MAX_ENTRIES:
        raise VaultError("Неверный список разрешений.")
    validated = portable_entries(entries)
    if validated != entries:
        raise VaultError("Неверные поля записей разрешений.")
    by_id = {row["id"]: row for row in validated}
    for entry_id, origin in grants.items():
        row = by_id.get(entry_id)
        if (not row or not row["username"] or not origin or _origin(origin) != origin
                or row.get("saved_origin") != origin):
            raise VaultError("Разрешение не соответствует сохранённому логину.")


def restore_grants(profile, entries, grants):
    """Called with the vault lock held after a confirmed full import has committed."""
    validate_grants(entries, grants)
    counts = dict(grants_restored=0, grants_existing=0, grants_failed=0)
    if not grants:
        return counts
    try:
        local = export_entries(profile)
        native = _native_rows(profile)
    except (VaultError, OSError):
        counts["grants_failed"] = len(grants)
        return counts
    installed = {row["id"]: row for row in local}
    originals = {row["id"]: row for row in native}
    handles = {row["native_handle"]: row for row in native}
    accounts = {(row["origin"], row["username"]) for row in native}
    for source in entries:
        entry_id = source["id"]
        if entry_id not in grants:
            continue
        origin = grants[entry_id]
        current = installed.get(entry_id)
        # A returning native login or a previously restored link remains owned
        # by this PC. Never replace its password or attach a foreign handle.
        existing = originals.get(entry_id)
        if existing is not None or (current and current["native_handle"]):
            if existing is None:
                existing = handles.get(current["native_handle"])
            matches = existing and existing["origin"] == origin and all(
                source[key] == existing[key] for key in ("username", "label"))
            counts["grants_existing" if matches else "grants_failed"] += 1
            continue
        account = (origin, source["username"])
        if (not current or account in accounts or current != {**source, "origin": "", "native_handle": ""}):
            counts["grants_failed"] += 1
            continue
        # _set_entry rolls back a native publication if DPAPI persistence fails.
        # Keep the previous in-memory row too, so later saves cannot resurrect it.
        previous = current.copy()
        try:
            _set_entry(profile, local, current, {"origin": origin})
        except (VaultError, OSError, ValueError, TypeError):
            current.clear()
            current.update(previous)
            counts["grants_failed"] += 1
            continue
        accounts.add(account)
        counts["grants_restored"] += 1
    return counts


def encode_entries(entries):
    """Protect imported entries for this Windows user before any bytes reach disk."""
    plain = json.dumps(_validated_entries(entries), ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(plain) > MAX_VAULT_BYTES // 2:
        raise VaultError("Сейф превышает допустимый размер.")
    protected = _dpapi(PAYLOAD_HEADER + hashlib.sha256(plain).digest() + plain, protect=True)
    package = {"version": 1, "dpapi": base64.b64encode(protected).decode("ascii")}
    return json.dumps(package, separators=(",", ":")).encode("ascii") + b"\n"


def export_entries(profile):
    """Read entries in memory for an already authorized encrypted transfer."""
    path = _safe_profile(profile) / VAULT_FILENAME
    if not _safe_file(path):
        return []
    with path.open("rb") as stream:
        raw = stream.read(MAX_VAULT_BYTES + 1)
    if len(raw) > MAX_VAULT_BYTES:
        raise VaultError("Сейф превышает допустимый размер.")
    try:
        package = json.loads(raw)
        if not isinstance(package, dict) or set(package) != {"version", "dpapi"} or type(package["version"]) is not int or package["version"] != 1:
            raise ValueError()
        protected = base64.b64decode(package["dpapi"], validate=True)
        payload = _dpapi(protected, protect=False)
        offset = len(PAYLOAD_HEADER)
        integrity, plain = payload[offset:offset + 32], payload[offset + 32:]
        if not payload.startswith(PAYLOAD_HEADER) or not hmac.compare_digest(integrity, hashlib.sha256(plain).digest()):
            raise ValueError()
        entries = json.loads(plain)
    except VaultError:
        raise
    except (ValueError, TypeError, RecursionError) as exc:
        raise VaultError("Не удалось проверить целостность локального сейфа.") from exc
    return _validated_entries(entries)


@contextmanager
def vault_lock(profile):
    """Share the same local lock between archive import and vault changes."""
    path = _safe_profile(profile) / VAULT_LOCK_FILENAME
    _safe_file(path)
    with path.open("a+b") as stream:
        _safe_file(path)
        stream.seek(0)
        if os.name == "nt":
            import msvcrt

            msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
            try:
                yield
            finally:
                stream.seek(0)
                msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            import fcntl

            fcntl.flock(stream, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(stream, fcntl.LOCK_UN)


def _write_entries(profile, entries):
    target = profile / VAULT_FILENAME
    _safe_file(target)
    encrypted = encode_entries(entries)
    with tempfile.NamedTemporaryFile(dir=profile, prefix=".tiit-vault-", suffix=".tmp", delete=False) as temp:
        staged = Path(temp.name)
        try:
            temp.write(encrypted)
            temp.flush()
            os.fsync(temp.fileno())
            temp.close()
            _safe_file(target)
            staged.replace(target)
        finally:
            temp.close()
            staged.unlink(missing_ok=True)


def _public_entry(entry):
    return {key: value for key, value in entry.items() if key not in ("secret", "native_handle")}


def _lookup(entries, entry_id):
    if not isinstance(entry_id, str) or not ENTRY_ID.fullmatch(entry_id):
        raise VaultError("Выберите запись сейфа.")
    match = next((entry for entry in entries if entry["id"] == entry_id), None)
    if match is None:
        raise VaultError("Запись уже отсутствует. Перечитайте список.")
    return match


def _show_secret(secret):
    """Display a selected secret in this process, with no clipboard or stdout path."""
    if os.name != "nt":
        raise VaultError("Просмотр секрета доступен только в Windows.")
    user = ctypes.WinDLL("user32", use_last_error=True)
    controls = ctypes.WinDLL("comctl32", use_last_error=True)
    window_proc = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, wintypes.HWND, wintypes.UINT, wintypes.WPARAM,
                                    wintypes.LPARAM, ctypes.c_size_t, ctypes.c_size_t)
    api = (
        (user.CreateWindowExW, wintypes.HWND, (wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
         ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, ctypes.c_void_p)),
        (user.SetTimer, ctypes.c_size_t, (wintypes.HWND, ctypes.c_size_t, wintypes.UINT, ctypes.c_void_p)),
        (user.KillTimer, wintypes.BOOL, (wintypes.HWND, ctypes.c_size_t)),
        (user.ShowWindow, wintypes.BOOL, (wintypes.HWND, ctypes.c_int)),
        (user.DestroyWindow, wintypes.BOOL, (wintypes.HWND,)),
        (user.IsWindow, wintypes.BOOL, (wintypes.HWND,)),
        (user.PostQuitMessage, None, (ctypes.c_int,)),
        (user.GetSystemMetrics, ctypes.c_int, (ctypes.c_int,)),
        (user.GetKeyState, ctypes.c_short, (ctypes.c_int,)),
        (user.GetMessageW, ctypes.c_int, (ctypes.POINTER(wintypes.MSG), wintypes.HWND, wintypes.UINT, wintypes.UINT)),
        (user.TranslateMessage, wintypes.BOOL, (ctypes.POINTER(wintypes.MSG),)),
        (user.DispatchMessageW, ctypes.c_ssize_t, (ctypes.POINTER(wintypes.MSG),)),
        (controls.SetWindowSubclass, wintypes.BOOL, (wintypes.HWND, window_proc, ctypes.c_size_t, ctypes.c_size_t)),
        (controls.RemoveWindowSubclass, wintypes.BOOL, (wintypes.HWND, window_proc, ctypes.c_size_t)),
        (controls.DefSubclassProc, ctypes.c_ssize_t, (wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)),
    )
    for function, returns, args in api:
        function.restype = returns
        function.argtypes = args

    caption = "Секрет Hermes TIIT"
    width, height = 650, 305
    left = max((user.GetSystemMetrics(0) - width) // 2, 0)
    top = max((user.GetSystemMetrics(1) - height) // 2, 0)
    ws_caption, ws_sysmenu = 0x00C00000, 0x00080000
    ws_ex_topmost, ws_ex_toolwindow = 0x08, 0x80
    hwnd = user.CreateWindowExW(ws_ex_topmost | ws_ex_toolwindow, "STATIC", caption, ws_caption | ws_sysmenu,
                               left, top, width, height, None, None, None, None)
    if not hwnd:
        raise VaultError("Не удалось открыть локальное окно просмотра.")
    wm_close, wm_command, wm_timer, wm_ncdestroy = 0x0010, 0x0111, 0x0113, 0x0082
    wm_keydown, wm_char, wm_contextmenu = 0x0100, 0x0102, 0x007B
    clipboard_messages = {0x0300, 0x0301, 0x0302, wm_contextmenu}

    @window_proc
    def handler(window, message, wp, lp, subclass_id, _):
        if window == hwnd and (message in (wm_close, wm_timer) or (message == wm_command and wp & 0xFFFF == 1)):
            user.DestroyWindow(window)
            user.PostQuitMessage(0)
            return 0
        if message == wm_ncdestroy:
            controls.RemoveWindowSubclass(window, handler, subclass_id)
        elif window != hwnd:
            if message in clipboard_messages or (message == wm_char and wp in (3, 22, 24)):
                return 0
            if message == wm_keydown and wp in (0x2D, 0x43, 0x56, 0x58) and user.GetKeyState(0x11) < 0:
                return 0
        return controls.DefSubclassProc(window, message, wp, lp)

    timer = 0
    try:
        if not controls.SetWindowSubclass(hwnd, handler, 1, 0):
            raise VaultError("Не удалось подготовить локальное окно просмотра.")
        ws_child_visible = 0x50000000
        ws_vscroll, ws_border, es_multiline, es_readonly = 0x00200000, 0x00800000, 0x0004, 0x0800
        label = user.CreateWindowExW(0, "STATIC", "Выбранная запись видна 15 секунд.", ws_child_visible,
                                    15, 15, 610, 28, hwnd, None, None, None)
        edit = user.CreateWindowExW(0, "EDIT", "", ws_child_visible | ws_vscroll | ws_border | es_multiline | es_readonly,
                                    15, 49, 610, 165, hwnd, None, None, None)
        button = user.CreateWindowExW(0, "BUTTON", "Скрыть", ws_child_visible,
                                      500, 225, 125, 32, hwnd, 1, None, None)
        if not label or not edit or not button or not controls.SetWindowSubclass(edit, handler, 2, 0):
            raise VaultError("Не удалось подготовить локальное окно просмотра.")
        user.SetWindowTextW.argtypes = (wintypes.HWND, wintypes.LPCWSTR)
        user.SetWindowTextW.restype = wintypes.BOOL
        timer = user.SetTimer(hwnd, 1, 15000, None)
        if not timer or not user.SetWindowTextW(edit, secret.replace("\r\n", "\n").replace("\n", "\r\n")):
            raise VaultError("Не удалось показать выбранную запись.")
        user.ShowWindow(hwnd, 5)
        message = wintypes.MSG()
        while (result := user.GetMessageW(ctypes.byref(message), None, 0, 0)) > 0:
            user.TranslateMessage(ctypes.byref(message))
            user.DispatchMessageW(ctypes.byref(message))
        if result < 0:
            raise VaultError("Не удалось просмотреть выбранную запись.")
    finally:
        if user.IsWindow(hwnd):
            if timer:
                user.KillTimer(hwnd, timer)
            user.DestroyWindow(hwnd)


def _native(profile, operation, entry):
    # Do not discover code via the user's project, PATH or the imported profile.
    try:
        helper = Path(__file__).absolute().with_name("tiit-browser-login.py")
        if profile in helper.parents or not _safe_file(helper):
            raise RuntimeError
        return runpy.run_path(str(helper))[operation](profile, entry)
    except Exception:
        if operation == "delete_login":
            raise VaultError("Не удалось удалить запись Hermes.") from None
        if operation in ("list_logins", "transfer_logins"):
            raise VaultError("Не удалось прочитать записи Hermes.") from None
        if operation == "revoke":
            raise VaultError("Не удалось отозвать доступ к сайту в Hermes. Запись сохранена. Повторите отключение.") from None
        raise VaultError("Не удалось подключить сайт в Hermes. Проверьте хранилище Hermes и повторите сохранение.") from None


def _set_entry(profile, entries, entry, updates):
    candidate = {**entry, **updates, "updated": datetime.now(timezone.utc).isoformat()}
    if candidate["origin"] and not candidate["username"]:
        raise VaultError("Укажите логин для входа на сайт.")
    if entry["native_handle"]:
        # Revoke before changing the site or the password. Never restore a revoked
        # login automatically if another step fails.
        _native(profile, "revoke", entry)
        entry.update(origin="", native_handle="")
        _write_entries(profile, entries)
    candidate["native_handle"] = ""
    if candidate["origin"]:
        candidate.pop("saved_origin", None)
        candidate["native_handle"] = _native(profile, "publish", candidate)
    entry.clear()
    entry.update(candidate)
    try:
        _write_entries(profile, entries)
    except Exception:
        if candidate["origin"]:
            try:
                _native(profile, "revoke", candidate)
            except VaultError:
                raise VaultError("Проверьте доступ к сайту в Hermes. Изменение не завершено.") from None
        raise


def handle_request(profile, request):
    """A narrow local UI contract. Secret display stays within this process."""
    try:
        if not isinstance(request, dict):
            raise VaultError("Неверная команда сейфа.")
        action = request.get("action")
        if action not in ("list", "create", "update", "delete", "reveal"):
            raise VaultError("Неверная команда сейфа.")
        allowed = {"action"}
        if action in ("reveal", "update", "delete"):
            allowed.add("id")
        if action in ("create", "update"):
            allowed.update(TEXT_FIELDS)
            allowed.add("origin")
        if set(request) - allowed:
            raise VaultError("Неизвестные поля команды сейфа.")
        profile = _safe_profile(profile)
        if action == "list":
            local = export_entries(profile)
            data = {"ok": True, "entries": [_public_entry(entry) for entry in local]}
            try:
                rows = _native_rows(profile, local)
            except VaultError:
                data["native_unavailable"] = True
            else:
                data["entries"].extend(dict(_public_entry(row), native_only=True) for row in rows)
            return data
        if action == "reveal":
            entry = _lookup(export_entries(profile), request.get("id"))
            _show_secret(entry["secret"])
            return {"ok": True}
        updates = {key: _field(key, request[key]) for key in TEXT_FIELDS if key in request}
        if "origin" in request:
            updates["origin"] = _origin(request["origin"])
        if action == "create" and not {"label", "secret"}.issubset(updates):
            raise VaultError("Укажите название и секрет.")
        if action == "update" and not updates:
            raise VaultError("Укажите поля, которые нужно обновить.")
        with vault_lock(profile):
            entries = export_entries(profile)
            if action == "create":
                entry = {"id": uuid4().hex, "username": "", "notes": "", "origin": "", "native_handle": ""}
                entries.append(entry)
            elif action == "delete" and not any(item["id"] == request.get("id") for item in entries):
                try:
                    row = _lookup(_native_rows(profile, entries), request.get("id"))
                    _native(profile, "delete_login", row)
                except VaultError:
                    raise VaultError("Не удалось удалить запись Hermes.") from None
                return {"ok": True}
            else:
                entry = _lookup(entries, request.get("id"))
            if action == "delete":
                if entry["native_handle"]:
                    _native(profile, "revoke", entry)
                entries.remove(entry)
                _write_entries(profile, entries)
                return {"ok": True}
            _set_entry(profile, entries, entry, updates)
            return {"ok": True, "entry": _public_entry(entry)}
    except VaultError as exc:
        return {"ok": False, "error": str(exc)}
    except (OSError, TypeError, ValueError):
        return {"ok": False, "error": "Не удалось прочитать или изменить локальный сейф."}
