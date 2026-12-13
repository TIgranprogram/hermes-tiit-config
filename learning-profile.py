#!/usr/bin/env python3
"""Install or refresh the TIIT learning plugin and migrate only its profile settings."""
import argparse
import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

import hermes_cli

# The Windows editable install exposes hermes_cli, while the normal Hermes
# entrypoint also adds its checkout for top-level modules such as hermes_yaml.
sys.path.insert(0, str(Path(hermes_cli.__file__).resolve().parents[1]))

from hermes_cli.config import require_readable_config_before_write
from hermes_cli.config_backend import write_config_keys

PLUGIN = "tiit-learning"
CAPABILITY = "llm.side_question"
FILES = ("check_history.py", "max-status.ps1", "web_session.py", "max_files.py", "max_chat.py",
         "__init__.py", "plugin.yaml")
EXPERIENCE_POINTER = ".tiit-experience-launch.json"
ACTIVE_REVISION = ".tiit-learning-active"


def safe_path(path):
    for part in (path, *path.parents):
        try:
            attributes = getattr(part.lstat(), "st_file_attributes", 0)
        except FileNotFoundError:
            continue
        if part.is_symlink() or attributes & 0x400:
            raise OSError("Profile paths must be regular files and directories.")


def mapping(config, key):
    value = config.get(key, {})
    if not isinstance(value, dict):
        raise ValueError(f"{key} must be a mapping.")
    return value


def sequence(config, key):
    value = config.get(key, [])
    if not isinstance(value, list):
        raise ValueError(f"{key} must be a list.")
    return value


def replace_file(path, data):
    if path.is_file() and path.read_bytes() == data:
        return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temp = Path(stream.name)
        stream.write(data)
    try:
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def activate_profile(profile, revision):
    """Refresh a running Hermes backend only for the target TIIT profile."""
    if profile.name != "tiit" or profile.parent.name != "profiles":
        return
    receipt = profile / ACTIVE_REVISION
    safe_path(receipt)
    if receipt.is_file() and receipt.stat().st_size == len(revision) and receipt.read_bytes() == revision:
        return

    from agent.deadline import run_bounded_sync
    from gateway.status import get_running_pid
    from hermes_cli.plugins_activation import _serve_backend_record, activate_plugin_now
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override

    def activate():
        root = profile.parent.parent
        gateway_running = any(get_running_pid(home / "gateway.pid", cleanup_stale=False) for home in (profile, root))
        if not (gateway_running or _serve_backend_record()):
            # Cold starts discover plugins directly from profile configuration.
            return True
        outcome = activate_plugin_now(PLUGIN, in_process=False)
        active = outcome.get("activation") or {}
        return bool(active) and not (
            active.get("load_error") or active.get("missing_dependencies")
        )

    token = set_hermes_home_override(profile)
    try:
        for _ in range(2):
            try:
                activation = run_bounded_sync(activate, 4, label="tiit-plugin-refresh")
            except Exception:
                continue
            if activation.value is True:
                replace_file(receipt, revision)
                return
    finally:
        reset_hermes_home_override(token)
    print("Настройки обучения сохранены. Работающий Hermes пока не подтвердил обновление плагина.",
          file=sys.stderr)


def install(profile, source, pointer=None):
    config_path = profile / "config.yaml"
    safe_path(config_path)
    if not config_path.is_file():
        raise OSError("Run installation for an existing TIIT profile with config.yaml.")
    config = require_readable_config_before_write(config_path)
    plugins = mapping(config, "plugins")
    enabled = sequence(plugins, "enabled")
    disabled = sequence(plugins, "disabled")
    entry = mapping(mapping(plugins, "entries"), PLUGIN)
    sequence(entry, "granted_capabilities")
    skills = mapping(config, "skills")
    updates = {}
    if skills.get("creation_nudge_interval") != 0:
        updates["skills.creation_nudge_interval"] = 0
    if PLUGIN not in disabled:
        if PLUGIN not in enabled:
            updates["plugins.enabled"] = [*enabled, PLUGIN]
        if "granted_capabilities" not in entry:
            updates[f"plugins.entries.{PLUGIN}.granted_capabilities"] = [CAPABILITY]

    destination = profile / "plugins" / PLUGIN
    payload = [(destination / name, (source / name).read_bytes()) for name in FILES]
    revision = hashlib.sha256(b"\0".join(data for _, data in payload)).hexdigest().encode("ascii")
    if pointer is not None:
        payload.append((profile / EXPERIENCE_POINTER, json.dumps(pointer).encode("utf-8")))
    for path, _ in payload:
        safe_path(path)
    destination.mkdir(parents=True, exist_ok=True)
    for path, data in payload:
        replace_file(path, data)
    if updates:
        write_config_keys(config_path, updates)
    granted = updates.get(f"plugins.entries.{PLUGIN}.granted_capabilities", entry.get("granted_capabilities", ()))
    if PLUGIN not in disabled and CAPABILITY in granted:
        activate_profile(profile, revision)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, type=Path)
    parser.add_argument("--experience-script", type=Path)
    parser.add_argument("--powershell-path", type=Path)
    args = parser.parse_args()
    try:
        source = Path(__file__).absolute().parent
        pointer = None
        if args.experience_script or args.powershell_path:
            system_root = os.environ.get("SystemRoot")
            shell = Path(system_root or "") / "System32/WindowsPowerShell/v1.0/powershell.exe"
            if (
                not system_root or args.powershell_path != shell
                or args.experience_script != source / "experience.ps1"
            ):
                raise ValueError("The launch paths must point to the TIIT distribution and Windows PowerShell.")
            for path in (args.experience_script, args.powershell_path):
                safe_path(path)
                if not path.is_file():
                    raise OSError("The private sync launcher is unavailable.")
            pointer = {"script": str(args.experience_script), "powershell": str(args.powershell_path)}
        install(args.profile.absolute(), source / "plugins" / PLUGIN, pointer)
    except (OSError, ValueError):
        parser.exit(1, "Не удалось безопасно обновить локальные настройки обучения TIIT.\n")


if __name__ == "__main__":
    main()
