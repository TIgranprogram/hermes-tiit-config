#!/usr/bin/env python3
"""Read the local TIIT skill catalogue and privacy-safe usage totals as JSON."""
import argparse
import json
import os
import re
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path


PROJECT_SKILL = re.compile(r"^tiit-learned-([a-f0-9]{12})-(.+)$")
HEX_ID = re.compile(r"^[a-f0-9]{12}$")
SECRET = re.compile(
    r"(?i)(?:\b[A-Z]:[\\/]|\\\\[^\s]+|\b(?:https?|ssh|file)://|"
    r"(?:^|[\s([{])/(?:home|Users|tmp|mnt|var|etc|opt)/[^\s]+|"
    r"\b[\w.+-]+@[\w.-]+\.[a-z]{2,}\b|-----BEGIN |"
    r"\b(?:sk-|gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AKIA)[A-Za-z0-9_-]{10,}|"
    r"\b(?:bearer\s+\S+|(?:password|passwd|secret|token|api[_-]?key|парол\w*|токен\w*)\s*[:=]\s*\S+)|"
    r"(?<!\w)[A-Za-z0-9_+/=-]{36,}(?!\w))"
)
HEADING = re.compile(r"^#{1,6}\s+")


def _safe_file(path, limit):
    try:
        for parent in (path, *path.parents):
            if parent.is_symlink() or getattr(parent.lstat(), "st_file_attributes", 0) & 0x400:
                return None
        if not path.is_file() or path.stat().st_size > limit:
            return None
        return path.read_text(encoding="utf-8-sig")
    except (OSError, UnicodeError):
        return None


def _frontmatter(text):
    if not text.startswith("---\n"):
        return {}, text
    boundary = text.find("\n---\n", 4)
    if boundary < 0 or boundary > 4096:
        return {}, text
    fields = {}
    for line in text[4:boundary].splitlines():
        key, sep, raw = line.partition(":")
        if not sep or not re.fullmatch(r"[a-z][a-z0-9_]*", key):
            continue
        raw = raw.strip()
        if raw.startswith('"'):
            try:
                value = json.loads(raw)
            except ValueError:
                continue
        else:
            value = raw
        if isinstance(value, str):
            fields[key] = value.strip()
    return fields, text[boundary + 5:]


def _safe_step(value):
    value = value.strip()
    value = re.sub(r"^(?:[-*+]\s+|\d+[.)]\s+)", "", value).strip()
    if not value or len(value) > 500 or SECRET.search(value) or any(ord(c) < 32 and c not in "\t" for c in value):
        return None
    return value


def _steps(body):
    lines = body.splitlines()
    titles = {
        "conditions": ("Условия применения", re.compile(r"^(?:условия(?: применения)?|conditions|when to use)\b", re.I)),
        "steps": ("Действия", re.compile(r"^(?:действия|шаги|steps|procedure)\b", re.I)),
        "verification": ("Проверка", re.compile(r"^(?:проверка|verification|validation)\b", re.I)),
        "improvement": ("Подтверждённое улучшение", re.compile(r"^(?:подтвержд[её]нное улучшение|verified improvement)\b", re.I)),
    }
    sections = []
    current = None
    lines_by_section = {}
    for line in lines:
        match = re.match(r"^#{1,6}\s+(.+?)\s*#*\s*$", line.strip())
        if match:
            heading = match.group(1).strip()
            current = next((key for key, (_, pattern) in titles.items() if pattern.match(heading)), None)
            if current:
                lines_by_section.setdefault(current, [])
            continue
        if current and line.strip():
            text = _safe_step(line)
            if text is None:
                return "Шаги недоступны: содержимое не прошло проверку безопасности."
            lines_by_section[current].append(text)
            if len(lines_by_section[current]) > 12 or sum(map(len, lines_by_section[current])) > 1800:
                return "Шаги недоступны: раздел слишком объёмный."
    for key, (title, _) in titles.items():
        content = lines_by_section.get(key, [])
        if content:
            sections.append(title + ":\n" + "\n".join(content))
    return "\n\n".join(sections) or "Шаги не указаны."


def _skill_provenance(skills_root):
    bundled_path = skills_root / ".bundled_manifest"
    bundled = None
    manifest = _safe_file(bundled_path, 16384)
    if manifest is not None:
        names = set()
        for line in manifest.splitlines():
            name = line.strip().split(":", 1)[0].strip()
            if not name:
                continue
            if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
                bundled = None
                break
            names.add(name.casefold())
        else:
            bundled = names or None

    hub_names = set()
    hub_path = skills_root / ".hub" / "lock.json"
    if hub_path.exists() or hub_path.is_symlink():
        text = _safe_file(hub_path, 262144)
        try:
            data = json.loads(text) if text is not None else None
        except (ValueError, RecursionError):
            data = None
        if not isinstance(data, dict) or not isinstance(data.get("installed"), dict):
            return bundled, set(), False, set()
        for key, item in data["installed"].items():
            if isinstance(key, str):
                hub_names.add(key.casefold())
            if isinstance(item, dict):
                name = item.get("name")
                install_path = item.get("install_path")
                if isinstance(name, str):
                    hub_names.add(name.casefold())
                if isinstance(install_path, str):
                    hub_names.add(Path(install_path.replace("\\", "/")).name.casefold())
    usage_text = _safe_file(skills_root / ".usage.json", 262144)
    try:
        usage = json.loads(usage_text) if usage_text is not None else {}
    except (ValueError, RecursionError):
        usage = {}
    if not isinstance(usage, dict):
        usage = {}
    owned = {
        str(key).casefold()
        for key, value in usage.items()
        if isinstance(value, dict) and value.get("created_by") in ("agent", "learn")
    }
    return bundled, hub_names, True, owned


def _synced_skill_roots(baseline_path):
    if not baseline_path:
        return set()
    text = _safe_file(Path(baseline_path), 2097152)
    try:
        state = json.loads(text) if text is not None else None
    except (ValueError, RecursionError):
        return set()
    if not isinstance(state, dict) or state.get("version") != 1 or not isinstance(state.get("files"), dict):
        return set()
    roots = set()
    for relative, digest in state["files"].items():
        if (
            isinstance(relative, str)
            and relative.startswith("skills/")
            and relative.endswith("/SKILL.md")
            and re.fullmatch(r"[0-9a-f]{64}", str(digest))
        ):
            name = relative[len("skills/"):-len("/SKILL.md")]
            if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,159}", name):
                roots.add(name.casefold())
    return roots


def list_skills(profile, baseline_path=None):
    skills_root = profile / "skills"
    if not skills_root.is_dir() or skills_root.is_symlink():
        return []
    bundled, hub, hub_valid, owned = _skill_provenance(skills_root)
    if not hub_valid:
        return []
    shipped = bundled or set()
    synced = _synced_skill_roots(baseline_path)
    output = []
    for path in sorted(skills_root.rglob("SKILL.md"), key=lambda p: p.as_posix().casefold()):
        if any(part.startswith(".") for part in path.relative_to(skills_root).parts):
            continue
        text = _safe_file(path, 32768)
        if text is None:
            continue
        fields, body = _frontmatter(text)
        skill_dir = path.parent
        skill_id = skill_dir.relative_to(skills_root).as_posix()
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,159}", skill_id):
            continue
        if skill_dir.name.casefold() == "project-start" or skill_dir.name.casefold() in shipped:
            continue
        title = fields.get("title") or fields.get("name") or skill_dir.name.replace("-", " ")
        category = fields.get("category") or (skill_dir.parent.name if skill_dir.parent != skills_root else "Общие")
        scope = fields.get("scope") if fields.get("scope") in ("project", "portable") else "project"
        display_name = fields.get("name") or skill_dir.name
        if skill_dir.name.casefold() in hub or display_name.casefold() in hub:
            continue
        if (
            bundled is None
            and skill_id.casefold() not in synced
            and skill_dir.name.casefold() not in owned
            and display_name.casefold() not in owned
        ):
            continue
        match = PROJECT_SKILL.fullmatch(skill_dir.name)
        project_id = fields.get("project_id")
        if match:
            project_id = project_id or match.group(1)
        if not HEX_ID.fullmatch(project_id or ""):
            project_id = None
        description = fields.get("description", "")
        if any(SECRET.search(value) for value in (title, category, description)):
            continue
        if not all(isinstance(s, str) for s in (title, category, description)):
            continue
        output.append({
            "id": skill_id,
            "title": title[:180],
            "category": category[:180],
            "scope": scope,
            "project_id": project_id,
            "description": description[:180],
            "steps": _steps(body),
        })
    return output


def _empty_usage(days, since_utc, status="unknown"):
    return {
        "days": days,
        "since_utc": since_utc,
        "input_tokens": None,
        "output_tokens": None,
        "cache_read_tokens": None,
        "cache_write_tokens": None,
        "cost_usd": None,
        "cost_status": status,
        "auxiliary": {
            "input_tokens": None,
            "output_tokens": None,
            "cache_read_tokens": None,
            "cache_write_tokens": None,
            "cost_usd": None,
            "cost_status": status,
        },
    }


def _sum_rows(rows, *, cost_field="estimated_cost_usd"):
    if not rows:
        return {key: None for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "cost_usd", "cost_status")}
    rows = [dict(row) for row in rows]
    totals = {}
    for field in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"):
        values = [row[field] for row in rows]
        totals[field] = sum(int(value) for value in values) if all(value is not None and int(value) >= 0 for value in values) else None
    statuses = {str(row.get("cost_status") or "unknown") for row in rows}
    if "unknown" in statuses or statuses - {"actual", "estimated", "included"}:
        totals["cost_usd"] = None
        totals["cost_status"] = "unknown"
    else:
        values = []
        for row in rows:
            status = row.get("cost_status")
            raw = row.get("actual_cost_usd") if status == "actual" else row.get(cost_field)
            if status == "included":
                raw = 0
            if raw is None or float(raw) < 0:
                totals["cost_usd"] = None
                totals["cost_status"] = "unknown"
                break
            values.append(float(raw))
        else:
            totals["cost_usd"] = round(sum(values), 8)
            totals["cost_status"] = "estimated" if "estimated" in statuses else "actual" if "actual" in statuses else "included"
    return totals


def _sum_sessions(rows, columns):
    if not rows:
        return {key: 0 for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens")} | {"cost_usd": 0.0, "cost_status": "no-activity"}
    rows = [dict(row) for row in rows]
    totals = {}
    for field in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"):
        if field not in columns or any(row.get(field) is None or int(row[field]) < 0 for row in rows):
            totals[field] = None
        else:
            totals[field] = sum(int(row[field]) for row in rows)
    if not {"estimated_cost_usd", "actual_cost_usd", "cost_status"} <= columns:
        return totals | {"cost_usd": None, "cost_status": "unknown"}
    statuses = {str(row.get("cost_status") or "unknown") for row in rows}
    if "unknown" in statuses or statuses - {"actual", "estimated", "included"}:
        return totals | {"cost_usd": None, "cost_status": "unknown"}
    values = []
    for row in rows:
        status = row["cost_status"]
        value = row.get("actual_cost_usd") if status == "actual" else row.get("estimated_cost_usd")
        if status == "included":
            value = 0
        if value is None or float(value) < 0:
            return totals | {"cost_usd": None, "cost_status": "unknown"}
        values.append(float(value))
    status = "estimated" if "estimated" in statuses else "actual" if "actual" in statuses else "included"
    return totals | {"cost_usd": round(sum(values), 8), "cost_status": status}


def _combine(main, auxiliary):
    result = {}
    for field in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"):
        result[field] = main[field] + auxiliary[field] if main[field] is not None and auxiliary[field] is not None else None
    if main["cost_usd"] is None or auxiliary["cost_usd"] is None:
        result["cost_usd"], result["cost_status"] = None, "unknown"
    else:
        result["cost_usd"] = round(main["cost_usd"] + auxiliary["cost_usd"], 8)
        statuses = {main["cost_status"], auxiliary["cost_status"]}
        statuses.discard("no-activity")
        result["cost_status"] = "estimated" if "estimated" in statuses else "actual" if "actual" in statuses else "included" if "included" in statuses else "no-activity"
    return result


def read_usage(profile, days, now=None):
    now = now or datetime.now(timezone.utc)
    cutoff = now - timedelta(days=days)
    since_utc = cutoff.replace(microsecond=0).isoformat().replace("+00:00", "Z")
    result = _empty_usage(days, since_utc)
    db = profile / "state.db"
    if db.is_symlink() or not db.is_file():
        return result
    try:
        uri = db.resolve().as_uri() + "?mode=ro"
        conn = sqlite3.connect(uri, uri=True, timeout=1)
        try:
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA query_only=ON")
            tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if "sessions" not in tables:
                return result
            session_columns = {row[1] for row in conn.execute("PRAGMA table_info(sessions)")}
            usage_columns = {row[1] for row in conn.execute("PRAGMA table_info(session_model_usage)")}
            required_session = {"id", "started_at"}
            if not required_session <= session_columns:
                return result
            main_fields = ("id", "started_at", "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "estimated_cost_usd", "actual_cost_usd", "cost_status")
            if not {"id", "started_at"} <= session_columns:
                return result
            select = ",".join(f'"{field}"' for field in main_fields if field in session_columns)
            main_rows = conn.execute(f"SELECT {select} FROM sessions WHERE started_at>=?", (cutoff.timestamp(),)).fetchall()
            has_usage = "session_model_usage" in tables
            required_usage = {"session_id", "task", "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"}
            if has_usage:
                has_usage = required_usage <= usage_columns
            usage_rows = []
            if has_usage:
                selected_usage = ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "estimated_cost_usd", "actual_cost_usd", "cost_status", "task", "session_id")
                projection = ",".join(
                    f'u."{field}"' if field in usage_columns else f'NULL AS "{field}"'
                    for field in selected_usage
                )
                usage_rows = conn.execute(
                    f"SELECT {projection} FROM session_model_usage u JOIN sessions s ON s.id=u.session_id "
                    "WHERE s.started_at>=? AND u.task!='' AND u.task!='voice_chat'",
                    (cutoff.timestamp(),),
                ).fetchall()
        finally:
            conn.close()
        main = _sum_sessions(main_rows, session_columns)
        main["label"] = "Сводные данные сессий; основной вызов и voice_chat"
        by_task = {}
        for task in sorted({str(row["task"]) for row in usage_rows}):
            by_task[task] = _sum_rows([row for row in usage_rows if row["task"] == task])
        auxiliary = _sum_rows(usage_rows) if has_usage else {key: None for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "cost_usd", "cost_status")}
        if not by_task and not main_rows:
            auxiliary = {key: 0 for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens")} | {"cost_usd": 0.0, "cost_status": "no-activity"}
        elif not by_task:
            auxiliary["cost_status"] = "unknown"
        complete = has_usage and bool(main_rows)
        if complete and not usage_rows:
            # Empty detail rows do not prove zero auxiliary usage on older sessions.
            complete = False
        if has_usage and "cost_status" not in usage_columns:
            auxiliary["cost_usd"], auxiliary["cost_status"] = None, "unknown"
        combined = _combine(main, auxiliary) if complete else {key: None for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "cost_usd") } | {"cost_status": "unknown"}
        result.update(combined)
        result["main"] = main
        result["totals_complete"] = complete
        result["auxiliary"] = auxiliary
        result["auxiliary_by_task"] = by_task
        learning = by_task.get("plugin_side_question:tiit-learning")
        if learning is None:
            learning = {key: None for key in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "cost_usd")} | {"cost_status": "no-activity" if not main_rows else "unknown"}
            if not main_rows:
                for field in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"):
                    learning[field] = 0
                learning["cost_usd"] = 0.0
        result["learning"] = learning
        return result
    except (OSError, sqlite3.Error, ValueError, TypeError):
        return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, type=Path)
    parser.add_argument("--days", required=True, type=int, choices=(7, 30, 90))
    args = parser.parse_args(argv)
    profile = args.profile.absolute()
    local_app_data = os.environ.get("LOCALAPPDATA")
    baseline = Path(local_app_data) / "Hermes-TIIT-Panel" / "experience" / "state" / "baseline.json" if local_app_data else None
    skills = list_skills(profile, baseline)
    usage = read_usage(profile, args.days)
    print(json.dumps({"skills": skills, "usage": usage}, ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
