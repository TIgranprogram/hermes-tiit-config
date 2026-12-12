"""Local account metadata, display names and profile-owned Codex priority."""

import argparse
import base64
import json
import os
import re
import sys
import time
from collections import Counter
from pathlib import Path


CODEX = "openai-codex"
PREFERENCE = "Основной аккаунт используется первым. Если он недоступен, Hermes может использовать другой."
ROOT_POOL = "Аккаунты унаследованы из общего пула. Первый вход в tiit создаст собственный пул профиля."
STRATEGY = "Основной аккаунт можно задать при стратегии fill_first. Текущая стратегия Hermes сохранена."
SUPPORTED_VERSIONS = {"0.23.4", "0.23.6", "1.0.2"}
API_VARS = {
    "anthropic": ("ANTHROPIC_API_KEY", "ANTHROPIC_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"),
    "openrouter": ("OPENROUTER_API_KEY",),
    "deepseek": ("DEEPSEEK_API_KEY",),
}
ACCOUNT_ID = re.compile(r"[A-Za-z0-9_-]{1,64}\Z")
TECHNICAL_LABEL = re.compile(
    r"(?:openai-codex-oauth-\d+|device_code|(?:manual:)?[a-z_]*pkce|tbd|unknown|n/?a|none|null|[-—]+)\Z",
    re.I,
)
EMAIL = re.compile(r"[^\s@]+@[^\s@]+\.[^\s@]+\Z")
LABEL_FILE = ".tiit-account-labels.json"
REMOVABLE_SOURCES = {"manual:loopback_pkce", "manual:device_code"}
REMOVE_OWN = "Удалить можно только отдельное подключение в собственном пуле профиля tiit."
REMOVE_LAST = "Сначала добавьте ещё один собственный вход. После удаления последнего Hermes может снова использовать общий или сохранённый вход."
REMOVE_LABELS = "Не удалось прочитать локальные названия аккаунтов. Подключение сохранено."


def value_present(value):
    return isinstance(value, str) and bool(value.strip())


def read_store(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8-sig"))
    except FileNotFoundError:
        return {}
    if not isinstance(data, dict):
        raise ValueError("Invalid auth store")
    return data


def provider_rows(store, provider):
    pool = store.get("credential_pool", {})
    if not isinstance(pool, dict):
        raise ValueError("Invalid pool")
    rows = pool.get(provider, [])
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise ValueError("Invalid credential rows")
    return rows


def provider_state(store, provider):
    providers = store.get("providers", store.get("systems", {}))
    if not isinstance(providers, dict):
        raise ValueError("Invalid provider state")
    name = "nous_portal" if provider == "nous" and "providers" not in store else provider
    state = providers.get(name, {})
    if not isinstance(state, dict):
        raise ValueError("Invalid provider state")
    return state


def account_state(row, sole_credential):
    if row.get("last_status") == "dead" or not value_present(row.get("access_token")):
        return "needs_login"
    if row.get("last_status") == "exhausted":
        # An explicit epoch is the normal on-disk form. Other times and legacy rows
        # without a reset use the installed runtime's own quota-window calculation.
        until = row.get("last_error_reset_at")
        if not isinstance(until, (float, int)):
            from agent.credential_pool import PooledCredential, _exhausted_until
            until = _exhausted_until(PooledCredential.from_dict(CODEX, row), sole_credential=sole_credential)
        if until is not None and until > time.time():
            return "cooling"
    return "saved"


def inherited_copy_ids(rows, root_rows):
    # Hermes heals old clones on load_pool when local and root OAuth rows share an
    # ID or a generation of the same grant. A copied row isn't an independent preference.
    root_identity = {(key, row[key]) for row in root_rows if row.get("auth_type") == "oauth"
                     for key in ("id", "access_token", "refresh_token") if value_present(row.get(key))}
    return {row["id"] for row in rows if value_present(row.get("id"))
            and any((key, row.get(key)) in root_identity for key in ("id", "access_token", "refresh_token")
                    if value_present(row.get(key)))}


def credential_secrets(rows):
    return {row[key] for row in rows for key in ("access_token", "refresh_token", "id_token", "agent_key")
            if value_present(row.get(key))}


def codex_secrets(*stores):
    secrets = set()
    for store in stores:
        secrets.update(credential_secrets(provider_rows(store, CODEX)))
        tokens = provider_state(store, CODEX).get("tokens")
        if isinstance(tokens, dict):
            secrets.update(credential_secrets([tokens]))
    return secrets


def read_account_labels(profile):
    path = profile / LABEL_FILE
    if path.is_symlink():
        raise ValueError("Unexpected local account label path")
    labels = read_store(path)
    if any(not ACCOUNT_ID.fullmatch(key) or not isinstance(value, str) for key, value in labels.items()):
        raise ValueError("Invalid local account labels")
    return labels


def safe_display_name(value, secrets):
    if not isinstance(value, str) or any(secret in value for secret in secrets):
        return ""
    name = " ".join("".join(c if c.isprintable() else " " for c in value).split())
    return name[:80] if name and not any(secret in name for secret in secrets) else ""


def identity_claims(token):
    if not isinstance(token, str) or len(token) > 65536 or token.count(".") != 2:
        return {}
    encoded = token.split(".")[1]
    try:
        claims = json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))
    except (ValueError, RecursionError):
        return {}
    return claims if isinstance(claims, dict) else {}


def readable_name(value, row, secrets):
    name = safe_display_name(value, secrets)
    if name in (row.get("id"), row.get("source")) or TECHNICAL_LABEL.fullmatch(name):
        return ""
    return name


def account_name(row, secrets):
    # Display the allowlisted names and emails from this saved grant only.
    # Decoding JWTs here never authenticates the account.
    names, emails = [], []
    for token_field in ("access_token", "id_token"):
        claims = identity_claims(row.get(token_field))
        profile = claims.get("https://api.openai.com/profile")
        for data in (profile if isinstance(profile, dict) else {}, claims):
            names.extend(data.get(key) for key in ("name", "preferred_username"))
            emails.extend(data.get(key) for key in ("email", "upn"))
    name = next((name for value in names if (name := readable_name(value, row, secrets))), "")
    email = next((email for value in emails if EMAIL.fullmatch(email := readable_name(value, row, secrets))), "")
    label = readable_name(row.get("label"), row, secrets)
    automatic = not label or label.casefold() == name.casefold()
    return label or name or email, email if automatic else ""


def codex_principal(row):
    claims = identity_claims(row.get("access_token"))
    auth = claims.get("https://api.openai.com/auth")
    if isinstance(auth, dict):
        account_id, subject = auth.get("chatgpt_account_id"), claims.get("sub")
        if value_present(account_id) and value_present(subject):
            return account_id.strip(), subject.strip()
    return None


def removal_reasons(rows, local, shared, copied_ids, writable, scope):
    states = [provider_state(store, CODEX).get("tokens") for store in (local, shared)]
    singletons = [tokens for tokens in states if isinstance(tokens, dict)
                  and any(value_present(tokens.get(key)) for key in ("access_token", "refresh_token"))]
    ids = Counter(row.get("id") for row in rows if isinstance(row.get("id"), str))
    reasons = {}
    independent = set()
    for row in rows:
        account_id = row.get("id")
        if not isinstance(account_id, str) or row.get("auth_type") != "oauth":
            continue
        source = row.get("source")
        reason = ""
        if scope != "profile" or account_id in copied_ids:
            reason = REMOVE_OWN
        elif not writable:
            reason = "Удаление доступно из пульта, которому принадлежит профиль tiit, в поддерживаемой версии Hermes."
        elif ids[account_id] != 1:
            reason = "Hermes не подтвердил однозначную запись в пуле."
        elif not isinstance(source, str) or source not in REMOVABLE_SOURCES:
            reason = "Подключение связано с источником Hermes. Удаление строки может восстановить вход или затронуть другие записи."
        else:
            principal = codex_principal(row) if source == "manual:device_code" else None
            for singleton in singletons:
                shares_pair = any(value_present(row.get(key)) and row[key] == singleton.get(key)
                                  for key in ("access_token", "refresh_token"))
                other = codex_principal(singleton) if source == "manual:device_code" else None
                possible_alias = source == "manual:device_code" and (
                    not principal or not other or principal == other)
                if shares_pair or possible_alias:
                    reason = "Запись может использовать тот же вход, что и одиночное подключение Hermes."
                    break
        reasons[account_id] = reason
        if (not reason and ACCOUNT_ID.fullmatch(account_id) and row.get("last_status") != "dead"
                and value_present(row.get("access_token"))):
            independent.add(account_id)
    return {account_id: reason or (REMOVE_LAST if not independent - {account_id} else "")
            for account_id, reason in reasons.items()}


def name_accounts(accounts):
    counts = Counter(account["label"].casefold() for account in accounts)
    for account in accounts:
        if counts[account["label"].casefold()] > 1 and account["_email"]:
            account["label"] = account["_email"]
    counts = Counter(account["label"].casefold() for account in accounts)
    # A preference change reorders the rows. Number the names by stable ID so
    # labels still refer to the same account after refreshing the list.
    named = set()
    numbered = sorted(enumerate(sorted(accounts, key=lambda a: a["id"]), 1), key=lambda x: not x[1]["_custom"])
    for number, account in numbered:
        label = account["label"]
        if not label:
            label = "Аккаунт ChatGPT" if len(accounts) == 1 else f"Аккаунт ChatGPT №{number}"
        elif counts[label.casefold()] > 1 and not account["_custom"]:
            label = f"{label} (№{number})"
        while label.casefold() in named:
            label = f"{label} (№{number})"
        named.add(label.casefold())
        account["label"] = label
        account.pop("_custom")
        account.pop("_email")


def display_accounts(rows, provider, scope, strategy, writable, copied_ids=(), secrets=(),
                     labels=None, can_rename=False, remove_reasons=None):
    accounts = []
    seen = set()
    secrets = credential_secrets(rows).union(secrets)
    ranks = [row.get("priority", 0) for row in rows]
    if not all(type(rank) is int and rank >= 0 for rank in ranks):
        raise ValueError("Invalid priorities")
    first = min(ranks, default=None)
    sole = sum(row.get("last_status") != "dead" for row in rows) <= 1
    for row in rows:
        if row.get("auth_type") != "oauth":
            continue
        account_id = row.get("id")
        if (not isinstance(account_id, str) or not ACCOUNT_ID.fullmatch(account_id)
                or any(secret in account_id for secret in secrets)):
            raise ValueError("Invalid account ID")
        if account_id in seen:
            raise ValueError("Ambiguous account ID")
        seen.add(account_id)
        custom = readable_name((labels or {}).get(account_id), row, secrets)
        label, email = (custom, "") if custom else account_name(row, secrets)
        remove_reason = (remove_reasons or {}).get(account_id, REMOVE_OWN)
        state = account_state(row, sole)
        preferred = (strategy == "fill_first" and row.get("priority", 0) == first and ranks.count(first) == 1
                     and account_id not in copied_ids)
        accounts.append(dict(id=account_id, label=label, provider=provider, scope=scope,
                             state=state, preferred=preferred, _email=email, _custom=bool(custom),
                             canRemove=not remove_reason, removeReason=remove_reason,
                             canRename=can_rename and scope == "profile" and account_id not in copied_ids,
                             canPrefer=writable and len(rows) > 1 and scope == "profile" and strategy == "fill_first"
                             and state == "saved" and account_id not in copied_ids))
    name_accounts(accounts)
    return accounts


def payload(provider, state, message, *, can_add=False, accounts=()):
    return dict(provider=provider, state=state, message=message, canAdd=can_add,
                canSelect=False, canPrefer=any(row["canPrefer"] for row in accounts), guest=False,
                selectionMode="preferred" if provider == CODEX else "none", accounts=list(accounts))


def inspect_accounts(action, profile, root, provider, *, supports_add, env_value, guest_active,
                     strategy="unknown"):
    if provider not in (CODEX, "nous", *API_VARS):
        return payload(provider, "unknown" if action == "Status" else "unsupported",
                       "Локальная проверка этого провайдера недоступна.")
    if action == "List" and provider != CODEX:
        return payload(provider, "unsupported", "Список отдельных аккаунтов поддерживается для ChatGPT / Codex.")
    local = read_store(profile / "auth.json")
    local_rows = provider_rows(local, provider)
    local_state = provider_state(local, provider)
    state = local_state
    scope = "profile" if local_rows else "root"
    root_store = read_store(root / "auth.json") if action == "List" or not local_rows or not state else {}
    rows = local_rows or provider_rows(root_store, provider)
    if not state:
        state = provider_state(root_store, provider)
    if action == "List":
        root_rows = provider_rows(root_store, provider)
        copied_ids = inherited_copy_ids(local_rows, root_rows)
        secrets = codex_secrets(local, root_store)
        can_rename = supports_add
        labels = {}
        reasons = removal_reasons(rows, local, root_store, copied_ids, supports_add, scope)
        if scope == "profile":
            try:
                labels = read_account_labels(profile)
            except (OSError, ValueError):
                can_rename = False
                reasons = {account_id: reason or REMOVE_LABELS for account_id, reason in reasons.items()}
        accounts = display_accounts(rows, provider, scope, strategy, supports_add, copied_ids, secrets,
                                    labels, can_rename, reasons)
        message = ROOT_POOL if accounts and scope == "root" else STRATEGY if strategy != "fill_first" else PREFERENCE
        if not accounts:
            tokens = state.get("tokens")
            if not rows and isinstance(tokens, dict) and value_present(tokens.get("access_token")):
                scope = "profile" if local_state else "root"
                label, _ = account_name({**tokens, "label": state.get("label")}, secrets)
                accounts = [dict(id="singleton", label=label or "Аккаунт ChatGPT", provider=provider, scope=scope,
                                 state="saved", preferred=True, canPrefer=False, canRename=False,
                                 canRemove=False, removeReason=REMOVE_OWN)]
                message = (ROOT_POOL if scope == "root" else
                           "Сохранённый вход ChatGPT используется для этого профиля.")
            else:
                message = "В пуле нет отдельных аккаунтов ChatGPT."
        elif copied_ids:
            message = "В профиле есть копия общей авторизации. Для отдельного аккаунта выполните новый вход."
        elif len(accounts) == 1 and accounts[0]["state"] == "saved" and scope == "profile":
            message = "Этот вход ChatGPT используется для профиля tiit."
        return payload(provider, "saved" if accounts else "missing", message,
                       can_add=supports_add, accounts=accounts)
    guest = False
    if provider == CODEX:
        tokens = state.get("tokens", {})
        if not isinstance(tokens, dict):
            raise ValueError("Invalid token record")
        saved = value_present(tokens.get("access_token")) and value_present(tokens.get("refresh_token"))
        saved = saved or any(value_present(row.get("access_token")) for row in rows)
    elif provider == "nous":
        has_named_grant = any(row.get("auth_method") != "anonymous" and value_present(row.get("access_token"))
                              for row in rows)
        if state.get("auth_method") == "anonymous":
            guest = guest_active(state) and not has_named_grant
            saved = guest
        else:
            saved = any(value_present(state.get(key)) for key in ("access_token", "refresh_token"))
        saved = saved or has_named_grant
    else:
        saved = any(value_present(row.get("access_token")) for row in rows)
        for name in API_VARS[provider]:
            value = env_value(name)
            if value_present(value) and not value.lstrip().startswith("op://"):
                saved = True
                break
    message = "Подключение сохранено локально." if saved else "Сохранённое подключение не найдено."
    result = payload(provider, "saved" if saved else "missing", message,
                     can_add=supports_add and (provider == CODEX or (provider == "nous" and not saved)))
    result["guest"] = guest
    return result


def read_strategy(profile):
    # load_config_readonly() creates profile directories and a last-known-good backup.
    # For display read the single local setting and its managed override without touching either.
    import hermes_yaml as yaml
    from hermes_cli import managed_scope
    try:
        try:
            config = yaml.safe_load((profile / "config.yaml").read_text(encoding="utf-8-sig")) or {}
        except FileNotFoundError:
            config = {}
        strategy = "fill_first"
        for source in (config, managed_scope.load_managed_config(strict=True)):
            setting = source.get("credential_pool_strategies", {}).get(CODEX, strategy)
            strategy = setting.strip().lower()
        return strategy
    except (OSError, ValueError, AttributeError, yaml.YAMLError):
        return "unknown"


def prefer_account(profile, account_id, scope, writable):
    from agent.credential_pool import CredentialPool, PooledCredential
    from hermes_cli import auth

    if not writable or scope != "profile" or not ACCOUNT_ID.fullmatch(account_id or ""):
        return False, "Выберите доступный аккаунт из собственного пула профиля tiit."
    # Lock before checking ownership/identity. A deletion must never turn a numeric ID into
    # an index or turn an empty local pool into a write to the inherited root pool.
    if auth._auth_file_path().resolve() != (profile / "auth.json").resolve():
        return False, "Не удалось подтвердить хранилище профиля tiit."
    with auth._auth_store_lock():
        raw = read_store(profile / "auth.json")
        rows = provider_rows(raw, CODEX)
        strategy = read_strategy(profile)
        root_path = auth._global_auth_file_path()
        if root_path is None or root_path.resolve() == (profile / "auth.json").resolve():
            return False, "Не удалось подтвердить отдельное хранилище профиля tiit."
        copied_ids = inherited_copy_ids(rows, provider_rows(read_store(root_path), CODEX))
        selectable = display_accounts(rows, CODEX, "profile", strategy, writable, copied_ids)
        match = next((row for row in selectable if row["id"] == account_id), None)
        if not match:
            return False, "Аккаунт больше не найден в профиле tiit."
        if account_id in copied_ids:
            return False, "Эта запись дублирует общую авторизацию. Добавьте собственный аккаунт профиля."
        if strategy != "fill_first":
            return False, STRATEGY
        if match["preferred"] and match["state"] == "saved":
            return True, PREFERENCE
        if not match["canPrefer"]:
            return False, "Этот аккаунт сейчас недоступен для выбора. Обновите список и проверьте состояние входа."
        # Use the same native move_entry operation as auth priority; never run load_pool's
        # heal/seed across the shared root just to move an existing, exact local ID.
        entries = [PooledCredential.from_dict(CODEX, row) for row in rows]
        ids = [entry.id for entry in entries]
        if len(set(ids)) != len(rows) or any(entry.id != row.get("id") for entry, row in zip(entries, rows)):
            return False, "Hermes не подтвердил однозначный список аккаунтов."
        # The native writer may migrate older store formats. Defer that unrelated change
        # to Hermes itself; moving a priority should preserve every existing credential.
        if auth._load_auth_store().get("providers", {}) != raw.get("providers", {}):
            return False, "Для изменения порядка сначала обновите формат подключений через Hermes."
        for entry, original in zip(entries, rows):
            serialized = entry.to_dict()
            if any(serialized.get(key) != value for key, value in original.items()):
                return False, "Текущая версия Hermes меняет формат этой записи. Порядок не изменён."
        native = CredentialPool(CODEX, entries)
        if native._strategy != "fill_first":
            return False, STRATEGY
        native._persisted_token_pairs = auth._token_pairs_by_id(rows)
        moved = native.move_entry(account_id, 0)
        after = provider_rows(read_store(profile / "auth.json"), CODEX)
        if (moved is None or moved.id != account_id or moved.priority != 0
                or len(after) != len(ids) or set(ids) != {row.get("id") for row in after}
                or [row["id"] for row in after if row.get("priority") == 0] != [account_id]):
            return False, "Hermes не подтвердил порядок аккаунтов. Обновите список."
        return True, PREFERENCE


def rename_account(profile, root, account_id, scope, label, writable):
    from hermes_cli import auth

    unavailable = "Переименовать можно отдельный аккаунт из собственного пула профиля tiit."
    if not writable or scope != "profile" or not ACCOUNT_ID.fullmatch(account_id or ""):
        return False, unavailable
    if not value_present(label) or not label.strip().isprintable() or len(" ".join(label.split())) > 80:
        return False, "Введите название аккаунта длиной от 1 до 80 символов."
    auth_path = profile / "auth.json"
    if auth_path.is_symlink() or auth._auth_file_path().resolve() != auth_path.resolve():
        return False, "Не удалось подтвердить хранилище профиля tiit."
    try:
        # Revalidate the exact ID under the same lock used by Hermes writers.
        # Rename processes also serialize sidecar updates with this lock.
        with auth._auth_store_lock():
            local = read_store(auth_path)
            shared = read_store(root / "auth.json")
            rows = provider_rows(local, CODEX)
            copied_ids = inherited_copy_ids(rows, provider_rows(shared, CODEX))
            entries = [row for row in rows if row.get("id") == account_id and row.get("auth_type") == "oauth"]
            if len(entries) != 1 or account_id in copied_ids:
                return False, unavailable
            secrets = codex_secrets(local, shared)
            label = readable_name(label, entries[0], secrets)
            if not label:
                return False, "Введите название аккаунта без технических меток и данных авторизации."
            labels = read_account_labels(profile)
            accounts = display_accounts(rows, CODEX, "profile", "unknown", False, copied_ids, secrets, labels)
            if any(row["id"] != account_id and row["label"].casefold() == label.casefold() for row in accounts):
                return False, "Это название уже используется. Введите другое название."
            if labels.get(account_id) != label:
                labels[account_id] = label
                auth._save_private_json(profile / LABEL_FILE, labels, fsync_dir=True)
    except (OSError, ValueError):
        return False, "Не удалось сохранить локальное название аккаунта."
    return True, "Название аккаунта сохранено."


def remove_account(profile, root, account_id, scope, writable):
    from hermes_cli import auth

    if not writable or scope != "profile" or not ACCOUNT_ID.fullmatch(account_id or ""):
        return False, REMOVE_OWN
    auth_path = profile / "auth.json"
    root_path = root / "auth.json"
    native_root = auth._global_auth_file_path()
    if (auth_path.is_symlink() or auth._auth_file_path().resolve() != auth_path.resolve()
            or native_root is None or native_root.resolve() != root_path.resolve()
            or auth_path.resolve() == root_path.resolve()):
        return False, "Не удалось подтвердить отдельное хранилище профиля tiit."
    try:
        with auth._auth_store_lock():
            local = read_store(auth_path)
            shared = read_store(root_path)
            rows = provider_rows(local, CODEX)
            copied_ids = inherited_copy_ids(rows, provider_rows(shared, CODEX))
            reasons = removal_reasons(rows, local, shared, copied_ids, writable, scope)
            selectable = display_accounts(rows, CODEX, scope, "unknown", False, copied_ids,
                                          codex_secrets(local, shared), remove_reasons=reasons)
            target = next((row for row in selectable if row["id"] == account_id), None)
            if target is None:
                return False, "Запись уже удалена или больше не найдена в профиле tiit."
            if not target["canRemove"]:
                return False, target["removeReason"]
            try:
                labels = read_account_labels(profile)
            except (OSError, ValueError):
                return False, REMOVE_LABELS
            # The native CLI's source cleanup can delete a singleton even when
            # the selected manual grant is independent. Replace only this row
            # in the locked snapshot and preserve all sibling data verbatim.
            local["credential_pool"][CODEX] = [row for row in rows if row.get("id") != account_id]
            auth._save_private_json(auth_path, local, fsync_dir=True)
            if account_id in labels:
                del labels[account_id]
                try:
                    auth._save_private_json(profile / LABEL_FILE, labels, fsync_dir=True)
                except (OSError, ValueError):
                    return True, "Подключение удалено, но его локальное название не удалось очистить."
    except (OSError, ValueError):
        return False, "Не удалось удалить локальную запись подключения."
    return True, "Подключение удалено из профиля tiit."


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["List", "Status", "Prefer", "Rename", "Remove"])
    parser.add_argument("--provider", required=True)
    parser.add_argument("--profile", type=Path)
    parser.add_argument("--account-id")
    parser.add_argument("--scope")
    parser.add_argument("--account-label")
    args = parser.parse_args()
    provider = args.provider if re.fullmatch("[a-z0-9][a-z0-9_-]{0,63}", args.provider) else "unknown"
    mutation = args.action in ("Prefer", "Rename", "Remove")
    try:
        from hermes_constants import get_default_hermes_root, named_profile_is_live

        root = get_default_hermes_root()
        profile = root / "profiles" / "tiit"
        if args.profile and args.profile.resolve() != profile.resolve():
            raise ValueError("Unexpected profile")
        if not named_profile_is_live(profile):
            result = payload(provider, "missing_profile" if args.action == "List" else "unknown",
                             "Профиль tiit не установлен.")
        else:
            os.environ["HERMES_HOME"] = str(profile)
            from hermes_cli import __version__
            from hermes_cli.anon_auth import free_inference_active
            from hermes_cli.config import get_env_value_prefer_dotenv
            from hermes_cli.profile_distribution import read_manifest
            manifest = read_manifest(profile)
            owned = bool(manifest and manifest.source and Path(manifest.source).is_absolute()
                         and Path(manifest.source).resolve() == Path(__file__).resolve().parent)
            writable = __version__ in SUPPORTED_VERSIONS and owned
            if args.action == "Prefer":
                if provider == CODEX:
                    ok, message = prefer_account(profile, args.account_id, args.scope, writable)
                else:
                    ok, message = False, "Этот провайдер не поддерживает выбор основного аккаунта."
            elif args.action == "Rename":
                if provider == CODEX:
                    ok, message = rename_account(profile, root, args.account_id, args.scope, args.account_label, writable)
                else:
                    ok, message = False, "Для этого провайдера переименование аккаунта недоступно."
            elif args.action == "Remove":
                if provider == CODEX:
                    ok, message = remove_account(profile, root, args.account_id, args.scope, writable)
                else:
                    ok, message = False, "Для этого провайдера удаление отдельной записи недоступно."
            action = "List" if mutation else args.action
            strategy = read_strategy(profile) if action == "List" and provider == CODEX else "unknown"
            result = inspect_accounts(action, profile, root, provider, supports_add=writable, strategy=strategy,
                                      env_value=get_env_value_prefer_dotenv, guest_active=free_inference_active)
            if action == "List" and provider == CODEX and not writable:
                result["message"] = ("Изменения доступны из пульта, которому принадлежит профиль tiit." if not owned
                                     else "В этой версии Hermes доступен просмотр. Изменения требуют проверенной версии Hermes.")
            if mutation:
                if args.action == "Remove" and ok and any(row["id"] == args.account_id
                                                          and row["scope"] == args.scope for row in result["accounts"]):
                    ok, message = False, "Hermes снова сохранил эту запись. Закройте чаты этого профиля и обновите список."
                result.update(ok=ok, message=message)
    except Exception:
        # Native diagnostic text can contain credential material. Only return fixed messages to the UI.
        result = payload(provider, "unknown", "Не удалось прочитать локальные данные подключения.")
    if mutation:
        result.setdefault("ok", False)
    print(json.dumps(result, ensure_ascii=True, separators=(",", ":")))
    return int(result.get("ok") is False)


if __name__ == "__main__":
    sys.exit(main())
