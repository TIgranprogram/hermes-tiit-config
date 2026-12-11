"""Metadata, ownership and preference tests with synthetic credentials only."""

import importlib.util
import base64
import json
import os
import socket
import tempfile
import time
import unittest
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
        self.temp = tempfile.TemporaryDirectory(prefix="TIIT accounts ")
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

    @unittest.skipUnless(os.environ.get("TIIT_TEST_INSTALLED_ACCOUNTS") == "1", "requires installed Hermes 0.23.4 or 0.23.6")
    def test_native_preference_gateway_resolution_and_cooldown(self):
        from hermes_cli import __version__, auth
        from gateway.session_policy import CREATE_FIELDS
        from gateway.session_worker_construct import route_runtime
        self.assertIn(__version__, ("0.23.4", "0.23.6"))
        self.assertEqual(auth._auth_file_path().resolve(), self.profile / "auth.json")
        self.assertEqual(auth._global_auth_file_path().resolve(), self.root / "auth.json")
        self.assertNotIn("account_id", CREATE_FIELDS)
        self.assertNotIn("credential_id", CREATE_FIELDS)
        rows = [grant("alpha", 0), grant("beta", 1, opaque_plugin_data={"preserve": 7})]
        self.save(self.root, [grant("rootonly", 0)])
        shared = (self.root / "auth.json").read_bytes()
        self.save(self.profile, rows, {"nous": {"access_token": "synthetic-nous"}})
        config = (self.profile / "config.yaml").read_bytes()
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
        self.save(self.profile, rows)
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
        self.connect.assert_not_called()


if __name__ == "__main__":
    unittest.main()
