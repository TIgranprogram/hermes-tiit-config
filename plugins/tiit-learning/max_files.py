"""Save one explicitly requested MAX attachment. No URL handling or file launching."""

import codecs
import ctypes
import math
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import tempfile
import time
import unicodedata
import uuid
import zipfile


MAX_BYTES = 25 * 1024 * 1024
OFFICE = {"docx": "word/document.xml", "xlsx": "xl/workbook.xml", "pptx": "ppt/presentation.xml"}
FORMATS = {"pdf", "txt", "png", "jpg", "jpeg", "gif", "webp", *OFFICE}
UNSAFE_SUFFIX = re.compile(
    r"\.(?:exe|scr|com|msi|msix|bat|cmd|ps1|vbs|js|hta|lnk|url|pif|reg|html?|dll|iso|zip)\s*\.", re.I
)


def _format(name):
    if (not isinstance(name, str) or not 1 <= len(name) <= 120 or name != name.strip()
            or name.startswith(".") or ".." in name
            or not all(c in " ._()-+,[]№«»–—" or (c.isalnum() and unicodedata.normalize("NFKC", c) == c)
                       for c in name)
            or re.match(r"^(?:con|prn|aux|nul|com\d|lpt\d)\s*\.", name, re.I) or UNSAFE_SUFFIX.search(name)):
        raise ValueError("unsafe_name")
    stem, _, suffix = name.rpartition(".")
    if not stem.strip() or suffix.lower() not in FORMATS:
        raise ValueError("unsupported_format")
    return suffix.lower()


def _downloads():
    """Use FOLDERID_Downloads without creating a missing or redirected network folder."""
    if os.name != "nt":
        raise OSError("windows_required")
    folder = uuid.UUID("374DE290-123F-4565-9164-39C4925E467B")
    guid = (ctypes.c_ubyte * 16).from_buffer_copy(folder.bytes_le)
    raw = ctypes.c_wchar_p()
    shell = ctypes.WinDLL("shell32")
    try:
        if shell.SHGetKnownFolderPath(ctypes.byref(guid), 0x4000, None, ctypes.byref(raw)) or not raw.value:
            raise OSError("downloads_unavailable")
        path = Path(raw.value)
    finally:
        ctypes.WinDLL("ole32").CoTaskMemFree(raw)
    if not re.fullmatch("[A-Za-z]:", path.drive) or ctypes.WinDLL("kernel32").GetDriveTypeW(path.anchor) != 3:
        raise ValueError("local_downloads_required")
    return path


def _entry(path, directory=False):
    info = path.lstat()
    expected = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    if not expected or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise ValueError("unsafe_entry")
    return info


def _directory(path):
    if not path.is_absolute() or ".." in path.parts or str(path).startswith(("\\\\", "//")):
        raise ValueError("unsafe_path")
    for parent in reversed(path.parents):
        _entry(parent, directory=True)
    return _entry(path, directory=True)


def _destination():
    path = _downloads()
    _directory(path)
    for name in ("Hermes TIIT", "MAX"):
        path = path / name
        try:
            path.mkdir()
        except FileExistsError:
            pass
        _entry(path, directory=True)
    return path


def _check_time(deadline):
    if time.monotonic() >= deadline:
        raise TimeoutError("download_timeout")


def _check_office(stream, suffix, size):
    # Bound the ZIP central directory before reading it. Never extract the archive.
    stream.seek(max(0, size - 65557))
    tail = stream.read()
    start = tail.rfind(b"PK\x05\x06")
    if start < 0 or len(tail) - start < 22 or b"PK\x06\x07" in tail[max(0, start - 20):start]:
        return False
    count, table_size = struct.unpack_from("<HI", tail, start + 10)
    if not 0 < count <= 4096 or table_size > 1024 * 1024:
        return False
    try:
        with zipfile.ZipFile(stream) as archive:
            members = archive.infolist()
            if len(members) != count or any(
                item.flag_bits & 1 or "vbaproject" in item.filename.lower()
                or ".." in item.filename.split("/") or "\\" in item.filename
                or item.filename.startswith("/") or stat.S_ISLNK(item.external_attr >> 16)
                for item in members
            ):
                return False
            names = archive.namelist()
            return all(names.count(key) == 1 for key in ("[Content_Types].xml", OFFICE[suffix]))
    except (zipfile.BadZipFile, UnicodeError, NotImplementedError):
        return False


def _matches(stream, suffix, size, deadline):
    """Reject obvious type substitutions. Signatures are not a malware scan."""
    head = stream.read(16)
    stream.seek(max(0, size - 1024))
    tail = stream.read()
    if suffix == "txt":
        stream.seek(0)
        decoder = codecs.getincrementaldecoder("utf-8-sig")()
        while chunk := stream.read(65536):
            _check_time(deadline)
            if "\0" in decoder.decode(chunk):
                return False
        decoder.decode(b"", final=True)
        return True
    if suffix in OFFICE:
        return head.startswith(b"PK\x03\x04") and _check_office(stream, suffix, size)
    if suffix == "pdf":
        return head.startswith(b"%PDF-") and b"%%EOF" in tail
    if suffix == "png":
        return head.startswith(b"\x89PNG\r\n\x1a\n") and tail.endswith(b"IEND\xaeB\x60\x82")
    if suffix in ("jpg", "jpeg"):
        return head.startswith(b"\xff\xd8\xff") and tail.endswith(b"\xff\xd9")
    if suffix == "gif":
        return head.startswith((b"GIF89a", b"GIF87a")) and tail.endswith(b";")
    return head.startswith(b"RIFF") and head[8:12] == b"WEBP" and int.from_bytes(head[4:8], "little") == size - 8


def _ready(staging, original, name, deadline):
    while True:
        _check_time(deadline)
        if not os.path.samestat(_directory(staging), original):
            raise ValueError("staging_changed")
        with os.scandir(staging) as files:
            item = next(files, None)
            if next(files, None) is not None:
                raise ValueError("multiple_files")
        if item:
            info = _entry(Path(item.path))
            if info.st_size > MAX_BYTES:
                raise ValueError("file_too_large")
            if item.name == name:
                if not info.st_size:
                    raise ValueError("empty_file")
                return info
            if not item.name.endswith(".crdownload"):
                raise ValueError("name_changed")
        time.sleep(min(0.05, max(0, deadline - time.monotonic())))


def _publish(source, target):
    if os.name == "nt":
        # Retain Chromium's Mark of the Web. Add an Internet zone if missing.
        try:
            with open(str(source) + ":Zone.Identifier", "xb") as zone:
                zone.write(b"[ZoneTransfer]\r\nZoneId=3\r\n")
        except FileExistsError:
            pass
        os.rename(source, target)  # Windows rename never replaces an existing file.
    else:
        # Only reachable with a synthetic Downloads resolver.
        os.link(source, target, follow_symlinks=False)
        source.unlink()


def _cleanup(staging, original):
    for attempt in range(11):
        try:
            if os.path.samestat(_directory(staging), original):
                shutil.rmtree(staging)
            return
        except FileNotFoundError:
            return
        except OSError:
            if attempt == 10:
                raise
            time.sleep(0.1)


def save(name, trigger, deadline):
    """The browser callback must verify one download and await its completion."""
    suffix = _format(name)
    if not math.isfinite(deadline):
        raise ValueError("invalid_deadline")
    _check_time(deadline)
    folder = _destination()
    target = folder / name
    if os.path.lexists(target):
        raise FileExistsError("already_exists")
    staging = Path(tempfile.mkdtemp(prefix=".tiit-", dir=folder))
    original = _directory(staging)
    try:
        _check_time(deadline)
        trigger(staging)
        source = staging / name
        before = _ready(staging, original, name, deadline)
        with source.open("rb") as stream:
            if not os.path.samestat(before, os.fstat(stream.fileno())) or not _matches(stream, suffix, before.st_size, deadline):
                raise ValueError("format_mismatch")
        after = _ready(staging, original, name, deadline)
        if (not os.path.samestat(before, after) or before.st_size != after.st_size
                or before.st_mtime_ns != after.st_mtime_ns):
            raise ValueError("file_changed")
        _check_time(deadline)
        _publish(source, target)
        return name
    except Exception:
        cancel = getattr(trigger, "cancel", None)
        if callable(cancel):
            try:
                cancel()
            except Exception:
                pass
        raise
    finally:
        _cleanup(staging, original)
