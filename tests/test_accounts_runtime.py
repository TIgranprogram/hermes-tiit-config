"""Metadata, ownership and preference tests with synthetic credentials only."""

import importlib.util
import base64
import json
import os
import socket
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


HELPER = Path(__file__).resolve().parents[1] / "accounts-runtime.py"
spec = importlib.util.spec_from_file_location("accounts_runtime", HELPER)
accounts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(accounts)
PROVIDER = accounts.CODEX


def grant(account_id, priority, **extra):
    return dict(id=account_id, label=f"Account {account_id}", auth_type="oauth", priority=priority,
                source="manual:loopback_pkce", access_token=f"synthetic-access-{account_id}",
                refresh_token=f"synthetic-refresh-{account_id}", **extra)


class AccountsTest(unittest.TestCase):
    def setUp(self):
        fixture_parent = None
        fixture_root = os.environ.get("TIIT_ACCOUNTS_TEST_ROOT")
        if os.environ.get("TIIT_TEST_INSTALLED_ACCOUNTS") == "1" and fixture_root:
            fixture_parent = Path(fixture_root).resolve(strict=True)
            if fixture_parent.name != ".hermes" or not fixture_parent.parent.name.startswith("TIIT account flow "):
                raise ValueError("Native account tests need an isolated fixture root")
        self.temp = tempfile.TemporaryDirectory(prefix="TIIT accounts ", dir=fixture_parent)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / ".hermes"
        self.profile = self.root / "profiles" / "tiit"
        self.profile.mkdir(parents=True)
        (self.profile / "config.yaml").write_text("{}", encoding="utf-8")
        self.env = patch.dict(os.environ, {"HERMES_HOME": str(self.profile)})
        self.env.start()
        self.addCleanup(self.env.stop)
        blocker = patch.object(socket.socket, "connect", side_effect=AssertionError("network access"))
        self.connect = blocker.start()
        self.addCleanup(blocker.stop)

    def save(self, home, rows, states=None):
        store = dict(version=1, credential_pool={PROVIDER: rows}, providers=states or {})
        (home / "auth.json").write_text(json.dumps(store), encoding="utf-8")

    def inspect(self, action="List", provider=PROVIDER, **options):
        defaults = dict(supports_add=True, env_value=lambda _: "", guest_active=lambda _: False,
                        strategy="fill_first")
        defaults.update(options)
        return accounts.inspect_accounts(action, self.profile, self.root, provider, **defaults)

    def rename(self, profile, account_id, scope, label):
        from contextlib import nullcontext
        def save_private_json(path, data, **_):
            path.write_text(json.dumps(data), encoding="utf-8")
        fake_auth = SimpleNamespace(
            _auth_file_path=lambda: profile / "auth.json",
            _global_auth_file_path=lambda: self.root / "auth.json",
            _auth_store_lock=nullcontext,
            _save_private_json=save_private_json,
        )
        with patch.dict(sys.modules, {"hermes_cli": SimpleNamespace(auth=fake_auth)}):
            return accounts.rename_account(profile, self.root, account_id, scope, label, True)

    def remove(self, profile, account_id, scope, fail_label_write=False):
        from contextlib import nullcontext
        def save_private_json(path, data, **_):
            if fail_label_write and path.name == ".tiit-account-labels.json":
                raise OSError("synthetic sidecar write failure")
            path.write_text(json.dumps(data), encoding="utf-8")
        fake_auth = SimpleNamespace(
            _auth_file_path=lambda: profile / "auth.json",
            _global_auth_file_path=lambda: self.root / "auth.json",
            _auth_store_lock=nullcontext,
            _save_private_json=save_private_json,
        )
        with patch.dict(sys.modules, {"hermes_cli": SimpleNamespace(auth=fake_auth)}):
            return accounts.remove_account(profile, self.root, account_id, scope, True)

    def test_write_versions_are_explicit(self):
        self.assertEqual(accounts.SUPPORTED_VERSIONS, {"0.23.4", "0.23.6", "1.0.2"})

    def test_raw_list_redacts_and_preserves_source(self):
        rows = [grant("alpha", 0, extra={"debug": "private-debug"}),
                grant("beta", 1, last_error_message="private-error")]
        rows[1]["label"] = "pasted " + rows[0]["access_token"]
        self.save(self.root, rows)
        before = (self.root / "auth.json").read_bytes()
        data = self.inspect()
        self.assertEqual([(x["id"], x["scope"], x["preferred"], x["canPrefer"]) for x in data["accounts"]],
                         [("alpha", "root", True, False), ("beta", "root", False, False)])
        self.assertTrue(data["canAdd"])
        self.assertFalse(data["canSelect"])
        self.assertEqual(data["accounts"][1]["label"], "Аккаунт ChatGPT №2")
        for forbidden in ("synthetic-access", "synthetic-refresh", "private-debug", "private-error", "last_error"):
            self.assertNotIn(forbidden, json.dumps(data))
        self.assertEqual((self.root / "auth.json").read_bytes(), before)
        self.assertFalse((self.profile / "auth.json").exists())
        self.assertFalse((self.root / "auth.lock").exists())

    def test_profile_names_fallback_duplicate_disambiguation_and_secrets(self):
        rows = [grant("alpha", 0), grant("beta", 1), grant("gamma", 2)]
        rows[0]["label"] = "Рабочий"
        rows[1]["label"] = "Рабочий"
        rows[2].pop("label")
        rows[2]["display_name"] = "synthetic-access-gamma"
        self.save(self.profile, rows)
        listed = self.inspect()
        self.assertEqual([row["label"] for row in listed["accounts"]],
                         ["Рабочий (№1)", "Рабочий (№2)", "Аккаунт ChatGPT №3"])
        rendered = json.dumps(listed, ensure_ascii=False)
        for secret in ("synthetic-access-alpha", "synthetic-refresh-alpha",
                       "synthetic-access-beta", "synthetic-refresh-beta",
                       "synthetic-access-gamma", "synthetic-refresh-gamma"):
            self.assertNotIn(secret, rendered)

    def test_jwt_profile_display_name_is_used_without_returning_token(self):
        profile = {"https://api.openai.com/profile": {"name": "Jordan's work"}, "email": "private@example.test"}
        segment = base64.urlsafe_b64encode(json.dumps(profile).encode()).decode().rstrip("=")
        token = "synthetic-header." + segment + ".synthetic-signature"
        row = grant("opaque", 0)
        row["label"] = ""
        row["access_token"] = token
        self.save(self.profile, [row])
        listed = self.inspect()
        self.assertEqual(listed["accounts"][0]["label"], "Jordan's work")
        self.assertNotIn(token, json.dumps(listed))
        self.assertNotIn("private@example.test", json.dumps(listed))

    def test_tbd_claims_fall_back_to_each_accounts_email_and_can_be_renamed(self):
        rows = [grant("alpha", 0), grant("beta", 1)]
        def token(name, email):
            claims = {"https://api.openai.com/profile": {"name": name, "email": email}}
            segment = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
            return "synthetic-header." + segment + ".synthetic-signature"
        rows[0]["label"] = "TBD"
        rows[0]["access_token"] = token("TBD", "alice@example.test")
        rows[1]["label"] = "TBD"
        rows[1]["access_token"] = token("TBD", "bob@example.test")
        self.save(self.profile, rows)
        original_auth = (self.profile / "auth.json").read_bytes()
        before = [(row["id"], row["priority"]) for row in rows]
        listed = self.inspect()
        self.assertEqual([row["label"] for row in listed["accounts"]],
                         ["alice@example.test", "bob@example.test"])
        self.assertTrue(all(row["canRename"] for row in listed["accounts"]))
        self.assertNotIn("example.test", json.dumps({k: v for k, v in listed.items() if k != "accounts"}))

        other = self.root / "profiles" / "other"
        other.mkdir(parents=True)
        (other / "config.yaml").write_text("{}", encoding="utf-8")
        self.save(other, rows)
        result = self.rename(self.profile, "beta", "profile", "Second profile")
        self.assertTrue(result[0], result[1])
        self.assertEqual((self.profile / "auth.json").read_bytes(), original_auth)
        self.assertEqual([(row["id"], row["priority"]) for row in accounts.provider_rows(
            accounts.read_store(self.profile / "auth.json"), PROVIDER)], before)
        renamed = self.inspect()
        self.assertEqual(next(row["label"] for row in renamed["accounts"] if row["id"] == "beta"), "Second profile")
        self.assertEqual((self.profile / ".tiit-account-labels.json").exists(), True)
        other_result = accounts.inspect_accounts("List", other, self.root, PROVIDER, supports_add=True,
                                                 env_value=lambda _: "", guest_active=lambda _: False,
                                                 strategy="fill_first")
        self.assertEqual(next(row["label"] for row in other_result["accounts"] if row["id"] == "beta"),
                         "bob@example.test")

    def test_same_tbd_email_has_stable_numbers_after_priority_reorder(self):
        def token():
            claims = {"https://api.openai.com/profile": {"name": "TBD", "email": "shared@example.test"}}
            segment = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
            return "synthetic-header." + segment + ".synthetic-signature"
        rows = [grant("alpha", 0), grant("beta", 1)]
        for row in rows:
            row["label"] = "TBD"
            row["access_token"] = token()
        self.save(self.profile, rows)
        first = {row["id"]: row["label"] for row in self.inspect()["accounts"]}
        self.assertEqual(first, {"alpha": "shared@example.test (№1)", "beta": "shared@example.test (№2)"})
        for row in rows:
            row["priority"] = 1 - row["priority"]
        self.save(self.profile, rows)
        second = {row["id"]: row["label"] for row in self.inspect()["accounts"]}
        self.assertEqual(second, first)

    def test_duplicate_useful_automatic_names_are_distinguished_by_email(self):
        rows = [grant("alpha", 0), grant("beta", 1)]
        for row, email in zip(rows, ("alice@example.test", "bob@example.test")):
            claims = {"https://api.openai.com/profile": {"name": "Jordan", "email": email}}
            segment = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
            row["label"] = "Jordan"
            row["access_token"] = "synthetic-header." + segment + ".synthetic-signature"
        self.save(self.profile, rows)
        self.assertEqual([row["label"] for row in self.inspect()["accounts"]],
                         ["alice@example.test", "bob@example.test"])

    def test_rename_validation_rejects_bad_label_and_unknown_account_without_mutation(self):
        self.save(self.profile, [grant("alpha", 0)])
        path = self.profile / "auth.json"
        before = path.read_bytes()
        for account_id, scope, label in (("missing", "profile", "Renamed"),
                                         ("alpha", "root", "Renamed"),
                                         ("alpha", "profile", "  "),
                                         ("alpha", "profile", "X" * 81)):
            result = self.rename(self.profile, account_id, scope, label)
            self.assertFalse(result[0])
            self.assertEqual(path.read_bytes(), before)
        self.assertFalse((self.profile / ".tiit-account-labels.json").exists())

    def test_remove_exact_duplicate_identity_preserves_all_other_data_and_is_idempotent(self):
        def token(email, marker):
            claims = {"https://api.openai.com/profile": {"name": "Jordan", "email": email},
                      "https://api.openai.com/auth": {"chatgpt_account_id": "same-chatgpt-user"},
                      "sub": "same-user"}
            segment = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
            return f"synthetic-{marker}-header." + segment + f".synthetic-{marker}-signature"
        rows = [grant("alpha", 0, opaque="keep-alpha"), grant("beta", 1, opaque="delete-beta")]
        for row, marker in zip(rows, ("A", "B")):
            row["label"] = "TBD"
            row["access_token"] = token("same@example.test", marker)
            row["refresh_token"] = f"synthetic-refresh-{marker}"
        self.save(self.root, [grant("root-account", 0)], {"openrouter": {"api_key": "synthetic-root-key"}})
        root_before = (self.root / "auth.json").read_bytes()
        self.save(self.profile, rows, {"nous": {"access_token": "synthetic-nous", "opaque": "keep-nous"}})
        (self.profile / ".tiit-account-labels.json").write_text(
            json.dumps({"alpha": "Keep this local name", "beta": "Remove this local name"}), encoding="utf-8")
        config_before = (self.profile / "config.yaml").read_bytes()
        auth_before = accounts.read_store(self.profile / "auth.json")
        listed = self.inspect()
        self.assertEqual(len(listed["accounts"]), 2)
        self.assertTrue(all(row["canRemove"] for row in listed["accounts"]))
        self.assertEqual([row["id"] for row in listed["accounts"]], ["alpha", "beta"])

        ok, message = self.remove(self.profile, "beta", "profile")
        self.assertTrue(ok, message)
        after = accounts.read_store(self.profile / "auth.json")
        self.assertEqual(accounts.provider_rows(after, PROVIDER), [rows[0]])
        self.assertEqual(after["providers"], auth_before["providers"])
        self.assertEqual(json.loads((self.profile / ".tiit-account-labels.json").read_text(encoding="utf-8")),
                         {"alpha": "Keep this local name"})
        self.assertEqual((self.root / "auth.json").read_bytes(), root_before)
        self.assertEqual((self.profile / "config.yaml").read_bytes(), config_before)
        refreshed = self.inspect()
        self.assertEqual([row["id"] for row in refreshed["accounts"]], ["alpha"])
        self.assertEqual(refreshed["accounts"][0]["label"], "Keep this local name")
        self.assertFalse(refreshed["accounts"][0]["canRemove"])
        self.assertTrue(refreshed["accounts"][0]["removeReason"])
        after_first_remove = (self.profile / "auth.json").read_bytes()
        for stale_id in ("beta", "1", "missing"):
            repeated, _ = self.remove(self.profile, stale_id, "profile")
            self.assertFalse(repeated)
            self.assertEqual((self.profile / "auth.json").read_bytes(), after_first_remove)

    def test_remove_refuses_inherited_last_and_singleton_backed_entries(self):
        self.save(self.root, [grant("shared", 0), grant("other", 1)])
        root_before = (self.root / "auth.json").read_bytes()
        inherited = accounts.inspect_accounts("List", self.profile, self.root, PROVIDER, supports_add=True,
                                              env_value=lambda _: "", guest_active=lambda _: False,
                                              strategy="fill_first")
        self.assertTrue(all(not row["canRemove"] for row in inherited["accounts"]))
        self.assertFalse(self.remove(self.profile, "shared", "root")[0])
        self.assertEqual((self.root / "auth.json").read_bytes(), root_before)

        self.save(self.profile, [grant("last", 0)])
        before_last = (self.profile / "auth.json").read_bytes()
        last = self.inspect()["accounts"][0]
        self.assertFalse(last["canRemove"])
        self.assertTrue(last["removeReason"])
        self.assertFalse(self.remove(self.profile, "last", "profile")[0])
        self.assertEqual((self.profile / "auth.json").read_bytes(), before_last)

        shared_singleton = grant("device", 0)
        shared_singleton["source"] = "manual:device_code"
        shared_singleton["access_token"] = "synthetic-shared-singleton-access"
        shared_singleton["refresh_token"] = "synthetic-shared-singleton-refresh"
        other = grant("independent", 1)
        self.save(self.profile, [shared_singleton, other], {PROVIDER: {"tokens": {
            "access_token": shared_singleton["access_token"],
            "refresh_token": shared_singleton["refresh_token"]}}})
        singleton_list = self.inspect()["accounts"]
        device_row = next(row for row in singleton_list if row["id"] == "device")
        self.assertFalse(device_row["canRemove"])
        self.assertTrue(device_row["removeReason"])
        before_shared = (self.profile / "auth.json").read_bytes()
        self.assertFalse(self.remove(self.profile, "device", "profile")[0])
        self.assertEqual((self.profile / "auth.json").read_bytes(), before_shared)

        self.save(self.profile, [grant("alpha", 0), grant("beta", 1)])
        (self.profile / ".tiit-account-labels.json").write_text("{", encoding="utf-8")
        before_malformed = (self.profile / "auth.json").read_bytes()
        self.assertFalse(self.remove(self.profile, "beta", "profile")[0])
        self.assertEqual((self.profile / "auth.json").read_bytes(), before_malformed)

    def test_remove_keeps_success_when_only_custom_name_cleanup_fails(self):
        self.save(self.profile, [grant("alpha", 0), grant("beta", 1)])
        (self.profile / ".tiit-account-labels.json").write_text(
            json.dumps({"alpha": "Keep alpha", "beta": "Remove beta"}), encoding="utf-8")
        ok, message = self.remove(self.profile, "beta", "profile", fail_label_write=True)
        self.assertTrue(ok, message)
        self.assertIn("название не удалось очистить", message)
        self.assertEqual([row["id"] for row in accounts.provider_rows(
            accounts.read_store(self.profile / "auth.json"), PROVIDER)], ["alpha"])
        self.assertEqual(self.inspect()["accounts"][0]["label"], "Keep alpha")

    def test_singleton_saved_login_is_named_without_fabricated_selector(self):
        profile = {"https://api.openai.com/profile": {"name": "Personal Codex"}}
        segment = base64.urlsafe_b64encode(json.dumps(profile).encode()).decode().rstrip("=")
        token = "synthetic-header." + segment + ".synthetic-signature"
        self.save(self.profile, [], {PROVIDER: {"tokens": {
            "access_token": token, "refresh_token": "synthetic-singleton-refresh"}}})
        listed = self.inspect()
        self.assertEqual(listed["state"], "saved")
        self.assertEqual(len(listed["accounts"]), 1)
        self.assertEqual(listed["accounts"][0]["label"], "Personal Codex")
        self.assertEqual(listed["accounts"][0]["id"], "singleton")
        self.assertFalse(listed["accounts"][0]["canPrefer"])
        for secret in (token, "synthetic-singleton-refresh"):
            self.assertNotIn(secret, json.dumps(listed))

    def test_two_profiles_and_one_inherited_root_login_are_isolated(self):
        second_profile = self.root / "profiles" / "other"
        second_profile.mkdir(parents=True)
        (second_profile / "config.yaml").write_text("{}", encoding="utf-8")
        self.save(self.root, [grant("shared", 0)])
        self.save(self.profile, [grant("local", 0)])
        local = self.inspect()
        inherited = accounts.inspect_accounts("List", second_profile, self.root, PROVIDER,
                                               supports_add=True, env_value=lambda _: "",
                                               guest_active=lambda _: False, strategy="fill_first")
        self.assertEqual([(x["id"], x["scope"]) for x in local["accounts"]], [("local", "profile")])
        self.assertEqual([(x["id"], x["scope"]) for x in inherited["accounts"]], [("shared", "root")])
        self.assertFalse(inherited["accounts"][0]["canPrefer"])
        self.assertFalse(inherited["canPrefer"])

    def test_local_pool_shadows_root_and_foreign_strategy_has_no_preference(self):
        self.save(self.root, [grant("alpha", 0)])
        self.save(self.profile, [grant("beta", 0)])
        self.assertEqual([x["id"] for x in self.inspect()["accounts"]], ["beta"])
        result = self.inspect(strategy="round_robin")
        self.assertFalse(result["canPrefer"])
        self.assertFalse(result["accounts"][0]["preferred"])
        self.assertFalse(self.inspect(supports_add=False)["canPrefer"])
        duplicate_grant = grant("cloned", 0)
        duplicate_grant["refresh_token"] = "synthetic-refresh-alpha"
        self.save(self.profile, [duplicate_grant])
        self.assertFalse(self.inspect()["canPrefer"])
        self.assertFalse(self.inspect()["accounts"][0]["preferred"])

    def test_missing_dead_and_cooling_status(self):
        self.assertEqual(self.inspect()["state"], "missing")
        self.save(self.profile, [grant("alpha", 0, last_status="dead"),
                                 grant("beta", 1, last_status="exhausted", last_error_reset_at=time.time()+60)])
        rows = self.inspect()["accounts"]
        self.assertEqual([row["state"] for row in rows], ["needs_login", "cooling"])
        self.assertFalse(any(row["canPrefer"] for row in rows))

    def test_corrupt_store_and_duplicate_identity(self):
        path = self.profile / "auth.json"
        path.write_text("{", encoding="utf-8")
        with self.assertRaises(ValueError):
            self.inspect()
        self.assertFalse(path.with_suffix(".json.corrupt").exists())
        self.save(self.profile, [grant("alpha", 0), grant("alpha", 1)])
        with self.assertRaises(ValueError):
            self.inspect()

    def test_status_and_provider_capabilities(self):
        self.save(self.root, [], {PROVIDER: {"tokens": {"access_token": "synthetic", "refresh_token": "other"}},
                                  "nous": {"auth_method": "anonymous"}})
        self.assertEqual(self.inspect("Status")["state"], "saved")
        self.assertEqual(self.inspect()["accounts"][0]["id"], "singleton")
        self.assertEqual(self.inspect("Status", "nous")["state"], "missing")
        guest = self.inspect("Status", "nous", guest_active=lambda _: True)
        self.assertTrue(guest["guest"])
        self.assertFalse(guest["canAdd"])
        for provider in ("deepseek", "openrouter", "anthropic"):
            status = self.inspect("Status", provider, env_value=lambda _: "synthetic-key")
            self.assertEqual(status["state"], "saved")
            self.assertFalse(status["canAdd"])
            self.assertEqual(self.inspect("List", provider)["state"], "unsupported")
            self.assertEqual(self.inspect("Status", provider, env_value=lambda _: "op://missing")["state"], "missing")
        self.assertEqual(self.inspect("Status", "qwen-oauth")["state"], "unknown")
        self.assertFalse(self.inspect("List", "nous")["canAdd"])

    def test_missing_profile_requires_preparation_for_every_provider(self):
        constants = SimpleNamespace(
            get_default_hermes_root=lambda: self.root,
            named_profile_is_live=lambda _: False,
        )
        for action, provider in (("List", PROVIDER), ("Status", "nous"), ("Status", "openrouter"),
                                 ("Status", "deepseek"), ("Status", "anthropic")):
            with self.subTest(action=action, provider=provider):
                output = StringIO()
                argv = [str(HELPER), action, "--provider", provider]
                with (
                    patch.dict(sys.modules, {"hermes_constants": constants}),
                    patch.object(sys, "argv", argv),
                    redirect_stdout(output),
                ):
                    self.assertEqual(accounts.main(), 0)
                result = json.loads(output.getvalue())
                self.assertEqual(result["state"], "missing_profile")
                self.assertEqual(result["provider"], provider)
                self.assertFalse(result["canAdd"])

    @unittest.skipUnless(os.environ.get("TIIT_TEST_INSTALLED_ACCOUNTS") == "1", "requires the installed Hermes runtime")
    def test_native_preference_gateway_resolution_and_cooldown(self):
        from hermes_cli import __version__, auth
        from gateway.session_policy import CREATE_FIELDS
        from gateway.session_worker_construct import route_runtime
        self.assertEqual(auth._auth_file_path().resolve(), self.profile / "auth.json")
        self.assertEqual(auth._global_auth_file_path().resolve(), self.root / "auth.json")
        self.assertNotIn("account_id", CREATE_FIELDS)
        self.assertNotIn("credential_id", CREATE_FIELDS)
        rows = [grant("alpha", 0), grant("beta", 1, opaque_plugin_data={"preserve": 7})]
        self.save(self.root, [grant("rootonly", 0)])
        shared = (self.root / "auth.json").read_bytes()
        self.save(self.profile, rows, {"nous": {"access_token": "synthetic-nous"}})
        config = (self.profile / "config.yaml").read_bytes()
        auth_before_rename = (self.profile / "auth.json").read_bytes()
        labels_before_rename = [(row["id"], row["priority"]) for row in rows]
        renamed, rename_message = accounts.rename_account(self.profile, self.root, "beta", "profile",
                                                          "Synthetic second", True)
        self.assertTrue(renamed, rename_message)
        self.assertEqual((self.profile / "auth.json").read_bytes(), auth_before_rename)
        renamed_list = self.inspect()
        self.assertEqual(next(row["label"] for row in renamed_list["accounts"] if row["id"] == "beta"),
                         "Synthetic second")
        self.assertEqual([(row["id"], row["priority"]) for row in
                          accounts.provider_rows(accounts.read_store(self.profile / "auth.json"), PROVIDER)],
                         labels_before_rename)
        first = accounts.prefer_account(self.profile, "beta", "profile", True)
        self.assertTrue(first[0], first[1])
        store = accounts.read_store(self.profile / "auth.json")
        self.assertEqual(store["providers"], {"nous": {"access_token": "synthetic-nous"}})
        stored = accounts.provider_rows(store, PROVIDER)
        self.assertEqual([(r["id"], r["priority"]) for r in stored], [("beta", 0), ("alpha", 1)])
        for original in rows:
            updated = next(row for row in stored if row["id"] == original["id"])
            self.assertEqual({k: updated[k] for k in original if k != "priority"},
                             {k: v for k, v in original.items() if k != "priority"})
        frozen = {"model": {"provider": PROVIDER, "default": "fixture-model"}}
        policy = SimpleNamespace(request_json="{}")
        runtime, _ = route_runtime(policy, frozen, "fixture-model", None)
        self.assertEqual(runtime["api_key"], rows[1]["access_token"])
        runtime["credential_pool"].mark_exhausted_and_rotate(
            status_code=429, credential_id="beta", model="fixture-model",
            error_context={"reset_at": time.time()+3600})
        # Block Codex's optional quota probe at its seam; no socket is allowed in this test.
        with patch("agent.credential_pool.CredentialPool._codex_quota_restored_upstream", return_value=False):
            runtime, _ = route_runtime(policy, frozen, "fixture-model", None)
        self.assertEqual(runtime["api_key"], rows[0]["access_token"])
        self.save(self.profile, rows, {"nous": {"access_token": "synthetic-nous"}})
        runtime, _ = route_runtime(policy, frozen, "fixture-model", None)
        replacement = runtime["credential_pool"].mark_exhausted_and_rotate(
            status_code=401, credential_id="alpha", error_context={"reset_at": time.time() + 3600})
        self.assertEqual(replacement.id, "beta")
        self.assertEqual(route_runtime(policy, frozen, "fixture-model", None)[0]["api_key"], rows[1]["access_token"])
        for target, scope in (("rootonly", "root"), ("deleted", "profile"), ("1", "profile")):
            self.assertFalse(accounts.prefer_account(self.profile, target, scope, True)[0])
        self.assertEqual((self.root / "auth.json").read_bytes(), shared)
        self.assertEqual((self.profile / "config.yaml").read_bytes(), config)
        self.assertFalse(accounts.prefer_account(self.profile, "alpha", "profile", False)[0])
        (self.profile / "config.yaml").write_text("credential_pool_strategies: {openai-codex: random}")
        unchanged = (self.profile / "auth.json").read_bytes()
        self.assertFalse(accounts.prefer_account(self.profile, "alpha", "profile", True)[0])
        self.assertEqual((self.profile / "auth.json").read_bytes(), unchanged)
        (self.profile / "config.yaml").write_text("{}")
        self.save(self.profile, rows, {"nous": {"access_token": "synthetic-nous"}})
        removed, remove_message = accounts.remove_account(self.profile, self.root, "beta", "profile", True)
        self.assertTrue(removed, remove_message)
        remaining_store = accounts.read_store(self.profile / "auth.json")
        self.assertEqual([row["id"] for row in accounts.provider_rows(remaining_store, PROVIDER)], ["alpha"])
        self.assertEqual(remaining_store["providers"], {"nous": {"access_token": "synthetic-nous"}})
        after_remove = (self.profile / "auth.json").read_bytes()
        self.assertFalse(accounts.remove_account(self.profile, self.root, "beta", "profile", True)[0])
        self.assertEqual((self.profile / "auth.json").read_bytes(), after_remove)
        self.assertEqual((self.root / "auth.json").read_bytes(), shared)
        runtime, _ = route_runtime(policy, frozen, "fixture-model", None)
        self.assertEqual(runtime["api_key"], rows[0]["access_token"])
        self.assertEqual(self.inspect()["accounts"][0]["id"], "alpha")
        self.connect.assert_not_called()
        print(f"TIIT_NATIVE_ACCOUNTS version={__version__} writable={int(__version__ in accounts.SUPPORTED_VERSIONS)}")


if __name__ == "__main__":
    unittest.main()
