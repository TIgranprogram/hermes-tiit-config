import hashlib
import importlib.util
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
LIBRARY = ROOT / "mcp-library.py"
LIST = runpy.run_path(str(LIBRARY))["library"]
TRANSFER = runpy.run_path(str(ROOT / "profile-transfer.py"))
NAME = "skills/tiit-mcp-demo/"
SERVER = "scripts/server.py"
INFO = "references/tiit-mcp.json"
CODE = "from pathlib import Path\nPath(__file__).with_suffix('.ran').touch()\n"


def package(code=CODE):
    info = {"id": "demo", "version": 1, "kind": "catalog"}
    files = {"SKILL.md": "---\nname: tiit-mcp-demo\nscope: portable\n---\nExample\n"}
    if code:
        info.update(kind="local", sha256=hashlib.sha256(code.encode()).hexdigest())
        files[SERVER] = code.replace("\n", "\r\n")
    files[INFO] = json.dumps(info)
    return files


class McpLibraryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.a, self.b, self.store = (self.root / name for name in ("a/tiit", "b/tiit", "store"))
        self.store.mkdir()
        for profile in (self.a, self.b):
            (profile / "skills").mkdir(parents=True)
            (profile / "skills/.bundled_manifest").write_bytes(b"project-start\n")
            (profile / "distribution.yaml").write_bytes(b"name: tiit\n")

    def write(self, root, files):
        for name, data in files.items():
            path = root / NAME / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data.encode())

    def sync(self, profile):
        result = subprocess.run([sys.executable, "-I", "-B", str(ROOT / "experience-data.py"),
                                 "--profile", str(profile), "--store", str(self.store),
                                 "--state", str(profile.parent / "state")], check=True,
                                capture_output=True, encoding="utf-8")
        return json.loads(result.stdout)

    def test_two_computers_and_revision_no_activation(self):
        self.write(self.a, package())
        for profile in (self.a, self.b, self.a, self.b):
            self.assertEqual(self.sync(profile)["conflicts"], 0)
        result = subprocess.run([sys.executable, "-I", "-B", str(LIBRARY), "list", "--profile", str(self.b)],
                                capture_output=True, encoding="utf-8", check=True)
        self.assertEqual(json.loads(result.stdout), {"items": [{"id": "demo", "kind": "local", "configured": False}]})
        revision = package(CODE + "# new\n")
        self.write(self.b, revision)
        for profile in (self.b, self.a):
            self.assertEqual(self.sync(profile)["conflicts"], 0)
        self.assertEqual((self.a / NAME / SERVER).read_bytes(), revision[SERVER].encode())
        self.assertFalse((self.b / "config.yaml").exists())
        self.assertFalse(list(self.root.rglob("*.ran")))

    def test_malformed_manifests_and_extra_files_never_published(self):
        for mutation in ({INFO: '{"id":"demo","version":1,"kind":"local","command":"example"}'},
                         {INFO: '{"id":"demo","id":"demo","kind":"catalog","version":1}'},
                         {INFO: '{"id":"demo","kind":"catalog","version":true}'},
                         {INFO: '{"id":"other","kind":"catalog","version":1}'},
                         {SERVER: "print(1)"}, {"SKILL.md": "name: other"},
                         {INFO: package(None)[INFO], SERVER: CODE}, {"config.yaml": "private"}):
            with self.subTest(mutation=mutation):
                self.write(self.a, (package(None) if INFO in mutation else package()) | mutation)
                self.assertEqual(LIST(self.a)["items"], [])
                self.assertEqual(self.sync(self.a)["conflicts"], 1)
                self.assertFalse((self.store / NAME).exists())
                for path in (self.a / NAME).rglob("*"):
                    if path.is_file():
                        path.unlink()

    def test_remote_tampering_even_with_new_store_digest(self):
        self.write(self.a, package())
        self.sync(self.a)
        self.sync(self.b)
        self.write(self.store, {SERVER: "print(2)"})
        index = self.store / ".experience-manifest.json"
        data = json.loads(index.read_bytes())
        data["skills"]["tiit-mcp-demo"]["files"][SERVER] = hashlib.sha256(b"print(2)").hexdigest()
        index.write_bytes(json.dumps(data).encode())
        self.assertEqual(self.sync(self.b)["conflicts"], 1)
        self.assertEqual((self.b / NAME / SERVER).read_bytes(), package()[SERVER].encode())

    def test_concurrent_updates_do_not_mix_documents_and_code(self):
        self.write(self.a, package())
        self.sync(self.a)
        self.sync(self.b)
        revision = package(CODE + "# another revision\n")
        self.write(self.a, revision)
        self.write(self.b, {"SKILL.md": package()["SKILL.md"] + "Local edit\n"})
        self.assertEqual(self.sync(self.a)["conflicts"], 0)
        self.assertEqual(self.sync(self.b)["conflicts"], 1)
        self.assertEqual((self.store / NAME / "SKILL.md").read_bytes(), revision["SKILL.md"].encode())
        self.assertEqual((self.b / NAME / SERVER).read_bytes(), package()[SERVER].encode())

    def interrupt(self, profile, before_failure=None):
        sync = runpy.run_path(str(ROOT / "experience-data.py"))["run"]
        write = sync.__globals__["atomic_write"]
        attempts = []

        def fail_second(path, data):
            if path.name in ("server.py", "tiit-mcp.json", "SKILL.md"):
                attempts.append(path)
                if len(attempts) == 2:
                    if before_failure:
                        before_failure()
                    raise OSError("synthetic disk failure")
            write(path, data)

        args = mock.Mock(profile=profile, store=self.store, state=profile.parent / "state",
                         publish_skills_ready=False)
        with mock.patch.dict(sync.__globals__, atomic_write=fail_second):
            with self.assertRaisesRegex(OSError, "synthetic disk failure"):
                sync(args)
        self.assertEqual(len(attempts), 2)

    def test_failed_first_copy_and_update_retry_in_both_directions(self):
        self.write(self.a, package())
        self.interrupt(self.a)
        self.assertFalse((self.store / NAME).exists())
        self.assertEqual(self.sync(self.a)["conflicts"], 0)
        self.interrupt(self.b)
        self.assertFalse((self.b / NAME).exists())
        self.assertEqual(self.sync(self.b)["conflicts"], 0)
        revision = package(CODE + "# revision\n")
        self.write(self.a, revision)
        for sender, target in ((self.a, self.store), (self.b, self.b)):
            self.interrupt(sender)
            self.assertEqual((target / NAME / SERVER).read_bytes(), package()[SERVER].encode())
            self.assertEqual((target / NAME / INFO).read_bytes(), package()[INFO].encode())
            self.assertEqual(self.sync(sender)["conflicts"], 0)
            self.assertEqual((target / NAME / SERVER).read_bytes(), revision[SERVER].encode())

    def test_conflicting_local_edit_during_interruption_survives_retry(self):
        self.write(self.a, package())
        self.sync(self.a)
        self.sync(self.b)
        revision = package(CODE + "# revision\n")
        self.write(self.a, revision)
        self.sync(self.a)
        edit = package()["SKILL.md"] + "Local change\n"
        self.interrupt(self.b, lambda: self.write(self.b, {"SKILL.md": edit}))
        self.assertEqual(self.sync(self.b)["conflicts"], 1)
        self.assertEqual((self.b / NAME / "SKILL.md").read_bytes(), edit.encode())
        self.assertEqual((self.b / NAME / SERVER).read_bytes(), package()[SERVER].encode())
        self.assertEqual((self.store / NAME / SERVER).read_bytes(), revision[SERVER].encode())

    def test_process_interrupted_between_renames_only_recovers_known_backup(self):
        self.write(self.a, package())
        self.sync(self.a)
        self.sync(self.b)
        target = self.b / NAME
        backup = target.with_name(".previous-" + target.name)
        target.rename(backup)
        self.assertEqual(self.sync(self.b)["conflicts"], 0)
        self.assertEqual((target / SERVER).read_bytes(), package()[SERVER].encode())
        target.rename(backup)
        (backup / "SKILL.md").write_bytes(b"unexpected local file")
        self.assertEqual(self.sync(self.b)["conflicts"], 1)
        self.assertFalse(target.exists())
        self.assertEqual((backup / "SKILL.md").read_bytes(), b"unexpected local file")

    def test_locked_destination_rolls_back_and_retries(self):
        self.write(self.a, package())
        self.sync(self.a)
        self.sync(self.b)
        revision = package(CODE + "# revision\n")
        self.write(self.a, revision)
        self.sync(self.a)
        publish = runpy.run_path(str(ROOT / "experience-data.py"))["publish_mcp"]
        target = self.b / NAME
        rename = Path.rename

        def locked(path, dest):
            if dest == target and path.name == target.name:
                raise PermissionError("synthetic lock")
            return rename(path, dest)

        with mock.patch.object(Path, "rename", locked):
            with self.assertRaisesRegex(PermissionError, "synthetic lock"):
                publish(target, revision, package())
        self.assertEqual((target / SERVER).read_bytes(), package()[SERVER].encode())
        self.assertEqual(self.sync(self.b)["conflicts"], 0)
        self.assertEqual((target / SERVER).read_bytes(), revision[SERVER].encode())

    def test_nonportable_data_and_secret_in_otherwise_valid_code(self):
        for content in ("# https://example.invalid/path?q=test", "# C:/Users/fixture",
                        'api_key = "example-value"'):
            self.write(self.a, package(CODE + content))
            self.assertEqual(self.sync(self.a)["conflicts"], 1)
            self.assertFalse((self.store / NAME).exists())

    @unittest.skipUnless(importlib.util.find_spec("yaml") or importlib.util.find_spec("hermes_yaml"), "needs YAML")
    def test_only_safe_ids_and_never_command_or_url(self):
        self.write(self.a, package(None))
        (self.a / "config.yaml").write_bytes(b"mcp_servers:\n  demo: {command: private}\n"
                                             b"  other: {url: 'https://example.invalid/?key=private'}\n"
                                             b"  'bad?id': {}\n  sk-abcdefghijklmnopqrstuv: {}\n")
        self.assertEqual(LIST(self.a)["items"], [{"id": "demo", "kind": "catalog", "configured": True},
                                                {"id": "other", "kind": "configured", "configured": True}])
        source = (self.a / "config.yaml").read_bytes()
        self.assertEqual(TRANSFER["portable_settings"](source)[1], {})
        with self.assertRaises(TRANSFER["TransferError"]):
            TRANSFER["preserve_settings"](self.b, b'{"mcp_servers":{"demo":{"command":"example"}}}')

    def test_zip_import_never_runs_server_or_accepts_tampered_package(self):
        self.write(self.a, package())
        path = self.root / "test.zip"
        transfer = TRANSFER["transfer"]
        opts = {"mode": "skills", "path": str(path)}
        transfer(self.a, dict(opts, action="export"))
        preview = transfer(self.b, dict(opts, action="preview"))
        transfer(self.b, dict(opts, action="import", confirm=True, archive_id=preview["archive_id"]))
        self.assertTrue((self.b / NAME / SERVER).is_file())
        self.assertFalse((self.b / "config.yaml").exists())
        self.assertFalse(list(self.root.rglob("*.ran")))
        public = {NAME + key: val.encode() for key, val in package().items()}
        public[NAME + SERVER] = b"print(123)"
        path.write_bytes(TRANSFER["encrypt_archive"](public, {}, "", "skills"))
        with self.assertRaises(TRANSFER["TransferError"]) as caught:
            transfer(self.b, dict(opts, action="preview"))
        self.assertEqual(caught.exception.code, "invalid_archive")
