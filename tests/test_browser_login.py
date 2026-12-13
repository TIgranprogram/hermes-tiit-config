"""Synthetic fixtures only. Native tests run when managed Hermes is on the path."""
import importlib.util
import json
import os
from pathlib import Path
import runpy
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch


API = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tiit-browser-login.py"))
ORIGIN = "https://login.example.invalid:8443"
PASSWORD = "test-only-browser-passphrase"


class BrowserLoginTests(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        self.profile = Path(fixture.name).resolve() / "tiit"
        self.profile.mkdir()
        (self.profile / "config.yaml").write_text("vault:\n  key_storage: file\n", encoding="utf-8")
        self.entry = dict(label="Demo", username="example@example.invalid", secret=PASSWORD,
                          origin=ORIGIN, notes="Never publish this note")

    def test_native_inventory_is_metadata_only_and_export_is_limited_to_login_password(self):
        root = self.profile / "vault"
        root.mkdir()
        (root / "vault.json.enc").write_bytes(b"synthetic")
        store = MagicMock()
        first, second = (
            SimpleNamespace(id="vault_" + suffix * 12, label="Work", kind="login",
                            created_at="2026-12-13T10:00:00+00:00", identifier="demo", origin=ORIGIN)
            for suffix in ("a", "b")
        )
        store.list_items.return_value = [first, second, SimpleNamespace(kind="payment"), SimpleNamespace(kind="address")]
        store.resolve_secret.return_value = {"password": PASSWORD, "otp_secret": "Never transferred"}
        store.get_meta.return_value = second
        with patch.dict(API["list_logins"].__globals__, _native=MagicMock()) as module:
            module["_native"].return_value.__enter__.return_value = store, lambda x: x, lambda: "file"
            rows = API["list_logins"](self.profile, set())
            self.assertEqual(len(rows), 2)
            self.assertNotEqual(rows[0]["id"], rows[1]["id"])
            self.assertEqual(API["list_logins"](self.profile, {first.id}), [rows[1]])
            store.resolve_secret.assert_not_called()
            exported = API["transfer_logins"](self.profile, {first.id})
            self.assertEqual(exported, [dict(rows[1], secret=PASSWORD)])
            store.resolve_secret.assert_called_once_with(second.id)
            with self.assertRaises(RuntimeError):
                API["delete_login"](self.profile, rows[0])
            store.remove_item.assert_not_called()
            API["delete_login"](self.profile, rows[1])
            store.remove_item.assert_called_once_with(second.id)
            store.get_meta.return_value = None
            with self.assertRaises(RuntimeError) as refusal:
                API["transfer_logins"](self.profile, {first.id})
            self.assertNotIn(PASSWORD, str(refusal.exception))
            self.assertIsNone(refusal.exception.__context__)

    def test_missing_store_does_not_require_hermes_and_corruption_does_not_look_empty(self):
        with patch.dict(API["list_logins"].__globals__, _native=MagicMock()) as module:
            self.assertEqual(API["list_logins"](self.profile, set()), [])
            root = self.profile / "vault"
            self.assertFalse(root.exists())
            root.mkdir()
            (root / "vault.json.enc").touch()
            with self.assertRaises(RuntimeError):
                API["list_logins"](self.profile, set())
            module["_native"].assert_not_called()

    @unittest.skipUnless(importlib.util.find_spec("hermes_cli") and os.name == "nt", "Windows Hermes required")
    def test_grants_roundtrip_activates_only_live_logins_and_retry_keeps_handles(self):
        vault = runpy.run_path(str(Path(__file__).resolve().parents[1] / "vault.py"))
        with API["_native"](self.profile) as (store, _, _):
            for address, name in ((ORIGIN, "native"), ("http://localhost:8123", "legacy")):
                store.add_item("login", name, {
                    "identifier_type": "username", "identifier": name, "password": PASSWORD
                }, origin=address)
        for name in ("linked", "revoked"):
            self.assertTrue(vault["handle_request"](self.profile, dict(
                action="create", username=name, label=name, origin=ORIGIN, secret=PASSWORD))["ok"])
        linked, revoked = vault["export_entries"](self.profile)
        API["revoke"](self.profile, revoked)
        grants = {}
        entries = vault["transfer_entries"](self.profile, grants=grants)
        self.assertEqual(len(entries), 4)
        self.assertEqual(grants, {row["id"]: ORIGIN for row in entries if row["label"] in ("linked", "native")})
        self.assertIn(linked["id"], grants)
        target = self.profile.parent / "new" / "tiit"
        target.mkdir(parents=True)
        (target / "config.yaml").write_text("vault:\n  key_storage: file\n", encoding="utf-8")
        path = target / vault["VAULT_FILENAME"]
        path.write_bytes(vault["encode_entries"](entries))
        with vault["vault_lock"](target):
            first = vault["restore_grants"](target, entries, grants)
            snapshot = path.read_bytes()
            replay = vault["restore_grants"](target, entries, grants)
        self.assertEqual(first, dict(grants_restored=2, grants_existing=0, grants_failed=0))
        self.assertEqual(replay, dict(grants_restored=0, grants_existing=2, grants_failed=0))
        self.assertEqual(path.read_bytes(), snapshot)
        with API["_native"](target) as (store, _, _):
            self.assertEqual(sorted(item.label for item in store.list_items()), ["linked", "native"])

    @unittest.skipUnless(importlib.util.find_spec("hermes_cli") and os.name == "nt", "Windows Hermes required")
    def test_saved_login_appears_without_copy_then_moves_as_an_inactive_record(self):
        vault = runpy.run_path(str(Path(__file__).resolve().parents[1] / "vault.py"))
        call = vault["handle_request"]
        with API["_native"](self.profile) as (store, _, _):
            first = store.add_item("login", "Saved in Hermes", {
                "identifier_type": "email", "identifier": self.entry["username"], "password": PASSWORD
            }, origin=ORIGIN)
        source = call(self.profile, {"action": "list"})
        self.assertNotIn(PASSWORD, str(source))
        self.assertNotIn(first.id, str(source))
        row, = source["entries"]
        self.assertTrue(row["native_only"])
        self.assertEqual(row["origin"], ORIGIN)
        self.assertEqual(row["label"], "Saved in Hermes")
        self.assertFalse((self.profile / vault["VAULT_FILENAME"]).exists())
        self.assertEqual(vault["native_login_ids"](self.profile), {row["id"]})
        self.assertFalse(call(self.profile, {"action": "update", "id": row["id"], "label": "other"})["ok"])
        self.assertFalse(call(self.profile, {"action": "reveal", "id": row["id"]})["ok"])
        bound = call(self.profile, {"action": "create", "label": "Added in panel", "username": "alice",
                                    "origin": ORIGIN, "secret": "Other test login"})
        self.assertTrue(bound["ok"], bound)
        self.assertEqual(len(call(self.profile, {"action": "list"})["entries"]), 2)
        exported = vault["transfer_entries"](self.profile)
        self.assertEqual(len(exported), 2)
        self.assertNotIn(first.id, str(exported))
        for data in exported:
            self.assertEqual(data["saved_origin"], ORIGIN)
            self.assertNotIn("origin", data)
            self.assertNotIn("native_handle", data)
        self.assertEqual(vault["transfer_entries"](self.profile), exported)
        other = self.profile.parent / "other" / "tiit"
        other.mkdir(parents=True)
        (other / vault["VAULT_FILENAME"]).write_bytes(vault["encode_entries"](exported))
        restored = call(other, {"action": "list"})["entries"]
        self.assertEqual(len(restored), 2)
        self.assertTrue(all(not record["origin"] and record["saved_origin"] == ORIGIN for record in restored))
        self.assertFalse((other / "vault").exists())
        self.assertTrue(call(self.profile, {"action": "delete", "id": row["id"]})["ok"])
        self.assertEqual(call(self.profile, {"action": "list"})["entries"], [bound["entry"]])
        self.assertEqual(len(vault["transfer_entries"](self.profile)), 1)

    def test_publish_only_requested_metadata_and_revoke_only_matching_login(self):
        store = MagicMock()
        handle = "vault_abcdef123456"
        store.add_item.return_value.id = handle
        with patch.dict(API["publish"].__globals__, _native=MagicMock()) as module:
            module["_native"].return_value.__enter__.return_value = store, lambda x: x, lambda: "file"
            self.assertEqual(API["publish"](self.profile, self.entry), handle)
            store.add_item.assert_called_once_with("login", "Demo", {
                "identifier": self.entry["username"], "identifier_type": "email", "password": PASSWORD
            }, origin=ORIGIN)
            row = dict(self.entry, native_handle=handle)
            store.get_meta.return_value = MagicMock(id=handle, label="Demo", kind="login", origin=ORIGIN,
                                                    identifier=row["username"])
            self.assertTrue(API["is_linked"](self.profile, row))
            for wrong in (dict(origin="https://other.invalid"), dict(label="Other"), dict(username="someone")):
                with self.assertRaises(RuntimeError):
                    API["revoke"](self.profile, {**row, **wrong})
            store.remove_item.assert_not_called()
            store.remove_item.return_value = False
            with self.assertRaises(RuntimeError):
                API["revoke"](self.profile, row)
            store.get_meta.return_value = None
            self.assertFalse(API["is_linked"](self.profile, row))
            API["revoke"](self.profile, row)

    def test_no_unbound_login_no_error_leak_and_no_linked_location(self):
        with patch.dict(API["publish"].__globals__, _native=MagicMock()) as module:
            native = module["_native"]
            for origin in ("", "http://example.invalid"):
                with self.assertRaises(RuntimeError):
                    API["publish"](self.profile, dict(self.entry, origin=origin))
            native.assert_not_called()
            native.side_effect = ValueError(PASSWORD)
            with self.assertRaises(RuntimeError) as error:
                API["publish"](self.profile, self.entry)
            self.assertNotIn(PASSWORD, str(error.exception))
            self.assertIsNone(error.exception.__context__)
        root = self.profile / "vault"
        root.mkdir()
        (root / "vault.key").hardlink_to(self.profile / "config.yaml")
        with self.assertRaises(ValueError):
            API["_location"](self.profile)

    @unittest.skipUnless(importlib.util.find_spec("hermes_cli"), "installed Hermes runtime required")
    def test_installed_browser_vault_isolated_form_and_origin_guard(self):
        previous = os.environ.get("HERMES_HOME")
        handle = API["publish"](self.profile, self.entry)
        self.assertEqual(os.environ.get("HERMES_HOME"), previous)
        self.assertNotIn(PASSWORD.encode(), (self.profile / "vault/vault.json.enc").read_bytes())
        row = dict(self.entry, native_handle=handle)
        self.assertTrue(API["is_linked"](self.profile, row))
        with API["_native"](self.profile):
            from agent.vault_backends import base
            from agent.vault_backends.local import LocalLoginBackend
            from tools import browser_vault_tool as tool
            with patch.object(base, "enabled_backends", return_value=[LocalLoginBackend()]), \
                    patch.object(tool, "_focus_bound_origin") as page, \
                    patch.object(tool, "_ensure_supervisor", return_value=None), \
                    patch.object(tool, "_page_backend", return_value=None), \
                    patch.object(tool, "_eval_js") as inspect, \
                    patch.object(tool, "_js_write", return_value={"success": True}) as write, \
                    patch.object(tool, "_read_back", return_value={"success": True, "landed": 2}):
                metadata = tool.browser_vault_list()
                self.assertIn(handle, metadata)
                self.assertNotIn(PASSWORD, metadata)
                self.assertNotIn(row["notes"], metadata)
                page.return_value = tool._CheckedPage("https://login.example.invalid")
                result = json.loads(tool.browser_vault_fill(handle))
                self.assertEqual(result["error_type"], "origin_mismatch")
                write.assert_not_called()
                page.return_value = tool._CheckedPage(ORIGIN)
                inspect.return_value = {"success": True, "result": [
                    dict(index=1, type="email", autocomplete="username", formIndex=1),
                    dict(index=2, type="password", autocomplete="current-password", formIndex=1),
                ]}
                result = tool.browser_vault_fill(handle)
                self.assertNotIn(PASSWORD, result)
                self.assertTrue(json.loads(result)["success"])
                self.assertEqual({f["value"] for f in write.call_args.args[1]}, {row["username"], PASSWORD})
                API["revoke"](self.profile, row)
                self.assertFalse(API["is_linked"](self.profile, row))
                self.assertNotIn(handle, tool.browser_vault_list())
                self.assertFalse(json.loads(tool.browser_vault_fill(handle))["success"])
                write.assert_called_once()

    @unittest.skipUnless(importlib.util.find_spec("hermes_cli"), "installed Hermes runtime required")
    def test_target_profile_keychain_setting_disallows_fallback(self):
        (self.profile / "config.yaml").write_text("vault:\n  key_storage: keychain\n", encoding="utf-8")
        with API["_native"](self.profile) as (_, _, storage):
            self.assertEqual(os.environ["HERMES_HOME"], str(self.profile))
            self.assertEqual(storage(), "keychain")
            with patch("agent.vault_keychain.os_keyring", side_effect=RuntimeError("unavailable")):
                with self.assertRaises(RuntimeError):
                    API["publish"](self.profile, self.entry)
        self.assertFalse((self.profile / "vault/vault.key").exists())
