"""Synthetic fixtures only. Native tests run when managed Hermes is on the path."""
import importlib.util
import json
import os
from pathlib import Path
import runpy
import tempfile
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
