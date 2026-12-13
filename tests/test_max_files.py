"""Synthetic MAX attachment receipts. No access to the user's Downloads directory."""

import io
import os
from pathlib import Path
import runpy
import tempfile
import time
import unittest
from unittest import mock
import zipfile


SAVE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "plugins/tiit-learning/max_files.py"))["save"]
FILES = SAVE.__globals__
PDF = b"%PDF-1.4\n% synthetic document\n%%EOF\n"


def office(part, extra=None):
    contents = io.BytesIO()
    with zipfile.ZipFile(contents, "w") as archive:
        archive.writestr("[Content_Types].xml", "<Types/>")
        archive.writestr(part, "<document/>")
        if extra:
            archive.writestr(extra, "synthetic")
    return contents.getvalue()


class MaxFilesTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.downloads = self.base / "Загрузки QA"
        self.downloads.mkdir()
        self.folder = self.downloads / "Hermes TIIT" / "MAX"
        patch = mock.patch.dict(FILES, _downloads=lambda: self.downloads)
        patch.start()
        self.addCleanup(patch.stop)
        self.deadline = time.monotonic() + 10

    def test_exact_selection_and_windows_origin_mark(self):
        name = "Отчёт № 2026 (1).PDF"
        calls = []

        def trigger(folder):
            self.assertEqual(folder.parent, self.folder)
            self.assertEqual(list(folder.iterdir()), [])
            calls.append(folder)
            pending = folder / "partial.crdownload"
            pending.write_bytes(PDF)
            pending.rename(folder / name)

        self.assertEqual(SAVE(name, trigger, self.deadline), name)
        self.assertEqual(len(calls), 1)
        self.assertFalse(calls[0].exists())
        self.assertEqual([f.name for f in self.folder.iterdir()], [name])
        self.assertEqual((self.folder / name).read_bytes(), PDF)
        if os.name == "nt":
            self.assertIn(b"ZoneId=3", Path(str(self.folder / name) + ":Zone.Identifier").read_bytes())

    @unittest.skipUnless(os.name == "nt", "Windows origin streams")
    def test_existing_origin_mark_is_not_downgraded(self):
        mark = b"[ZoneTransfer]\r\nZoneId=4\r\n"

        def trigger(folder):
            (folder / "demo.pdf").write_bytes(PDF)
            (folder / "demo.pdf:Zone.Identifier").write_bytes(mark)

        SAVE("demo.pdf", trigger, self.deadline)
        self.assertEqual((self.folder / "demo.pdf:Zone.Identifier").read_bytes(), mark)

    def test_supported_file_signatures(self):
        for name, data in {
            "a.docx": office("word/document.xml"), "a.xlsx": office("xl/workbook.xml"),
            "a.pptx": office("ppt/presentation.xml"), "a.txt": "Пример".encode(),
            "a.png": b"\x89PNG\r\n\x1a\nsyntheticIEND\xaeB\x60\x82",
            "a.jpg": b"\xff\xd8\xffsynthetic\xff\xd9", "a.jpeg": b"\xff\xd8\xffsynthetic\xff\xd9",
            "a.gif": b"GIF89asynthetic;", "a.webp": b"RIFF\x08\x00\x00\x00WEBPVP8 ",
        }.items():
            with self.subTest(name=name):
                SAVE(name, lambda d: (d / name).write_bytes(data), self.deadline)
                self.assertEqual((self.folder / name).read_bytes(), data)

    def test_invalid_names_rejected_before_click(self):
        trigger = mock.Mock()
        for name in (None, "", ".", "..", "a", ".x.pdf", "a.pdf ", " 1.pdf", "a\x00.pdf", "a\u202e.pdf",
                     "x.pdf:stream.txt", "a/b.pdf", "..\\a.pdf", "C:\\a.pdf", "\\\\remote\\a.pdf",
                     "https://example.invalid/x.pdf", "con.pdf", "LPT1.txt", "COM¹.pdf", "nul .txt",
                     "run.EXE.pdf", "a.js", "delivery.docm", "a.url", "a.lnk", "a.svg", "x" * 120 + ".txt"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                SAVE(name, trigger, self.deadline)
        trigger.assert_not_called()
        self.assertFalse(self.folder.exists())

    def test_collision_before_and_during_download(self):
        self.folder.mkdir(parents=True)
        target = self.folder / "a.pdf"
        target.write_bytes(b"keep")
        trigger = mock.Mock()
        with self.assertRaises(FileExistsError):
            SAVE(target.name, trigger, self.deadline)
        trigger.assert_not_called()
        self.assertEqual(target.read_bytes(), b"keep")
        other = self.folder / "b.pdf"

        def collide(staging):
            (staging / other.name).write_bytes(PDF)
            other.write_bytes(b"new")

        with self.assertRaises(FileExistsError):
            SAVE(other.name, collide, self.deadline)
        self.assertEqual(other.read_bytes(), b"new")
        self.assertEqual(set(self.folder.iterdir()), {target, other})

    def test_mismatched_names_multiple_files_and_hardlinks(self):
        outside = self.base / "outside.pdf"
        outside.write_bytes(PDF)
        for trigger in (
            lambda d: (d / "A.PDF").write_bytes(PDF),
            lambda d: (d / "a (1).pdf").write_bytes(PDF),
            lambda d: ((d / "a.pdf").write_bytes(PDF), (d / "x").write_bytes(PDF)),
            lambda d: (d / "a.pdf").mkdir(),
            lambda d: os.link(outside, d / "a.pdf"),
        ):
            with self.assertRaises(ValueError):
                SAVE("a.pdf", trigger, self.deadline)
            self.assertEqual(list(self.folder.iterdir()), [])
            self.assertEqual(outside.read_bytes(), PDF)

    def test_reject_redirected_directory_before_click(self):
        self.folder.mkdir(parents=True)
        entry = FILES["_entry"]

        def reject_folder(path, directory=False):
            if path == self.folder.parent:
                raise ValueError("unsafe_entry")
            return entry(path, directory)

        trigger = mock.Mock()
        with mock.patch.dict(FILES, _entry=reject_folder), self.assertRaises(ValueError):
            SAVE("a.pdf", trigger, self.deadline)
        trigger.assert_not_called()
        for path in (Path("relative"), self.base / ".." / "elsewhere"):
            with mock.patch.dict(FILES, _downloads=lambda: path), self.assertRaises(ValueError):
                SAVE("a.pdf", trigger, self.deadline)
        trigger.assert_not_called()

    @unittest.skipUnless(os.name == "nt", "NTFS junctions")
    def test_reject_real_junction_and_leave_target_untouched(self):
        import _winapi

        outside = self.base / "other"
        outside.mkdir()
        marker = outside / "keep.txt"
        marker.write_bytes(b"keep")
        _winapi.CreateJunction(str(outside), str(self.folder.parent))
        trigger = mock.Mock()
        try:
            with self.assertRaises(ValueError):
                SAVE("a.pdf", trigger, self.deadline)
            trigger.assert_not_called()
        finally:
            self.folder.parent.rmdir()

        def redirect(staging):
            _winapi.CreateJunction(str(outside), str(staging / "a.pdf"))

        with self.assertRaises(ValueError):
            SAVE("a.pdf", redirect, self.deadline)
        self.assertEqual(list(self.folder.iterdir()), [])
        self.assertEqual(list(outside.iterdir()), [marker])
        self.assertEqual(marker.read_bytes(), b"keep")

    def test_browser_callback_and_saver_together_without_network(self):
        path = Path(__file__).resolve().parents[1] / "plugins/tiit-learning/max_chat.py"
        download = runpy.run_path(str(path))["_download"]
        call = mock.Mock()
        name = "demo.pdf"

        def operate(step):
            self.assertEqual(step, "download")
            self.assertEqual(call.call_args.kwargs["behavior"], "allow")
            folder = Path(call.call_args.kwargs["downloadPath"])
            self.assertEqual(folder.parent, self.folder)
            guid = "a" * 36
            call.on_download("Browser.downloadWillBegin", {
                "guid": guid, "frameId": "frame", "suggestedFilename": name,
            })
            (folder / name).write_bytes(PDF)
            call.on_download("Browser.downloadProgress", {
                "guid": guid, "state": "completed", "receivedBytes": len(PDF), "totalBytes": len(PDF),
            })
            return "clicked"

        with mock.patch.dict(download.__globals__, _load=lambda module: {"save": SAVE}):
            result = download(call, "frame", operate, name, self.deadline)
        self.assertEqual(result["items"], [name])
        self.assertEqual(result["status"], "ok")
        self.assertEqual(call.call_args.kwargs["behavior"], "deny")
        self.assertEqual(list(self.folder.iterdir()), [self.folder / name])
        self.assertEqual((self.folder / name).read_bytes(), PDF)

    def test_reject_empty_oversized_disguised_and_macro_documents(self):
        for name, data in (
            ("a.pdf", b""), ("a.pdf", b"MZ%PDF-1.7\n%%EOF"), ("a.txt", b"\x00\x01"),
            ("a.docx", b"PK\x03\x04broken"), ("a.xlsx", office("word/document.xml")),
            ("a.docx", office("word/document.xml", "word/vbaProject.bin")),
            ("a.pptx", office("ppt/presentation.xml", "../payload")),
        ):
            with self.subTest(name=name), self.assertRaises(ValueError):
                SAVE(name, lambda d: (d / name).write_bytes(data), self.deadline)
            self.assertEqual(list(self.folder.iterdir()), [])
        with mock.patch.dict(FILES, MAX_BYTES=8), self.assertRaisesRegex(ValueError, "file_too_large"):
            SAVE("a.pdf", lambda d: (d / "a.pdf.crdownload").write_bytes(PDF), self.deadline)
        self.assertEqual(list(self.folder.iterdir()), [])

    def test_stop_before_cleanup_and_no_partial_download(self):
        def trigger(staging):
            (staging / "a.pdf.crdownload").write_bytes(PDF)
            raise OSError("interrupted")

        trigger.cancel = mock.Mock()
        with self.assertRaises(OSError):
            SAVE("a.pdf", trigger, self.deadline)
        trigger.cancel.assert_called_once_with()
        self.assertEqual(list(self.folder.iterdir()), [])
        with self.assertRaises(TimeoutError):
            SAVE("a.pdf", lambda d: (d / "a.pdf.crdownload").write_bytes(PDF), time.monotonic() + 0.15)
        self.assertEqual(list(self.folder.iterdir()), [])
        expired = mock.Mock()
        with self.assertRaises(TimeoutError):
            SAVE("a.pdf", expired, time.monotonic() - 1)
        expired.assert_not_called()


if __name__ == "__main__":
    unittest.main()
