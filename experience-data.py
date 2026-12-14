#!/usr/bin/env python3
"""Conservative, local-only experience reconciliation for Hermes profiles."""
import argparse
import hashlib
import json
import os
import re
import runpy
import shutil
import sqlite3
import sys
import tempfile
import time
import contextlib
from pathlib import Path

VERSION = 1
ACTIVE_STORE = None
PREPARED = set()
MEMORY_PATHS = ("memories/MEMORY.md", "memories/USER.md")
SKILL_MANIFEST = ".experience-manifest.json"
PREFIX = "\x00json:"
# Match Hermes agent/think_scrubber.py THINK_TAG_NAMES in the standalone backend.
HIDDEN_NAMES = "think|thinking|reasoning|thought|reasoning_scratchpad|思考|反思|推理|推敲|mm:think|analysis|hidden"
HIDDEN_TAG = re.compile(rf"""<(?:
    /(?P<close>{HIDDEN_NAMES})\s*>
    |(?P<open>{HIDDEN_NAMES})(?=[\s/>]|\Z)
     (?:(?:[^<>"']|"[^"]*"|'[^']*')*>|.*\Z)
)""", re.IGNORECASE | re.VERBOSE | re.DOTALL)
SAFE_TEXT_SUFFIXES = {".md", ".txt", ".yaml", ".yml", ".json", ".toml", ".py", ".ps1", ".sh", ".js", ".ts", ".html", ".css"}
SENSITIVE_NAMES = {"auth.json", "credentials.json", "secrets.json", "secret.json", "secrets.yaml", "secrets.yml", "token.json", "tokens.json", "credential.json", "id_rsa", "id_ed25519"}
SECRET_PATTERNS = [
    re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----", re.I),
    re.compile(r"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{15,})\b", re.I),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\b\d{6,12}:[A-Za-z0-9_-]{25,}\b"),
    re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"),
    re.compile(r"(?i)\b[A-Z0-9_]*(?:API[_-]?KEY|ACCESS[_-]?KEY|SECRET|TOKEN|PASSWORD|PASSWD)[A-Z0-9_]*\s*[\"']?\s*[:=]\s*[\"']?[^\s,}\"']+"),
    re.compile(r"(?i)\b(?:authorization\s*:\s*(?:bearer|basic)\s+\S+|bearer\s+[A-Za-z0-9._~+/-]{12,})"),
    re.compile(r"(?i)\b(?:password|passwd|api[_-]?key|secret|token|парол\w*|токен\w*|ключ\w*)[\"']?\s*[:=]\s*[\"']?\S+"),
    re.compile(r"(?i)https?://[^\s/@:]+:[^\s/@]+@"),
    re.compile(r"(?i)(?:[?&](?:token|access_token|api_key|key|signature|sig)=)[^&\s]+"),
]


class Unsafe(Exception):
    pass


def sha(data):
    return hashlib.sha256(data).hexdigest()


def safe_rel(value):
    if not isinstance(value, str) or not value or "\\" in value or value.startswith("/") or ":" in value:
        return False
    parts = value.split("/")
    reserved = {"CON", "PRN", "AUX", "NUL"} | {"COM%d" % n for n in range(1, 10)} | {"LPT%d" % n for n in range(1, 10)}
    return all(
        p not in ("", ".", "..")
        and not p.endswith((".", " "))
        and p.split(".")[0].upper() not in reserved
        and p[0].isalnum()
        and all(c.isalnum() or c in " _.-" for c in p)
        and (p[-1].isalnum() or p[-1] in "_-")
        for p in parts
    )


def is_link(path):
    try:
        st = path.lstat()
    except FileNotFoundError:
        return False
    return path.is_symlink() or bool(getattr(st, "st_file_attributes", 0) & 0x400)


def validate_tree(path):
    if is_link(path):
        raise Unsafe("symbolic or reparse path refused")
    if path.exists():
        for root, dirs, files in os.walk(str(path), followlinks=False):
            rp = Path(root)
            for name in list(dirs) + files:
                child = rp / name
                if is_link(child):
                    raise Unsafe("symbolic or reparse path refused")


def ensure_path(root, target):
    root = Path(root).absolute()
    target = Path(target).absolute()
    try: rel = target.relative_to(root)
    except ValueError: raise Unsafe("path escaped trusted root")
    # Check every existing component from the volume/root anchor, including
    # ancestors of the trusted root (junctions are reparse points on Windows).
    cursor = Path(root.anchor)
    for part in root.parts[1:]:
        cursor = cursor / part
        if is_link(cursor): raise Unsafe("symbolic or reparse path refused")
    cursor = root
    for part in rel.parts:
        cursor = cursor / part
        if is_link(cursor): raise Unsafe("symbolic or reparse path refused")
    return target


def atomic_write(path, data):
    # Refuse writes through any symlink/reparse parent, including existing leaf.
    absolute = Path(path).absolute()
    cursor = Path(absolute.anchor)
    for part in absolute.parts[1:]:
        cursor = cursor / part
        if is_link(cursor): raise Unsafe("symbolic or reparse path refused")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".experience-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, str(path))
        if ACTIVE_STORE is not None:
            try:
                rel = Path(path).resolve().relative_to(ACTIVE_STORE).as_posix()
                if safe_rel(rel) or rel == SKILL_MANIFEST: PREPARED.add(rel)
            except ValueError:
                pass
    finally:
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass


@contextlib.contextmanager
def memory_lock(path):
    lock = path.with_name(path.name + ".lock")
    ensure_path(path.parents[1], lock)
    lock.parent.mkdir(parents=True, exist_ok=True)
    stream = open(lock, "a+b")
    try:
        if os.name == "nt":
            import msvcrt
            stream.seek(0, os.SEEK_END)
            if stream.tell() == 0: stream.write(b"\0"); stream.flush()
            stream.seek(0); msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX)
        yield
    finally:
        try:
            if os.name == "nt":
                import msvcrt
                stream.seek(0); msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                import fcntl
                fcntl.flock(stream.fileno(), fcntl.LOCK_UN)
        finally: stream.close()


def read_text(path):
    if not path.exists():
        return None
    if is_link(path) or not path.is_file() or path.suffix.lower() not in SAFE_TEXT_SUFFIXES:
        return None
    raw = path.read_bytes()
    if len(raw) > 2_000_000 or b"\x00" in raw:
        return None
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        return None
    if has_secret(text):
        return None
    return text


UNSAFE = object()


def read_state(path):
    if not path.exists(): return None
    if is_link(path) or not path.is_file() or path.suffix.lower() not in SAFE_TEXT_SUFFIXES: return UNSAFE
    try:
        raw = path.read_bytes()
        if len(raw) > 2_000_000 or b"\x00" in raw: return UNSAFE
        text = raw.decode("utf-8-sig")
        return UNSAFE if has_secret(text) else text
    except (OSError, UnicodeError):
        return UNSAFE


def has_secret(text):
    return any(p.search(text) for p in SECRET_PATTERNS)


def load_json(path, default):
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
        return obj
    except (OSError, ValueError, UnicodeError):
        return default


def load_state(state_dir):
    path = state_dir / "baseline.json"
    obj = load_json(path, {})
    if not isinstance(obj, dict) or obj.get("version") != VERSION or not isinstance(obj.get("files"), dict):
        return {"version": VERSION, "files": {}}, path
    files = {k: v for k, v in obj["files"].items() if safe_rel(k) and (v is None or re.fullmatch(r"[0-9a-f]{64}", str(v)))}
    return {"version": VERSION, "files": files}, path


def file_hash(root, rel):
    value = read_text(root / Path(rel))
    return sha(value.encode("utf-8")) if value is not None else None


def merge_one(profile, store, rel, baseline, changed):
    """Three-way merge one file; returns (conflict, current hash)."""
    p = ensure_path(profile, profile / Path(rel))
    s = ensure_path(store, store / Path(rel))
    pv, sv = read_state(p), read_state(s)
    # Unsafe, unreadable, binary, or secret-bearing files are opaque. Preserve both.
    if pv is UNSAFE or sv is UNSAFE: return True, None
    ph = sha(pv.encode("utf-8")) if pv is not None else None
    sh = sha(sv.encode("utf-8")) if sv is not None else None
    old = baseline.get(rel)
    if old is None:
        if pv == "": ph = None
        if sv == "": sh = None
    if ph == sh:
        return False, ph
    if old is None:
        # Bootstrap only an empty destination; two existing unlike files conflict.
        if ph is None and sh is not None:
            if sv is not None:
                atomic_write(p, sv.encode("utf-8")); changed[0] += 1
                return False, sh
        elif sh is None and ph is not None:
            if pv is not None:
                atomic_write(s, pv.encode("utf-8")); changed[0] += 1
                return False, ph
        return (ph != sh), None
    if ph == old and sh != old:
        if sh is None:
            try: p.unlink(); changed[0] += 1
            except FileNotFoundError: pass
            return False, None
        if sv is None: return True, None
        atomic_write(p, sv.encode("utf-8")); changed[0] += 1
        return False, sh
    if sh == old and ph != old:
        if ph is None:
            try: s.unlink(); changed[0] += 1; PREPARED.add(rel)
            except FileNotFoundError: pass
            return False, None
        if pv is None: return True, None
        atomic_write(s, pv.encode("utf-8")); changed[0] += 1
        return False, ph
    return True, None


def preserve_conflict(profile, store, rel):
    """Keep both safe texts as deterministic conflict snapshots in private store."""
    pv, sv = read_state(profile / Path(rel)), read_state(store / Path(rel))
    if pv is UNSAFE or sv is UNSAFE: return
    preserve_conflict_values(store, rel, pv, sv)


def preserve_conflict_values(store, rel, local_text, remote_text):
    key = hashlib.sha256(rel.encode("utf-8")).hexdigest()[:16]
    parent = store / "conflicts"
    for label, value in (("local", local_text), ("remote", remote_text)):
        if value is None: continue
        digest = sha(value.encode("utf-8"))[:12]
        target = parent / (key + "." + label + "." + digest + ".md")
        if not target.exists(): atomic_write(target, ("# Conflict snapshot\n\nSource: " + rel + "\n\n" + value).encode("utf-8"))


def parse_skill_metadata(profile):
    """Fail-closed local ownership; inbound roots require remote proof."""
    try: skills = ensure_path(profile, profile / "skills")
    except Unsafe: return None, None
    manifest = skills / ".bundled_manifest"
    if is_link(manifest) or not manifest.is_file():
        bundled = None
    else:
        try:
            lines = manifest.read_text(encoding="utf-8").splitlines()
            bundled = set()
            for line in lines:
                line = line.strip()
                if not line: continue
                name = line.split(":", 1)[0].strip()
                if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
                    return None, None
                bundled.add(name.casefold())
            if not bundled: bundled = None
        except (OSError, UnicodeError):
            return None, None
    hubpath = skills / ".hub" / "lock.json"
    hub = set()
    try: ensure_path(profile, hubpath)
    except Unsafe: return None, None
    if hubpath.exists():
        obj = load_json(hubpath, None)
        if not isinstance(obj, dict) or not isinstance(obj.get("installed"), dict):
            return None, None
        hub = {str(k).casefold() for k in obj["installed"].keys()}
        for item in obj["installed"].values():
            if isinstance(item, dict):
                if isinstance(item.get("name"), str): hub.add(item["name"].casefold())
                if isinstance(item.get("install_path"), str): hub.add(Path(item["install_path"]).name.casefold())
    return bundled, hub


def local_skill_roots(root):
    for base, dirs, files in os.walk(str(root), followlinks=False):
        dirs[:] = [name for name in dirs if not name.startswith(".") and not is_link(Path(base) / name)]
        if "SKILL.md" in files:
            name = Path(base).relative_to(root).as_posix()
            if safe_rel(name):
                yield name


def skill_display_name(content, fallback):
    if content is None:
        return None
    match = re.search(r"""(?m)^name:\s*["']?([^"'\r\n]+)""", content[:4000])
    return match.group(1).strip() if match else fallback


def skill_lock_path(root, name):
    # Match Hermes skill_manage: one lock per basename in the active skill root.
    digest = hashlib.sha256(Path(name).name.encode("utf-8", "surrogatepass")).hexdigest()
    return ensure_path(root, root / ".locks" / (digest + ".lock"))


@contextlib.contextmanager
def mutation_lock(lock, *, wait_seconds, busy_message):
    lock.parent.mkdir(parents=True, exist_ok=True)
    with lock.open("a+b") as stream:
        if os.name == "nt":
            import msvcrt
            if os.fstat(stream.fileno()).st_size == 0:
                stream.write(b" ")
                stream.flush()

            def acquire():
                stream.seek(0)
                msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            def acquire():
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

        deadline = time.monotonic() + wait_seconds
        while True:
            try:
                acquire()
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise Unsafe(busy_message)
                time.sleep(0.05)
        # Closing the stream releases the native lock on both platforms.
        yield


def owned_skill_files(root, directory, display_name, bundled, hub):
    leaf = directory.name.casefold()
    name = display_name.casefold()
    protected = (bundled or set()) | (hub or set()) | {"project-start"}
    if leaf in protected or name in protected:
        return {}
    if bundled is None:
        usage_path = root / ".usage.json"
        if is_link(usage_path):
            return {}
        usage_data = load_json(usage_path, None)
        usage = usage_data.get(name) if isinstance(usage_data, dict) else None
        if not isinstance(usage, dict) or usage.get("created_by") not in ("agent", "learn"):
            return {}
    files = collect_skill_files(directory)
    return files if "SKILL.md" in files else {}


def collect_skill_files(root):
    files = {}
    for base, dirs, names in os.walk(str(root), followlinks=False):
        dirs[:] = [x for x in dirs if not x.startswith(".") and not is_link(Path(base) / x)]
        for fn in names:
            fp = Path(base) / fn
            rel = fp.relative_to(root).as_posix()
            if not safe_rel(rel) or fn.startswith(".") or fn.casefold() in SENSITIVE_NAMES or fp.suffix.lower() not in SAFE_TEXT_SUFFIXES or is_link(fp): continue
            content = read_text(fp)
            if content is not None: files[rel] = content
    return files


MCP_ID = re.compile(r"[a-z][a-z0-9_-]{0,47}")
MCP_INFO = "references/tiit-mcp.json"
MCP_SCRIPT = "scripts/server.py"


def is_mcp(name, files):
    return (any(part.casefold().startswith("tiit-mcp-") for part in name.split("/"))
            or any(path.casefold().endswith("tiit-mcp.json") or
                   any(p.casefold().startswith("tiit-mcp-") for p in path.split("/")[:-1])
                   for path in files))


def mcp_kind(name, files):
    """Validate an inert package, never import or evaluate its Python code."""
    def unique(pairs):
        if len(dict(pairs)) != len(pairs):
            raise ValueError
        return dict(pairs)

    slug = name.removeprefix("tiit-mcp-")
    if name != "tiit-mcp-" + slug or not MCP_ID.fullmatch(slug) or has_secret(slug):
        return None
    if set(files) not in ({"SKILL.md", MCP_INFO}, {"SKILL.md", MCP_INFO, MCP_SCRIPT}):
        return None
    if any(not text or not text.strip() or "\x00" in text or has_secret(text)
           or re.search(r"(?i)https?://[^\s?#]*\?", text)
           or re.search(r"(?i)(?:\b[A-Z]:[\\/]|\\\\[^\\\s]+\\|/(?:home|Users)/[^\s]+)", text)
           for text in files.values()):
        return None
    if skill_display_name(files["SKILL.md"], "") != name or len(files[MCP_INFO]) > 1024:
        return None
    try:
        info = json.loads(files[MCP_INFO], object_pairs_hook=unique)
    except (ValueError, RecursionError):
        return None
    if not isinstance(info, dict) or type(info.get("version")) is not int:
        return None
    expected = {"version": 1, "id": slug, "kind": "catalog"}
    if MCP_SCRIPT in files:
        script = files[MCP_SCRIPT].replace("\r\n", "\n").encode("utf-8")
        expected.update(kind="local", sha256=sha(script))
    return expected["kind"] if info == expected else None


def read_mcp(directory, expected_name=None):
    """Never let a filtered file silently turn a partial package into a valid one."""
    files = {}
    for subdir, allowed in (("", {"SKILL.md", "references", "scripts"}),
                            ("references", {"tiit-mcp.json"}), ("scripts", {"server.py"})):
        folder = directory / subdir
        if is_link(folder):
            return {}
        if not folder.exists():
            continue
        if not folder.is_dir():
            return {}
        for entry in folder.iterdir():
            if entry.name not in allowed or is_link(entry):
                return {}
            if not subdir and entry.name != "SKILL.md":
                continue
            if not entry.is_file() or entry.stat().st_size > 2_000_000:
                return {}
            files[entry.relative_to(directory).as_posix()] = read_text(entry)
    return files if mcp_kind(expected_name or directory.name, files) else {}


def mcp_digests(files):
    return {path: sha(text.encode()) for path, text in files.items()}


def recover_mcp(target, prior):
    """A process may have stopped between the two directory renames."""
    backup = target.with_name(".previous-" + target.name)
    if is_link(backup) or is_link(target):
        return False
    if not backup.exists():
        return True
    if not prior or mcp_digests(read_mcp(backup, target.name)) != prior:
        return False
    if not target.exists():
        backup.rename(target)
    elif read_mcp(target):
        # The complete replacement is visible. Only retire the acknowledged
        # previous revision. Normal three-way comparison still checks user edits.
        with tempfile.TemporaryDirectory(dir=target.parent, prefix=".mcp-old-") as tmp:
            backup.rename(Path(tmp) / "previous")
    else:
        return False
    return True


def publish_mcp(target, payload, previous):
    """Build out of sight, then publish a complete directory under the skill lock."""
    target.parent.mkdir(parents=True, exist_ok=True)
    backup = target.with_name(".previous-" + target.name)
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=".mcp-stage-") as tmp:
        ready = Path(tmp) / target.name
        for rel, text in payload.items():
            atomic_write(ready / rel, text.encode())
        if (read_mcp(ready) != payload or is_link(target) or is_link(backup) or backup.exists()
                or target.exists() != bool(previous) or read_mcp(target) != previous):
            return False
        if previous:
            target.rename(backup)
        try:
            if previous and read_mcp(backup, target.name) != previous:
                return False
            ready.rename(target)
        finally:
            if previous and not target.exists() and not is_link(target):
                backup.rename(target)
        if previous:
            backup.rename(Path(tmp) / "previous")
    return True


def reconcile_mcp(name, destroot, remote_root, owned, remote, baseline, changed, canonical):
    """Compare entire packages so concurrent edits cannot splice two revisions."""
    prefix = "skills/" + name + "/"
    if (not name.startswith("tiit-mcp-") or not MCP_ID.fullmatch(name.removeprefix("tiit-mcp-"))
            or is_link(remote_root) or is_link(remote_root.parent)):
        return False
    prior = {k[len(prefix):]: v for k, v in baseline.items() if k.startswith(prefix) and v}
    if not recover_mcp(destroot, prior) or not recover_mcp(remote_root, prior):
        return False
    local = read_mcp(destroot)
    incoming = read_mcp(remote_root)
    if (destroot.exists() and (not owned or not local)) or (remote_root.exists() and not incoming):
        return False
    left = mcp_digests(local)
    right = mcp_digests(incoming)
    if right != remote.get(name, {}):
        return False
    if left != right:
        if left and right and left.keys() != right.keys():
            return False
        if left == prior and incoming:
            target, payload, previous = destroot, incoming, local
        elif right == prior and local:
            target, payload, previous = remote_root, local, incoming
        else:
            return False
        if not publish_mcp(target, payload, previous):
            return False
        for rel in payload:
            if previous.get(rel) != payload[rel]:
                if target == remote_root:
                    PREPARED.add(prefix + rel)
                changed[0] += 1
    if left or right:
        hashes = right if left == prior else left
        canonical[name] = {"files": hashes}
        baseline.update({prefix + path: digest for path, digest in hashes.items()})
    return True


def read_remote_skill_manifest(store):
    path = ensure_path(store, store / SKILL_MANIFEST)
    obj = load_json(path, None)
    if not isinstance(obj, dict) or obj.get("version") != 1 or not isinstance(obj.get("skills"), dict): return None
    result = {}
    seen_roots = set()
    for name, value in obj["skills"].items():
        if not safe_rel(name) or not isinstance(value, dict) or not isinstance(value.get("files"), dict): return None
        if name.casefold() in seen_roots: return None
        seen_roots.add(name.casefold())
        leaf = name.rsplit("/", 1)[-1].casefold()
        if leaf == "project-start": continue
        files = {}
        seen_files = set()
        for rel, digest in value["files"].items():
            if not safe_rel(rel) or Path(rel).name.casefold() in SENSITIVE_NAMES or Path(rel).suffix.lower() not in SAFE_TEXT_SUFFIXES or not re.fullmatch(r"[0-9a-f]{64}", str(digest)): return None
            if rel.casefold() in seen_files: return None
            seen_files.add(rel.casefold())
            files[rel] = digest
        if "SKILL.md" not in files: return None
        result[name] = files
    return result


def reconcile_skills(profile, store, baseline, changed):
    skill_root = ensure_path(profile, profile / "skills")
    try:
        remote = read_remote_skill_manifest(store)
        manifest_path = ensure_path(store, store / SKILL_MANIFEST)
    except Unsafe:
        remote = None
        manifest_path = store / SKILL_MANIFEST
    manifest_valid = remote is not None
    manifest_exists = manifest_path.exists()
    if remote is None:
        remote = {}
    local_bundled, local_hub = parse_skill_metadata(profile)
    protected = set(local_bundled or ()) | set(local_hub or ()) | {"project-start"}

    # Track only roots positively owned locally or proven by the private manifest.
    roots = set(local_skill_roots(skill_root)) | set(remote)
    for path in baseline:
        if not path.startswith("skills/"): continue
        rest = path[len("skills/"):]
        root_name = rest.rsplit("/", 1)[0] if "/" in rest else ""
        if rest.casefold().startswith("tiit-mcp-"):
            root_name = rest.split("/", 1)[0]
        if root_name: roots.add(root_name)

    canonical = {name: {"files": dict(files)} for name, files in remote.items()}
    conflicts = 0
    touched_any = False
    for name in sorted(roots):
        leaf = name.rsplit("/", 1)[-1].casefold()
        if leaf in protected:
            continue
        remote_proven = name in remote
        prefix = "skills/" + name + "/"
        imported_here = remote_proven and any(k.startswith(prefix) for k in baseline)
        try:
            destroot = ensure_path(profile, profile / "skills" / Path(name))
        except Unsafe:
            continue

        display_name = skill_display_name(read_text(destroot / "SKILL.md"), destroot.name)
        remote_root = store / "skills" / Path(name)
        remote_display_name = None
        if remote_proven:
            remote_skill = ensure_path(store, remote_root / "SKILL.md")
            remote_display_name = skill_display_name(read_text(remote_skill), destroot.name)
            if remote_display_name and remote_display_name.casefold() in protected:
                continue
        lock_names = {value for value in (destroot.name, display_name, remote_display_name) if value}
        lock_paths = {skill_lock_path(skill_root, value) for value in lock_names}
        with contextlib.ExitStack() as locks:
            for lock_path in sorted(lock_paths):
                locks.enter_context(mutation_lock(lock_path, wait_seconds=3, busy_message="skill write still active"))
            # The discovery walk has no authority over the contents we merge.
            # Re-read provenance and files while Hermes excludes competing writes.
            display_name = skill_display_name(read_text(destroot / "SKILL.md"), destroot.name)
            if display_name and display_name not in lock_names:
                raise Unsafe("skill name changed during discovery")
            if display_name and display_name.casefold() in protected:
                continue
            local_files = owned_skill_files(skill_root, destroot, display_name, local_bundled, local_hub) if display_name else {}
            local_owned = bool(local_files) or imported_here
            if imported_here and not local_files and destroot.is_dir():
                local_files = collect_skill_files(destroot)
            if is_mcp(name, local_files) or is_mcp(name, remote.get(name, {})):
                if (manifest_exists and not manifest_valid) or not reconcile_mcp(
                        name, destroot, remote_root, local_owned, remote, baseline, changed, canonical):
                    conflicts += 1
                continue

            # A first inbound copy is allowed only for a proven remote root and an
            # absent local root. Record the new baseline immediately in the staged state.
            if remote_proven and not local_owned and not destroot.exists():
                payload = {}
                valid = True
                for rel, digest in remote[name].items():
                    try: source = ensure_path(store, store / "skills" / Path(name) / Path(rel))
                    except Unsafe:
                        valid = False; break
                    content = read_text(source)
                    if content is None or sha(content.encode("utf-8")) != digest:
                        valid = False; break
                    payload[rel] = content
                if valid:
                    # Publish the entry point last so Hermes never indexes a
                    # new skill whose support files have yet to be imported.
                    for rel in sorted(payload, key=lambda path: path == "SKILL.md"):
                        content = payload[rel]
                        atomic_write(destroot / Path(rel), content.encode("utf-8"))
                        changed[0] += 1
                        path = "skills/" + name + "/" + rel
                        baseline[path] = sha(content.encode("utf-8"))
                    local_files = payload
                    local_owned = True

            if not local_owned:
                continue
            prior_files = set(remote.get(name, {}))
            prior_files.update(k[len(prefix):] for k in baseline if k.startswith(prefix))
            paths = sorted(set(local_files) | prior_files)
            for rel in paths:
                if not safe_rel(rel): continue
                path = prefix + rel
                conflict, _ = merge_one(profile, store, path, baseline, changed)
                if conflict:
                    conflicts += 1
                    preserve_conflict(profile, store, path)
                    continue
                ph, sh = file_hash(profile, path), file_hash(store, path)
                if ph == sh:
                    baseline[path] = ph
                    touched_any = True

            # The private manifest is canonical: hashes are measured from the store
            # after three-way reconciliation, never copied from a diverging profile.
            actual = {}
            for rel in paths:
                path = prefix + rel
                digest = file_hash(store, path)
                if digest is not None:
                    actual[rel] = digest
            if "SKILL.md" in actual:
                canonical[name] = {"files": actual}
            else:
                canonical.pop(name, None)

    # A malformed/unsafe manifest is foreign data: don't replace or normalize it.
    if (canonical != {name: {"files": dict(files)} for name, files in remote.items()} or (remote and touched_any)) and (manifest_valid or not manifest_exists):
        encoded = (json.dumps({"version": 1, "skills": canonical}, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
        if not manifest_path.exists() or manifest_path.read_bytes() != encoded:
            atomic_write(manifest_path, encoded)
    return conflicts


def refresh_skill_graph(profile, store):
    distribution = Path(__file__).absolute().parent
    try:
        helper = ensure_path(distribution, distribution / "plugins" / "tiit-learning" / "__init__.py")
        if profile in helper.parents or store in helper.parents or not helper.is_file():
            return
        # The optional index is local and cannot affect reconciliation or its JSON protocol.
        with open(os.devnull, "w", encoding="utf-8") as silent, contextlib.redirect_stdout(silent), contextlib.redirect_stderr(silent):
            refresh = runpy.run_path(str(helper)).get("refresh_graph")
            if callable(refresh):
                refresh(profile)
    except (Exception, SystemExit):
        pass


def decode_message(value):
    if not isinstance(value, str): return None
    if not value.startswith(PREFIX): return value
    try: obj = json.loads(value[len(PREFIX):])
    except ValueError: return None
    if isinstance(obj, str): return obj
    if not isinstance(obj, list): return None
    out = []
    for part in obj:
        if not isinstance(part, dict): return None
        if part.get("type") not in ("text", "output_text"): continue
        if isinstance(part.get("text"), str): out.append(part["text"])
    return "\n".join(out)


def archive_text(text):
    if not text:
        return None
    # Keep only text outside hidden sections. An unrelated closing tag cannot end a section.
    visible, hidden = [], []
    cursor = 0
    for tag in HIDDEN_TAG.finditer(text):
        if not hidden:
            visible.append(text[cursor:tag.start()])
        if opening := tag.group("open"):
            hidden.append(opening.lower())
        elif hidden and tag.group("close").lower() == hidden[-1]:
            hidden.pop()
        cursor = tag.end()
    if not hidden:
        visible.append(text[cursor:])
    text = "".join(visible).strip()
    if not text or has_secret(text) or re.search(r"(?is)data:[^\s,;]+(?:;[^,]*)?;base64,", text): return None
    if re.search(r"!\[[^\]]*\]\([^)]*(?:token|key|sig|auth|secret)=[^)]*\)", text, re.I): return None
    return text


def export_archives(profile, store, baseline, changed):
    conflicts = 0
    db = ensure_path(profile, profile / "state.db")
    if not db.exists() or is_link(db): return 0
    uri = db.resolve().as_uri() + "?mode=ro"
    conn = sqlite3.connect(uri, uri=True)
    try:
        conn.execute("PRAGMA query_only=ON")
        tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not {"sessions", "messages"}.issubset(tables): return 0
        sesscols = {r[1] for r in conn.execute("PRAGMA table_info(sessions)")}
        msgcols = {r[1] for r in conn.execute("PRAGMA table_info(messages)")}
        sidcol = "session_id" if "session_id" in sesscols else ("id" if "id" in sesscols else None)
        msid = "session_id" if "session_id" in msgcols else None
        if not sidcol or not msid or not {"role", "content"}.issubset(msgcols): return 0
        order = "timestamp" if "timestamp" in msgcols else ("id" if "id" in msgcols else "rowid")
        sessions = conn.execute('SELECT "' + sidcol + '" FROM sessions')
        permitted = [msid, "role", "content"] + [x for x in ("tool_call_id", "tool_calls", "tool_name", "active", "compacted", "display_kind", "display_metadata", "_compressed_summary", order) if x in msgcols and x not in (msid, "role", "content")]
        for (sid,) in sessions:
            if not isinstance(sid, (str, int)): continue
            name = hashlib.sha256(str(sid).encode("utf-8")).hexdigest()[:20] + ".md"
            headings = []
            # Use cursor description without selecting content into diagnostics.
            cur = conn.execute('SELECT ' + ",".join('"' + x + '"' for x in permitted) + ' FROM messages WHERE "' + msid + '"=? ORDER BY "' + order + '"', (sid,))
            cols = [d[0] for d in cur.description]
            for row in cur:
                m = dict(zip(cols, row))
                if m.get("role") not in ("user", "assistant"): continue
                if m.get("tool_call_id") or m.get("tool_calls") or m.get("tool_name"): continue
                if "active" in m and m["active"] == 0: continue
                if m.get("compacted"): continue
                if m.get("_compressed_summary"): continue
                if m.get("display_kind") not in (None, "final", "user", "assistant", "message"): continue
                if m.get("display_kind") == "_compressed_summary": continue
                md = m.get("display_metadata")
                if isinstance(md, str):
                    try: md = json.loads(md)
                    except ValueError: continue
                if isinstance(md, dict) and md.get("model_only"): continue
                content = archive_text(decode_message(m.get("content")))
                if content: headings.append((m["role"].capitalize(), content))
            if headings:
                rendered = "# Conversation\n\n" + "\n\n".join("## " + role + "\n\n" + text for role, text in headings) + "\n"
                rel = "archives/" + name
                # Export-only archive; use 3-way so changed archive originals survive.
                dest = store / rel
                old = baseline.get(rel)
                current = read_state(dest)
                if current is UNSAFE: continue
                digest = sha(rendered.encode("utf-8"))
                if current is None:
                    atomic_write(dest, rendered.encode("utf-8")); changed[0] += 1
                    baseline[rel] = digest
                elif sha(current.encode("utf-8")) == old or current == rendered:
                    if current != rendered: atomic_write(dest, rendered.encode("utf-8")); changed[0] += 1
                    baseline[rel] = digest
                else:
                    preserve_conflict_values(store, rel, rendered, current)
                    conflicts += 1
                # Divergent archive stays untouched; original profile DB remains source.
    finally:
        conn.close()
    return conflicts


def run(args):
    raw_roots = [Path(args.profile).absolute(), Path(args.store).absolute(), Path(args.state).absolute()]
    for raw in raw_roots:
        ensure_path(Path(raw.anchor), raw)
    profile, store, state_dir = [x.resolve() for x in raw_roots]
    if profile == store or profile in store.parents or store in profile.parents or state_dir == profile or state_dir == store or state_dir in profile.parents or state_dir in store.parents:
        raise Unsafe("profile, store and state must be separate roots")
    # Validate selected roots only; unrelated cache symlinks must not stop sync.
    for root in (profile, store, state_dir):
        if is_link(root): raise Unsafe("symbolic or reparse root refused")
    if not profile.is_dir() or not store.is_dir(): raise Unsafe("profile and store directories are required")
    # Share the ZIP transfer's one-byte lock while reading or writing live profile data.
    lock = ensure_path(profile, profile / ".tiit-transfer.lock")
    with mutation_lock(lock, wait_seconds=0, busy_message="profile transfer still active"):
        if os.path.lexists(profile / ".tiit-transfer-pending"):
            raise Unsafe("profile transfer recovery pending")
        return reconcile_profile(profile, store, state_dir, args.publish_skills_ready)


def reconcile_profile(profile, store, state_dir, publish_skills_ready):
    global ACTIVE_STORE
    ACTIVE_STORE = store
    PREPARED.clear()
    state_dir.mkdir(parents=True, exist_ok=True)
    ensure_path(state_dir, state_dir / "baseline.json")
    baseline, state_path = load_state(state_dir)
    changed = [0]; conflicts = 0
    for rel in MEMORY_PATHS:
        memory = ensure_path(profile, profile / Path(rel))
        with memory_lock(memory):
            conflict, digest = merge_one(profile, store, rel, baseline["files"], changed)
        if conflict: conflicts += 1
        if conflict: preserve_conflict(profile, store, rel)
        else: baseline["files"][rel] = digest
    conflicts += reconcile_skills(profile, store, baseline["files"], changed)
    refresh_skill_graph(profile, store)
    if publish_skills_ready:
        # Chat needs the merged skills. Archiving and Git push can continue
        # in the sync worker while the session starts.
        try:
            atomic_write(profile / ".tiit-experience-ready", b"")
        except (OSError, Unsafe):
            pass
    conflicts += export_archives(profile, store, baseline["files"], changed)
    # Baseline updates are staged and promoted by the caller only after push.
    payload = json.dumps(baseline, sort_keys=True, separators=(",", ":")) + "\n"
    atomic_write(state_path, payload.encode("utf-8"))
    return {"ok": True, "message": "Experience reconciled", "changed": changed[0], "conflicts": conflicts, "preparedPaths": sorted(PREPARED)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True)
    parser.add_argument("--store", required=True)
    parser.add_argument("--state", required=True)
    parser.add_argument("--publish-skills-ready", action="store_true")
    args = parser.parse_args()
    try:
        result = run(args)
    except Exception:
        result = {"ok": False, "message": "Experience reconcile failed safely", "changed": 0, "conflicts": 0}
        print(json.dumps(result, separators=(",", ":"), ensure_ascii=True))
        return 1
    print(json.dumps(result, separators=(",", ":"), ensure_ascii=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
