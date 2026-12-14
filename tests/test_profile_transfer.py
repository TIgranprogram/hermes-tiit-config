import contextlib
import importlib.util
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from zipfile import ZipFile


SCRIPT = Path(__file__).resolve().parents[1] / "profile-transfer.py"
MODULE = runpy.run_path(str(SCRIPT))
PROFILE_TRANSFER = MODULE["transfer"]
TRANSFER_ERROR = MODULE["TransferError"]
HAS_CRYPTO = bool(importlib.util.find_spec("cryptography"))
HAS_YAML = bool(importlib.util.find_spec("hermes_yaml") or importlib.util.find_spec("yaml"))
PRIVATE_STACK = unittest.skipUnless(HAS_CRYPTO and HAS_YAML, "Managed Hermes crypto/YAML or test dependencies are required")


class ProfileTransferTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.sender = self.root / "source fixture" / "tiit"
        self.receiver = self.root / "target fixture" / "tiit"
        self.archive = self.root / "chosen transfer.zip"
        self.passphrase = "synthetic long passphrase 123"
        for profile in (self.sender, self.receiver):
            self.write(profile, "distribution.yaml", "name: tiit\n")
            self.write(profile, "skills/.bundled_manifest", "project-start\n")
        self.write(self.sender, "skills/topic/fixture/SKILL.md", "---\nname: fixture\n---\nVerify the sample.\n")
        self.write(self.sender, "skills/topic/fixture/scripts/example.py", "raise AssertionError('never execute')\n")

    def write(self, root, name, data):
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data if isinstance(data, bytes) else data.encode("utf-8"))
        return path

    def request(self, profile, action, mode="skills", **changes):
        return PROFILE_TRANSFER(profile, {"action": action, "mode": mode, "path": str(self.archive),
                                          "password": self.passphrase, **changes})

    def assert_error(self, code, profile, action, mode="skills", **changes):
        with self.assertRaises(TRANSFER_ERROR) as caught:
            self.request(profile, action, mode, **changes)
        self.assertEqual(caught.exception.code, code)

    def restore(self, mode="skills", **changes):
        preview = self.request(self.receiver, "preview", mode)
        return self.request(self.receiver, "import", mode, confirm=True, archive_id=preview["archive_id"], **changes)

    def test_public_zip_cli_only_approved_skills_and_conflict_is_non_destructive(self):
        self.write(self.sender, "auth.json", '{"secret":"synthetic private credential"}')
        self.write(self.sender, "skills/project-start/SKILL.md", "Bundled content\n")
        self.write(self.sender, "skills/secret-note/SKILL.md", "api_key=sk-ABCDEFGHIJKLMNOP1234")
        raw = {"action": "export", "mode": "skills", "path": str(self.archive)}
        process = subprocess.run([sys.executable, "-I", "-B", str(SCRIPT), "--profile", str(self.sender)],
                                 input=json.dumps(raw), encoding="utf-8", capture_output=True, check=True)
        self.assertEqual(process.stderr, "")
        self.assertEqual(json.loads(process.stdout)["groups"], ["skills"])
        with ZipFile(self.archive) as archive:
            self.assertEqual(set(archive.namelist()), {"skills/topic/fixture/SKILL.md",
                                                      "skills/topic/fixture/scripts/example.py", MODULE["MANIFEST"]})
        self.assert_error("confirmation", self.receiver, "import")
        self.assertTrue(self.restore()["ok"])
        self.assertTrue(self.restore()["ok"])
        installed = self.receiver / "skills/topic/fixture/SKILL.md"
        installed.write_bytes(b"Existing different procedure\n")
        preview = self.request(self.receiver, "preview")
        self.assert_error("conflict", self.receiver, "import", confirm=True, archive_id=preview["archive_id"])
        self.assertEqual(installed.read_bytes(), b"Existing different procedure\n")
        self.assertFalse((self.receiver / "auth.json").exists())

    @PRIVATE_STACK
    def test_full_round_trip_sqlite_and_local_config_and_opt_in_credentials(self):
        self.write(self.sender, "config.yaml", "model:\n  provider: openai-codex\n  default: gpt-test\n"
                   "  base_url: https://source.invalid\nplugins:\n  enabled: [external-fixture]\n")
        self.write(self.receiver, "config.yaml", "# target settings\nmodel:\n  provider: local\n  default: old\n"
                   "  base_url: https://destination.invalid\n  api_key: old-fixture-key\nplugins:\n  enabled: [tiit-learning]\n")
        self.write(self.sender, "memories/MEMORY.md", "synthetic private memory")
        self.write(self.sender, "auth.json", '{"providers":{"fixture":{"access":"synthetic-private-auth"}}}')
        self.write(self.sender, ".env", "OPENAI_API_KEY=synthetic-provider-key\n"
                   "PYTHONPATH=C:\\outside\nHERMES_HOME=C:\\outside\n")
        self.write(self.receiver, ".env", "PYTHONPATH=C:\\local\nLOCAL_KEEP=1\n")
        db = self.sender / "state.db"
        with contextlib.closing(sqlite3.connect(db)) as connection:
            connection.execute("PRAGMA journal_mode=WAL")
            connection.executescript("CREATE TABLE sessions(id TEXT); CREATE TABLE messages(text TEXT);")
            connection.execute("INSERT INTO messages VALUES ('synthetic private chat')")
            connection.commit()
            exported = self.request(self.sender, "export", "full", include_auth=True)
            self.assertIn("history", exported["groups"])
        raw = self.archive.read_bytes()
        self.assertNotIn(b"synthetic private chat", raw)
        self.assertNotIn(b"synthetic private memory", raw)
        self.assertNotIn(b"memories/", raw)
        self.assert_error("authentication", self.receiver, "preview", "full", password="synthetic wrong password")
        preview = self.request(self.receiver, "preview", "full")
        self.assertTrue(preview["includes_auth"])
        self.assertFalse(self.request(self.receiver, "preview")["includes_auth"])
        restored = self.restore("full")
        self.assertRegex(restored["backup"], r"^[a-f0-9]{32}$")
        self.assertFalse((self.receiver / "auth.json").exists())
        self.assertNotIn(b"provider-key", (self.receiver / ".env").read_bytes())
        self.assertTrue(self.restore("full", include_auth=True)["ok"])
        self.assertIn(b"synthetic-private-auth", (self.receiver / "auth.json").read_bytes())
        env = (self.receiver / ".env").read_bytes()
        self.assertIn(b"OPENAI_API_KEY=synthetic-provider-key", env)
        self.assertIn(b"PYTHONPATH=C:\\local", env)
        self.assertNotIn(b"outside", env)
        with contextlib.closing(sqlite3.connect(self.receiver / "state.db")) as installed:
            self.assertEqual(installed.execute("SELECT text FROM messages").fetchone()[0], "synthetic private chat")
        settings = MODULE["yaml_runtime"]().safe_load((self.receiver / "config.yaml").read_bytes())
        self.assertEqual(settings["model"], {"provider": "openai-codex", "default": "gpt-test"})
        self.assertEqual(settings["plugins"], {"enabled": ["tiit-learning"]})

    @PRIVATE_STACK
    def test_credentials_are_never_sent_to_destination_override(self):
        self.write(self.sender, "config.yaml", "model:\n  provider: openai-codex\n  default: gpt-test\n")
        self.write(self.sender, "auth.json",
                   '{"credential_pool":{"openai-codex":[{"access_token":"fixture-auth",'
                   '"base_url":"https://source.invalid"}]}}')
        original = b"model:\n  provider: openai-codex\n  default: old\n  base_url: https://local.invalid\n"
        target = self.write(self.receiver, "config.yaml", original)
        self.request(self.sender, "export", "full", include_auth=True)
        checked = self.request(self.receiver, "preview", "full")
        confirmation = {"archive_id": checked["archive_id"], "confirm": True, "include_auth": True}
        self.assert_error("auth_route", self.receiver, "import", "full", **confirmation)
        self.assertEqual(target.read_bytes(), original)
        self.assertFalse((self.receiver / "auth.json").exists())
        self.assertTrue(self.restore("full")["ok"])
        self.assertIn(b"https://local.invalid", target.read_bytes())

        target.write_bytes(b"model:\n  provider: openai-codex\n  default: old\n")
        override = self.write(self.receiver, ".env", "HERMES_CODEX_BASE_URL=https://different.invalid\n")
        self.assert_error("auth_route", self.receiver, "import", "full", **confirmation)
        self.assertFalse((self.receiver / "auth.json").exists())
        override.unlink()
        self.assertTrue(self.request(self.receiver, "import", "full", **confirmation)["ok"])
        auth = json.loads((self.receiver / "auth.json").read_bytes())
        self.assertEqual(auth["credential_pool"]["openai-codex"], [{"access_token": "fixture-auth"}])

    @PRIVATE_STACK
    def test_public_digest_bound_to_full_ciphertext(self):
        self.request(self.sender, "export", "full")
        members = MODULE["read_zip"](self.archive.read_bytes())
        public = {key: value for key, value in members.items() if key.startswith("skills/")}
        name = "skills/topic/fixture/SKILL.md"
        members[name] = public[name] = b"Altered public skill\n"
        header = json.loads(members[MODULE["MANIFEST"]])
        header["public_sha256"] = MODULE["public_hash"](public)
        members[MODULE["MANIFEST"]] = MODULE["pack_json"](header)
        self.archive.write_bytes(MODULE["zip_bytes"](members))
        self.assert_error("authentication", self.receiver, "preview", "full")

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML, "Managed Hermes and Windows DPAPI required")
    def test_real_windows_vault_round_trip_with_separate_opt_in(self):
        vault = MODULE["vault_helpers"](self.sender)
        created = vault["handle_request"](self.sender, {"action": "create", "label": "Fixture entry",
                                                          "secret": "synthetic private vault contents"})
        retained = vault["handle_request"](self.receiver, {"action": "create", "label": "Target entry",
                                                            "secret": "different synthetic entry"})
        self.assertTrue(created["ok"] and retained["ok"])
        exported = self.request(self.sender, "export", "full", include_vault=True)
        self.assertTrue(exported["includes_vault"])
        raw = self.archive.read_bytes()
        self.assertNotIn(b"synthetic private vault contents", raw)
        self.assertNotIn(b"Fixture entry", raw)
        self.assertTrue(self.restore("full")["ok"])
        self.assertEqual([entry["label"] for entry in vault["export_entries"](self.receiver)], ["Target entry"])
        self.assertTrue(self.restore("full", include_vault=True)["ok"])
        entries = {entry["label"]: entry["secret"] for entry in vault["export_entries"](self.receiver)}
        self.assertEqual(entries, {"Fixture entry": "synthetic private vault contents",
                                   "Target entry": "different synthetic entry"})
        source_blob = (self.sender / MODULE["VAULT_FILE"]).read_bytes()
        imported_blob = (self.receiver / MODULE["VAULT_FILE"]).read_bytes()
        self.assertNotEqual(source_blob, imported_blob)
        self.assertNotIn(b"synthetic private vault contents", imported_blob)
        self.assertTrue(self.restore("full", include_vault=True)["ok"])
        self.assertEqual((self.receiver / MODULE["VAULT_FILE"]).read_bytes(), imported_blob)

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML, "Managed Hermes and Windows DPAPI required")
    def test_browser_permission_stays_local_and_conflicting_link_is_protected(self):
        vault = MODULE["vault_helpers"](self.sender)
        origin = "https://demo.example"
        def bound(identifier, label):
            return dict(id=identifier * 32, label=label, username="demo", secret="synthetic",
                        updated="2026-12-13T08:00:00+00:00", notes="", origin=origin,
                        native_handle="vault_" + identifier * 12)
        source = bound("a", "source")
        target = bound("b", "local")
        self.write(self.sender, MODULE["VAULT_FILE"], vault["encode_entries"]([source]))
        self.write(self.receiver, MODULE["VAULT_FILE"], vault["encode_entries"]([target]))
        self.request(self.sender, "export", "full", include_vault=True)
        _, private = MODULE["decrypted_archive"](self.archive.read_bytes(), self.passphrase, "full", MODULE["PRIVATE_FIXED"])
        self.assertNotIn(b"native_handle", private["vault.json"])
        self.assertEqual(json.loads(private["vault.json"])[0]["saved_origin"], origin)
        self.assertTrue(self.restore("full", include_vault=True)["ok"])
        retained, unbound = vault["export_entries"](self.receiver)
        self.assertEqual(retained, target)
        self.assertEqual(unbound, {**source, "origin": "", "native_handle": "", "saved_origin": origin})
        # Even a validly encrypted import containing native IDs cannot grant access.
        crafted = {"vault.json": MODULE["pack_json"]([source])}
        changes = MODULE["private_plan"](self.receiver, crafted, False, True, vault)
        self.assertEqual(changes, {})
        original = self.write(self.receiver, MODULE["VAULT_FILE"],
                              vault["encode_entries"]([{**source, "secret": "local version"}])).read_bytes()
        with self.assertRaises(TRANSFER_ERROR) as conflict:
            self.restore("full", include_vault=True)
        self.assertEqual(conflict.exception.code, "vault_conflict")
        self.assertEqual((self.receiver / MODULE["VAULT_FILE"]).read_bytes(), original)

    @PRIVATE_STACK
    def test_vault_unavailable_does_not_silently_export_a_partial_archive(self):
        vault = MODULE["vault_helpers"](self.sender)
        unavailable = mock.Mock(side_effect=vault["VaultError"]("synthetic private exception details"))
        vault["transfer_entries"] = unavailable
        with mock.patch.dict(PROFILE_TRANSFER.__globals__, vault_helpers=lambda profile: vault):
            self.assert_error("vault_unavailable", self.sender, "export", "full", include_vault=True)
            self.assertFalse(self.archive.exists())
            unavailable.assert_called_once()
            unavailable.reset_mock()
            self.assertFalse(self.request(self.sender, "export", "full")["includes_vault"])
            self.assertFalse(self.request(self.sender, "export", "skills", include_vault=True,
                                          path=str(self.root / "public.zip"))["includes_vault"])
            unavailable.assert_not_called()

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML, "Windows DPAPI required")
    def test_legacy_vault_import_has_no_browser_authorization(self):
        legacy = dict(id="a" * 32, label="Old entry", username="fixture", secret="test only legacy",
                      notes="", updated="2026-12-13T08:00:00+00:00")
        self.archive.write_bytes(MODULE["encrypt_archive"]({}, {"vault.json": MODULE["pack_json"]([legacy])},
                                                            self.passphrase, "full"))
        checked = self.request(self.receiver, "preview", "full")
        self.assertEqual(checked["grant_count"], 0)
        self.assert_error("invalid_request", self.receiver, "import", "full", confirm=True,
                          archive_id=checked["archive_id"], include_vault=True, restore_grants=True)
        self.assertFalse((self.receiver / MODULE["VAULT_FILE"]).exists())
        self.assertTrue(self.restore("full", include_vault=True)["ok"])
        vault = MODULE["vault_helpers"](self.receiver)
        self.assertEqual(vault["export_entries"](self.receiver), [{**legacy, "origin": "", "native_handle": ""}])
        self.assertFalse((self.receiver / "vault").exists())

    @PRIVATE_STACK
    def test_grants_require_explicit_confirmed_password_import_and_valid_encrypted_bindings(self):
        site = "https://work.example.invalid:8443"
        login = dict(id="d" * 32, username="example", label="Synthetic", secret="fixture-password",
                     notes="", updated="2026-12-13T08:00:00+00:00", saved_origin=site)
        encode, grants_file = MODULE["pack_json"], MODULE["GRANTS_FILE"]
        valid = {grants_file: encode({login["id"]: site}), "vault.json": encode([login])}
        self.archive.write_bytes(MODULE["encrypt_archive"]({}, valid, self.passphrase, "full"))
        checked = self.request(self.receiver, "preview", "full")
        self.assertEqual(checked["grant_count"], 1)
        self.assertEqual(self.request(self.receiver, "preview", "skills")["grant_count"], 0)
        confirmation = {"archive_id": checked["archive_id"], "confirm": True}
        self.assert_error("confirmation", self.receiver, "import", "full", include_vault=True, restore_grants=True)
        self.assert_error("invalid_request", self.receiver, "import", "full", restore_grants=True, **confirmation)
        self.assert_error("invalid_request", self.receiver, "import", "skills", include_vault=True,
                          restore_grants=True, **confirmation)
        self.assert_error("invalid_request", self.receiver, "import", "full", include_vault=True,
                          restore_grants=1, **confirmation)
        self.assert_error("invalid_request", self.receiver, "preview", "full", include_vault=True, restore_grants=True)
        for invalid in (
            {grants_file: valid[grants_file]},
            {**valid, grants_file: encode({login["id"]: "https://other.invalid"})},
            {**valid, grants_file: encode({"e" * 32: site})},
            {**valid, grants_file: encode([])},
            {**valid, grants_file: b'{"' + login["id"].encode() + b'":false,' + valid[grants_file][1:]},
            {**valid, "vault.json": encode([{**login, "origin": site, "native_handle": "vault_" + "1" * 12}])},
        ):
            blob = MODULE["encrypt_archive"]({}, invalid, self.passphrase, "full")
            self.archive.write_bytes(blob)
            self.assert_error("invalid_archive", self.receiver, "preview", "full")
            self.assert_error("confirmation", self.receiver, "import", "full", include_vault=True,
                              restore_grants=True, **confirmation)
            self.assert_error("invalid_archive", self.receiver, "import", "full", include_vault=True,
                              restore_grants=True, confirm=True, archive_id=MODULE["sha"](blob))
        self.assertFalse((self.receiver / MODULE["VAULT_FILE"]).exists())
        self.assertFalse((self.receiver / "vault").exists())
        self.assertFalse((self.receiver / grants_file).exists())

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML, "Windows DPAPI required")
    def test_grant_activation_follows_commit_and_failure_preserves_import(self):
        site = "https://example.invalid"
        entry = dict(id="c" * 32, username="fixture", label="Demo", secret="test-only-password", notes="",
                     updated="2026-12-13T08:00:00+00:00", saved_origin=site)
        private = {"vault.json": MODULE["pack_json"]([entry]),
                   MODULE["GRANTS_FILE"]: MODULE["pack_json"]({entry["id"]: site})}
        self.archive.write_bytes(MODULE["encrypt_archive"]({}, private, self.passphrase, "full"))
        vault = MODULE["vault_helpers"](self.receiver)
        activate = mock.Mock(side_effect=OSError("synthetic private error"))
        vault["restore_grants"] = activate
        with mock.patch.dict(PROFILE_TRANSFER.__globals__, vault_helpers=lambda profile: vault):
            with mock.patch.dict(PROFILE_TRANSFER.__globals__, install_full=mock.Mock(side_effect=OSError())):
                with self.assertRaises(OSError):
                    self.restore("full", include_vault=True, restore_grants=True)
            activate.assert_not_called()
            self.assertFalse((self.receiver / MODULE["VAULT_FILE"]).exists())
            result = self.restore("full", include_vault=True, restore_grants=True)
            activate.assert_called_once()
        self.assertTrue(result["ok"])
        self.assertEqual(result["grants_failed"], 1)
        self.assertNotIn("synthetic private error", str(result))
        self.assertEqual(vault["export_entries"](self.receiver), [{**entry, "origin": "", "native_handle": ""}])
        self.assertFalse((self.receiver / MODULE["GRANTS_FILE"]).exists())

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML and importlib.util.find_spec("hermes_cli"),
                         "Managed Hermes and Windows DPAPI required")
    def test_bulk_grants_native_and_panel_logins_partial_retry_and_idempotence(self):
        api, vault = MODULE["shipped_helper"]("tiit-browser-login.py", self.sender), MODULE["vault_helpers"](self.sender)
        for root in (self.sender, self.receiver):
            self.write(root, "config.yaml", "vault:\n  key_storage: file\n")
        site = "https://login.example.invalid:8443"
        with api["_native"](self.sender) as (store, *_):
            store.add_item("login", "Native", {"identifier_type": "username", "identifier": "first",
                                               "password": "synthetic first secret"}, origin=site)
        created = vault["handle_request"](self.sender, dict(action="create", username="second", label="Panel",
                                                             origin=site, secret="synthetic second secret"))
        self.assertTrue(created["ok"])
        entries = vault["export_entries"](self.sender)
        inactive = dict(id="a" * 32, username="inactive", label="Disabled", secret="synthetic inactive secret",
                        notes="", updated="2026-12-13T08:00:00+00:00", saved_origin=site)
        self.write(self.sender, MODULE["VAULT_FILE"], vault["encode_entries"]([*entries, inactive]))
        self.request(self.sender, "export", "full", include_vault=True)
        checked = self.request(self.receiver, "preview", "full")
        self.assertEqual(checked["grant_count"], 2)
        self.assertNotIn(MODULE["GRANTS_FILE"].encode(), self.archive.read_bytes())
        first = self.restore("full", include_vault=True)
        self.assertEqual(first["grants_restored"], 0)
        self.assertFalse((self.receiver / "vault").exists())
        original = vault["_native"]

        def fail_one(profile, operation, row):
            if operation == "publish" and row["username"] == "second":
                raise vault["VaultError"]("synthetic private error")
            return original(profile, operation, row)

        with mock.patch.dict(PROFILE_TRANSFER.__globals__, vault_helpers=lambda profile: vault), \
                mock.patch.dict(vault["restore_grants"].__globals__, _native=fail_one):
            partial = self.restore("full", include_vault=True, restore_grants=True)
        self.assertEqual((partial["grants_restored"], partial["grants_failed"]), (1, 1))
        retry = self.restore("full", include_vault=True, restore_grants=True)
        self.assertEqual((retry["grants_restored"], retry["grants_existing"], retry["grants_failed"]), (1, 1, 0))
        replay = self.restore("full", include_vault=True, restore_grants=True)
        self.assertEqual((replay["grants_restored"], replay["grants_existing"], replay["grants_failed"]), (0, 2, 0))
        with api["_native"](self.receiver) as (store, *_):
            self.assertCountEqual([(r.identifier, r.origin) for r in store.list_items()], [("first", site), ("second", site)])
        self.assertFalse((self.receiver / MODULE["GRANTS_FILE"]).exists())
        self.assertFalse(next(row for row in vault["export_entries"](self.receiver) if row["id"] == inactive["id"])["origin"])
        visible = MODULE["pack_json"]([checked, first, partial, retry, replay])
        for secret in (site, "synthetic", created["entry"]["id"], "native_handle", "vault_"):
            self.assertNotIn(secret.encode(), visible)

    @unittest.skipUnless(os.name == "nt" and HAS_CRYPTO and HAS_YAML and importlib.util.find_spec("hermes_cli"),
                         "Managed Hermes and Windows DPAPI required")
    def test_native_first_login_encrypted_roundtrip_and_return_to_owner(self):
        api = MODULE["shipped_helper"]("tiit-browser-login.py", self.sender)
        vault = MODULE["vault_helpers"](self.sender)
        for root in (self.sender, self.receiver):
            self.write(root, "config.yaml", "vault:\n  key_storage: file\n")
        site, label = "https://test-login.example.invalid:8443", "Synthetic browser login"
        username, password = "demo-user@example.invalid", "synthetic private browser passphrase"
        with api["_native"](self.sender) as (store, *_):
            item = store.add_item("login", label, {"identifier_type": "email", "identifier": username,
                                                   "password": password, "otp_secret": "JBSWY3DPEHPK3PXP"}, origin=site)
        native_blob = (self.sender / "vault" / "vault.json.enc").read_bytes()
        exported = self.request(self.sender, "export", "full", include_vault=True)
        self.assertTrue(exported["includes_vault"])
        preview = self.request(self.receiver, "preview", "full")
        self.assertTrue(preview["includes_vault"])
        self.assertTrue(self.restore("full")["ok"])
        self.assertFalse((self.receiver / MODULE["VAULT_FILE"]).exists())
        first = self.restore("full", include_vault=True)
        self.assertEqual(first["native_preserved"], 0)
        imported = (self.receiver / MODULE["VAULT_FILE"]).read_bytes()
        replay = self.restore("full", include_vault=True)
        self.assertEqual((self.receiver / MODULE["VAULT_FILE"]).read_bytes(), imported)
        self.assertFalse((self.receiver / "vault").exists())
        [login] = vault["export_entries"](self.receiver)
        self.assertEqual((login["label"], login["username"], login["secret"], login["saved_origin"]),
                         (label, username, password, site))
        self.assertFalse(login["native_handle"] or login["origin"])
        outer = MODULE["read_zip"](self.archive.read_bytes())
        visible = b"".join(outer.values()) + MODULE["pack_json"]([exported, preview, first, replay]) + imported
        for marker in (site, label, username, password, item.id, "JBSWY3DPEHPK3PXP"):
            self.assertNotIn(marker.encode(), visible)
        _, private = MODULE["decrypted_archive"](self.archive.read_bytes(), self.passphrase, "full", MODULE["PRIVATE_FIXED"])
        self.assertNotIn(b"JBSWY3DPEHPK3PXP", private["vault.json"])
        self.assertNotIn(item.id.encode(), private["vault.json"])
        # A returning archive must leave the existing native login authoritative.
        original = self.request(self.sender, "import", "full", confirm=True, archive_id=preview["archive_id"], include_vault=True)
        self.assertEqual(original["native_preserved"], 1)
        self.assertFalse((self.sender / MODULE["VAULT_FILE"]).exists())
        self.assertEqual((self.sender / "vault" / "vault.json.enc").read_bytes(), native_blob)
        # A different password saved on the receiving PC cannot supersede the native login either.
        result = vault["handle_request"](self.receiver, {"action": "update", "id": login["id"],
                                                          "secret": "second synthetic password"})
        self.assertTrue(result["ok"])
        self.archive = self.root / "return trip.zip"
        self.request(self.receiver, "export", "full", include_vault=True)
        back = self.request(self.sender, "preview", "full")
        returned = self.request(self.sender, "import", "full", confirm=True, archive_id=back["archive_id"], include_vault=True)
        self.assertEqual(returned["native_preserved"], 1)
        for marker in (label, username, site, item.id, password, "second synthetic password"):
            self.assertNotIn(marker.encode(), MODULE["pack_json"](returned))
        self.assertFalse((self.sender / MODULE["VAULT_FILE"]).exists())
        self.assertEqual((self.sender / "vault" / "vault.json.enc").read_bytes(), native_blob)

    @PRIVATE_STACK
    def test_failure_rolls_back_changes_and_env_has_no_executable_settings(self):
        self.write(self.sender, "memories/MEMORY.md", "incoming memory\n")
        target = self.write(self.receiver, "memories/MEMORY.md", "original memory\n")
        self.request(self.sender, "export", "full")
        preserve = MODULE["write_value"]

        def failure(profile, name, data):
            if name == "memories/MEMORY.md" and data == b"incoming memory\n":
                raise OSError("isolated fixture failure")
            preserve(profile, name, data)

        with mock.patch.dict(PROFILE_TRANSFER.__globals__, {"write_value": failure}):
            with self.assertRaises(OSError):
                self.restore("full")
        self.assertEqual(target.read_bytes(), b"original memory\n")
        self.assertFalse((self.receiver / "skills/topic/fixture/SKILL.md").exists())
        self.assertFalse((self.receiver / MODULE["PENDING"]).exists())
        self.archive.write_bytes(MODULE["encrypt_archive"]({}, {".env": b"PYTHONPATH=C:/outside\n"},
                                                               self.passphrase, "full"))
        preview = self.request(self.receiver, "preview", "full")
        self.assert_error("invalid_archive", self.receiver, "import", "full", include_auth=True, confirm=True,
                          archive_id=preview["archive_id"])
        self.assertFalse((self.receiver / ".env").exists())

    @PRIVATE_STACK
    def test_retry_recovers_authenticated_backup_left_by_failed_rollback(self):
        self.write(self.sender, "memories/MEMORY.md", "incoming\n")
        target = self.write(self.receiver, "memories/MEMORY.md", "original\n")
        self.request(self.sender, "export", "full")
        perform = MODULE["write_value"]

        def fail_apply_and_undo(profile, name, data):
            if name == "memories/MEMORY.md":
                raise OSError("Fixture could not write target")
            perform(profile, name, data)

        with mock.patch.dict(PROFILE_TRANSFER.__globals__, {"write_value": fail_apply_and_undo}):
            with self.assertRaises(TRANSFER_ERROR) as caught:
                self.restore("full")
        self.assertEqual(caught.exception.code, "recovery")
        marker = self.receiver / MODULE["PENDING"]
        self.assertTrue(marker.exists())
        self.assertNotIn(b"memories/", marker.read_bytes())
        self.assertTrue((self.receiver / "skills/topic/fixture/SKILL.md").exists())
        self.assertEqual(target.read_bytes(), b"original\n")
        for mode in ("full", "skills"):
            with self.subTest(mode=mode):
                blocked = self.root / f"blocked {mode} export.zip"
                self.assert_error("recovery", self.receiver, "export", mode, path=str(blocked))
                self.assertFalse(blocked.exists())
                self.assertTrue(marker.exists())
        self.assertTrue(self.restore("full")["ok"])
        self.assertFalse(marker.exists())
        self.assertEqual(target.read_bytes(), b"incoming\n")

    def test_traversal_busy_and_size_fail_before_publishing(self):
        payload = {"skills/topic/../SKILL.md": b"outside\n"}
        self.archive.write_bytes(MODULE["encrypt_archive"](payload, {}, "", "skills"))
        self.assert_error("invalid_archive", self.receiver, "preview")
        self.archive.unlink()
        active = self.write(self.sender, "runtime/active_sessions.json",
                            json.dumps({"entries": [{"pid": os.getpid()}]}))
        self.assert_error("busy", self.sender, "export")
        self.assertFalse(self.archive.exists())
        active.unlink()
        self.write(self.sender, "skills/topic/fixture/references/oversize.md",
                   b"x" * (MODULE["PUBLIC_FILE_LIMIT"] + 1))
        self.assert_error("invalid_archive", self.sender, "export")
        self.assertFalse(self.archive.exists())

    def test_stale_preview_rejects_changed_zip(self):
        self.request(self.sender, "export")
        first = self.request(self.receiver, "preview")
        self.archive.unlink()
        self.write(self.sender, "skills/topic/fixture/SKILL.md", "Different archive contents")
        self.request(self.sender, "export")
        self.assert_error("confirmation", self.receiver, "import", confirm=True, archive_id=first["archive_id"])
        self.assertFalse((self.receiver / "skills/topic/fixture/SKILL.md").exists())


if __name__ == "__main__":
    unittest.main()
