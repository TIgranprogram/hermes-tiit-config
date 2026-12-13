"""Publish one owner-selected website login via the native Hermes profile vault.

Only the panel's vault helper invokes this module. It is not a model tool. The
browser_vault tool owns page inspection, exact origin checks and password filling.
"""
import os
import re
import stat
from contextlib import contextmanager
from pathlib import Path


def _location(profile):
    profile = Path(profile)
    if (not profile.is_absolute() or ".." in profile.parts or profile.name.casefold() != "tiit"
            or (os.name == "nt" and profile.drive.startswith("\\\\"))):
        raise ValueError
    root = profile / "vault"
    for directory in (*reversed(profile.parents), profile, root):
        try:
            info = directory.lstat()
        except FileNotFoundError:
            if directory == root:
                break
            raise
        if not stat.S_ISDIR(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            raise ValueError
    for name in ("vault.json.enc", "vault.key", "vault.keyref", ".vault.lock"):
        try:
            info = (root / name).lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or getattr(info, "st_file_attributes", 0) & 0x400:
            raise ValueError
    return root


@contextmanager
def _native(profile):
    root = _location(profile)
    previous = os.environ.get("HERMES_HOME")
    os.environ["HERMES_HOME"] = str(root.parent)
    try:
        from hermes_constants import reset_hermes_home_override, set_hermes_home_override
        token = set_hermes_home_override(root.parent)
        try:
            from agent.vault_store import VaultStore, normalize_origin, configured_key_storage
            yield VaultStore(root), normalize_origin, configured_key_storage
        finally:
            reset_hermes_home_override(token)
    finally:
        if previous is None:
            os.environ.pop("HERMES_HOME", None)
        else:
            os.environ["HERMES_HOME"] = previous


def _operate(profile, entry, action):
    try:
        origin = entry["origin"]
        username = entry["username"]
        label = entry["label"]
        if (not origin.startswith("https://") or not username.strip() or not label.strip()
                or username != username.strip() or label != label.strip()):
            raise ValueError
        with _native(profile) as (store, normalize, configured_storage):
            if normalize(origin) != origin:
                raise ValueError
            if action == "publish":
                password = entry["secret"]
                if not password or password in (username, label, origin):
                    raise ValueError
                keychain = configured_storage() == "keychain"
                if keychain:
                    from agent.vault_keychain import os_keyring
                    os_keyring()
                    if store.key_location()["storage"] == "file":
                        raise ValueError
                kind = ("email" if "@" in username else
                        "phone" if re.fullmatch(r"\+[0-9]{7,15}", username) else "username")
                item = store.add_item("login", label, {
                    "identifier": username, "identifier_type": kind, "password": password,
                }, origin=origin)
                # Hermes may fall back to a file if the system store was unavailable.
                if keychain and store.key_location()["storage"] != "keychain":
                    store.remove_item(item.id)
                    raise ValueError
                return item.id
            handle = entry["native_handle"]
            if not re.fullmatch(r"vault_[0-9a-f]{12}", handle):
                raise ValueError
            item = store.get_meta(handle)
            if item is None:
                return False
            if (item.id, item.kind, item.origin, item.label, item.identifier) != (
                    handle, "login", origin, label, username):
                raise ValueError
            if action == "revoke" and not store.remove_item(handle) and store.get_meta(handle) is not None:
                raise ValueError
            return True
    except Exception:
        # Do not chain library exceptions or include user data in the UI response.
        pass
    raise RuntimeError("Не удалось изменить привязку к сейфу Hermes.")


def publish(profile, entry):
    return _operate(profile, entry, "publish")


def revoke(profile, entry):
    _operate(profile, entry, "revoke")


def is_linked(profile, entry):
    return _operate(profile, entry, "check")
