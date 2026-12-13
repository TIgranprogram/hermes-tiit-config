"""Verify the Windows vault with a temporary profile and invented secrets."""
import importlib.util
import base64
import hashlib
import json
import os
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("tiit_vault_test", ROOT / "vault.py")
vault = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(vault)
FICTIONAL = "Вымышленное значение для проверки § 123"


class OriginTests(unittest.TestCase):
    def test_grant_requires_exact_matching_https_record(self):
        site = "https://demo.example:8443"
        row = dict(id="9" * 32, label="Demo", username="fixture", notes="", secret=FICTIONAL,
                   updated="2026-12-13T10:00:00+00:00", saved_origin=site)
        grant = {row["id"]: site}
        vault.validate_grants([row], grant)
        for malformed in (None, [], {"8" * 32: site}, {row["id"]: "https://demo.example"},
                          {row["id"]: site + "/"}, {row["id"]: None}, {row["id"]: True}):
            with self.assertRaises(vault.VaultError):
                vault.validate_grants([row], malformed)
        for altered in (dict(username=""), dict(saved_origin=""), dict(origin=site, native_handle="vault_" + "a"*12)):
            with self.assertRaises(vault.VaultError):
                vault.validate_grants([{**row, **altered}], grant)
        with self.assertRaises(vault.VaultError):
            vault.validate_grants([dict(row, saved_origin="http://demo.example")], {row["id"]: "http://demo.example"})

    def test_saved_address_is_only_a_hint_and_cannot_activate_a_login(self):
        row = dict(id="9" * 32, label="Demo", username="fixture", notes="", secret=FICTIONAL,
                   updated="2026-12-13T10:00:00+00:00", saved_origin="https://demo.example:8443")
        self.assertEqual(vault.portable_entries([row]), [row])
        self.assertEqual(vault._validated_entries([row])[0]["origin"], "")
        for bad in (None, "javascript:alert(1)", "https://demo.example/path", "http://a@example.test"):
            with self.subTest(bad=bad), self.assertRaises(vault.VaultError):
                vault.portable_entries([dict(row, saved_origin=bad)])
        legacy = dict(row, saved_origin="http://127.0.0.1:8080")
        self.assertEqual(vault.portable_entries([legacy]), [legacy])
        self.assertEqual(vault._validated_entries([legacy])[0]["origin"], "")
        with self.assertRaises(vault.VaultError):
            vault._origin(legacy["saved_origin"])

    def test_exact_https_only(self):
        self.assertEqual(vault._origin("HTTPS://Demo.Example:443/"), "https://demo.example")
        self.assertEqual(vault._origin("https://demo.example:8443"), "https://demo.example:8443")
        self.assertEqual(vault._origin("https://[::1]:8443"), "https://[::1]:8443")
        for bad in (None, True, 0, " ", "http://demo.example", "demo.example", "https://user:p@demo.example",
                    "https://demo.example/login", "https://demo.example?", "https://demo.example#",
                    "https://demo.example:0", "https://demo.example:65536", "https://demo.example:",
                    "https://*.example", "https://a..example", "https://-a.example", "https://demo.example.",
                    "https://demo.example\n", "https://деmo.example", "https://127.1", "https://0x7f000001",
                    "https://demo.example\\@other.example", "https://demo.example%2f", "https://[::1%25eth0]"):
            with self.subTest(bad=bad), self.assertRaises(vault.VaultError):
                vault._origin(bad)


@unittest.skipUnless(os.name == "nt", "Windows DPAPI required")
class VaultTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="tiit-vault-test-")
        self.addCleanup(temp.cleanup)
        self.profile = Path(temp.name)
        self.file = self.profile / vault.VAULT_FILENAME

    def call(self, action, **values):
        return vault.handle_request(self.profile, {"action": action, **values})

    def make_entry(self, secret=FICTIONAL):
        result = self.call("create", label="Учебная запись", username="пример", secret=secret, notes="Вымышленный пример")
        self.assertTrue(result["ok"], result)
        self.assertNotIn("secret", result["entry"])
        return result["entry"]

    def test_windows_dpapi_roundtrip_and_explicit_display_without_secret_response(self):
        self.assertEqual(self.call("list"), {"ok": True, "entries": []})
        self.assertFalse(self.file.exists())
        entry = self.make_entry()
        self.assertEqual(self.call("list"), {"ok": True, "entries": [entry]})
        encrypted = self.file.read_bytes()
        for value in (FICTIONAL, entry["label"], entry["username"], entry["notes"]):
            self.assertNotIn(value.encode("utf-8"), encrypted)
            self.assertNotIn(value.encode("utf-16le"), encrypted)
        with patch.object(vault, "_show_secret") as display:
            self.assertEqual(self.call("reveal", id=entry["id"]), {"ok": True})
            display.assert_called_once_with(FICTIONAL)
        updated = self.call("update", id=entry["id"], label="Новое название")
        self.assertEqual(updated["entry"]["label"], "Новое название")
        self.assertEqual(vault.export_entries(self.profile)[0]["secret"], FICTIONAL)
        rotated = "Другое\nучебное значение"
        self.assertTrue(self.call("update", id=entry["id"], secret=rotated)["ok"])
        self.assertEqual(vault.export_entries(self.profile)[0]["secret"], rotated)
        self.assertEqual(self.call("delete", id=entry["id"]), {"ok": True})
        self.assertEqual(self.call("list"), {"ok": True, "entries": []})
        self.assertFalse(self.call("reveal", id=entry["id"])["ok"])

    def test_in_memory_transfer_reprotects_entries_in_destination_profile(self):
        self.make_entry()
        other = self.profile / "destination"
        other.mkdir()
        transferred = vault.export_entries(self.profile)
        self.assertEqual(transferred[0]["secret"], FICTIONAL)
        restored = vault.encode_entries(transferred)
        self.assertNotIn(FICTIONAL.encode("utf-8"), restored)
        self.assertNotEqual(self.file.read_bytes(), restored)
        (other / vault.VAULT_FILENAME).write_bytes(restored)
        self.assertEqual(vault.export_entries(other), transferred)

    def test_export_requires_live_binding_and_omits_inactive_or_changed_credentials(self):
        site = "https://login.example.invalid"
        plain = dict(id="a" * 32, label="Demo", username="fixture", notes="", secret=FICTIONAL,
                     updated="2026-12-13T10:00:00+00:00")
        linked = dict(plain, origin=site, native_handle="vault_" + "a" * 12)
        inactive = dict(plain, id="b" * 32, saved_origin=site, username="other")
        self.file.write_bytes(vault.encode_entries([linked, inactive]))
        for native in ([], [dict(linked, secret="different")], [dict(linked, username="changed")],
                       [dict(linked, origin="https://else.example.invalid")], [linked]):
            grants = {}
            with patch.object(vault, "_native_rows", return_value=native):
                exported = vault.transfer_entries(self.profile, grants=grants)
            self.assertEqual(len(exported), 2)
            self.assertEqual(grants, {linked["id"]: site} if native == [linked] else {})
        self.assertFalse(self.call("restore_grants", grants=grants)["ok"])

    def test_restore_does_not_replace_unrelated_login_or_publish_changed_local_row(self):
        site = "https://login.example.invalid"
        row = dict(id="a" * 32, label="Demo", username="demo", notes="", secret=FICTIONAL,
                   updated="2026-12-13T10:00:00+00:00", saved_origin=site)
        grants = {row["id"]: site}
        other = dict(id="b" * 32, native_handle="vault_" + "9" * 12, origin=site,
                     username=row["username"], label="Other")
        for imported, native in ((row, [other]), (dict(row, secret="local change"), [])):
            original = vault.encode_entries([imported])
            self.file.write_bytes(original)
            with vault.vault_lock(self.profile), patch.object(vault, "_native_rows", return_value=native), \
                    patch.object(vault, "_native") as publish:
                result = vault.restore_grants(self.profile, [row], grants)
            publish.assert_not_called()
            self.assertEqual(result, dict(grants_existing=0, grants_failed=1, grants_restored=0))
            self.assertEqual(self.file.read_bytes(), original)

    def test_partial_grant_failure_rolls_back_only_the_failing_entry(self):
        site = "https://login.example.invalid"
        source = [dict(id=key * 32, label="Demo", username=key, notes="", secret=FICTIONAL,
                       updated="2026-12-13T10:00:00+00:00", saved_origin=site) for key in "abc"]
        grants = {row["id"]: site for row in source}
        self.file.write_bytes(vault.encode_entries(source))
        original_write = vault._write_entries
        def save(target, rows):
            if rows[1]["origin"]:
                raise OSError("fixture")
            original_write(target, rows)
        def native(target, operation, record):
            if operation == "publish":
                return "vault_" + record["username"] * 12
            self.assertEqual((operation, record["username"]), ("revoke", "b"))
        with vault.vault_lock(self.profile), patch.object(vault, "_native", side_effect=native), \
                patch.object(vault, "_write_entries", side_effect=save):
            result = vault.restore_grants(self.profile, source, grants)
        self.assertEqual(result, dict(grants_existing=0, grants_failed=1, grants_restored=2))
        stored = vault.export_entries(self.profile)
        self.assertEqual([row["origin"] for row in stored], [site, "", site])
        with patch.object(vault, "_native_rows", return_value=[stored[0], stored[2]]), \
                patch.object(vault, "_native", return_value="vault_" + "b" * 12) as publish:
            retry = vault.restore_grants(self.profile, source, grants)
        self.assertEqual(retry, dict(grants_existing=2, grants_failed=0, grants_restored=1))
        publish.assert_called_once()

    def test_unavailable_hermes_preserves_local_list_and_aborts_selected_export(self):
        entry = self.make_entry()
        (self.profile / "vault").mkdir()
        with patch.object(vault.runpy, "run_path", side_effect=RuntimeError(FICTIONAL)):
            response = self.call("list")
            self.assertEqual(response, {"ok": True, "entries": [entry], "native_unavailable": True})
            self.assertNotIn(FICTIONAL, str(response))
            with self.assertRaises(vault.VaultError) as error:
                vault.transfer_entries(self.profile)
            self.assertNotIn(FICTIONAL, str(error.exception))
            with self.assertRaises(vault.VaultError):
                vault.native_login_ids(self.profile)
            self.assertFalse(self.call("delete", id="1" * 32)["ok"])
        self.assertEqual(vault.export_entries(self.profile)[0]["secret"], FICTIONAL)

    def test_imported_hint_stays_inactive_until_opt_in_and_never_overrides_a_new_site(self):
        origin = "https://login.example.invalid"
        entry = self.make_entry()
        row = dict(vault.transfer_entries(self.profile)[0], saved_origin=origin)
        self.file.write_bytes(vault.encode_entries([row]))
        with patch.object(vault, "_native", return_value="vault_123456789abc") as native:
            self.assertFalse(self.call("update", id=entry["id"], saved_origin=origin)["ok"])
            inactive = self.call("update", id=entry["id"], notes="new note", origin="")["entry"]
            self.assertEqual(inactive["saved_origin"], origin)
            native.assert_not_called()
            enabled = self.call("update", id=entry["id"], origin="https://new.example.invalid")["entry"]
            self.assertNotIn("saved_origin", enabled)
            self.assertEqual(vault.transfer_entries(self.profile)[0]["saved_origin"], enabled["origin"])
            native.assert_called_once()

    def test_legacy_encrypted_record_never_opts_in_by_default(self):
        self.make_entry()
        old = vault.portable_entries(vault.export_entries(self.profile))
        self.assertEqual(set(old[0]), vault.ENTRY_FIELDS)
        plain = json.dumps(old).encode()
        payload = vault.PAYLOAD_HEADER + hashlib.sha256(plain).digest() + plain
        encoded = base64.b64encode(vault._dpapi(payload, protect=True)).decode()
        self.file.write_text(json.dumps({"version": 1, "dpapi": encoded}), encoding="ascii")
        with patch.object(vault, "_native") as native:
            entry = self.call("list")["entries"][0]
            self.assertEqual(entry["origin"], "")
            self.assertFalse(self.call("update", id=entry["id"], native_handle="vault_0123456789ab")["ok"])
            self.assertTrue(self.call("update", id=entry["id"], notes="new")["ok"])
            native.assert_not_called()

    def test_authorize_rotate_disable_and_delete(self):
        origin = "https://accounts.example"
        self.assertFalse(self.call("create", label="Test", secret=FICTIONAL, origin=origin)["ok"])
        with patch.object(vault, "_native", return_value="vault_0123456789ab") as native:
            entry = self.call("create", label="Test", secret=FICTIONAL, username="alice", origin=origin + "/")["entry"]
            self.assertEqual(entry["origin"], origin)
            self.assertNotIn("native_handle", entry)
            self.assertNotIn(origin.encode(), self.file.read_bytes())
            self.assertEqual(self.call("list")["entries"], [entry])
            self.assertFalse(self.call("update", id=entry["id"], username="")["ok"])
            self.assertFalse(self.call("update", id=entry["id"], origin="https://other.invalid/path")["ok"])
            self.assertTrue(self.call("update", id=entry["id"], secret="new synthetic value")["ok"])
            disabled = self.call("update", id=entry["id"], origin="")
            self.assertEqual(disabled["entry"]["origin"], "")
            self.assertEqual(vault.export_entries(self.profile)[0]["native_handle"], "")
            self.assertTrue(self.call("update", id=entry["id"], origin=origin)["ok"])
            self.assertTrue(self.call("delete", id=entry["id"])["ok"])
            self.assertEqual([call.args[1] for call in native.call_args_list],
                             ["publish", "revoke", "publish", "revoke", "publish", "revoke"])

    def test_native_failure_cannot_leave_a_new_login_after_failed_save(self):
        values = dict(label="Test", secret=FICTIONAL, username="alice", origin="https://demo.example")
        with patch.object(vault.runpy, "run_path", side_effect=RuntimeError(FICTIONAL)):
            failed = self.call("create", **values)
            self.assertFalse(failed["ok"])
            self.assertNotIn(FICTIONAL, str(failed))
        with patch.object(vault, "_native", return_value="vault_0123456789ab") as native:
            with patch.object(vault, "_write_entries", side_effect=OSError):
                self.assertFalse(self.call("create", **values)["ok"])
            self.assertEqual([call.args[1] for call in native.call_args_list], ["publish", "revoke"])
            entry = self.call("create", **values)["entry"]
        with patch.object(vault.runpy, "run_path", side_effect=RuntimeError(FICTIONAL)):
            self.assertFalse(self.call("delete", id=entry["id"])["ok"])
            self.assertEqual(self.call("list")["entries"], [entry])

    def test_failure_keeps_previous_save_and_rejects_tampering_without_details(self):
        entry = self.make_entry()
        original = self.file.read_bytes()
        with patch.object(Path, "replace", side_effect=OSError("fixture write error")):
            result = self.call("update", id=entry["id"], secret="Значение для проверки сбоя")
        self.assertFalse(result["ok"])
        self.assertNotIn("fixture", result["error"])
        self.assertEqual(self.file.read_bytes(), original)
        self.assertEqual(list(self.profile.glob(".tiit-vault-*.tmp")), [])
        package = json.loads(original)
        package["dpapi"] = "invalid fixture"
        self.file.write_text(json.dumps(package), encoding="ascii")
        damaged = self.file.read_bytes()
        self.assertFalse(self.call("create", label="Другой пример", secret=FICTIONAL)["ok"])
        self.assertEqual(self.file.read_bytes(), damaged)

    def test_invalid_actions_and_linked_store_leave_other_files_alone(self):
        self.assertFalse(self.call("create", label="Данные без секрета")["ok"])
        self.assertFalse(self.call("create", label="Недопустимое поле", secret=FICTIONAL, path="elsewhere")["ok"])
        self.assertFalse(self.file.exists())
        unrelated = self.profile / "other.json"
        original = b"independent fixture"
        unrelated.write_bytes(original)
        os.link(unrelated, self.file)
        self.assertFalse(self.call("create", label="Тест ссылки", secret=FICTIONAL)["ok"])
        self.assertEqual(unrelated.read_bytes(), original)

    def test_simultaneous_updates_preserve_both_records(self):
        def create(index):
            return self.call("create", label=f"Учебная запись {index}", secret=FICTIONAL)

        with ThreadPoolExecutor(max_workers=2) as workers:
            responses = list(workers.map(create, range(2)))
        self.assertTrue(all(result["ok"] for result in responses), responses)
        self.assertEqual(len(self.call("list")["entries"]), 2)


if __name__ == "__main__":
    unittest.main()
