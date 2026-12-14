import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import zipfile


MATERIALS = runpy.run_path(str(Path(__file__).resolve().parents[1] / "study-materials.py"))
DESCRIBE = MATERIALS["describe"]
XLS_NS = MATERIALS["XLS_NS"].strip("{}")


class StudyMaterialsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve() / "Проект"
        self.root.mkdir()

    def write(self, name, value):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(value.encode() if isinstance(value, str) else value)
        return path

    def zip(self, name, members):
        with zipfile.ZipFile(self.root / name, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for path, content in members.items():
                archive.writestr(path, content)

    def describe(self, *refs, entry=None, module_id="product-42"):
        return DESCRIBE(self.root, SimpleNamespace(id=module_id, entry=entry, refs=set(refs)))

    def test_reads_card_dxf_and_bom_and_keeps_cad_geometry_unread(self):
        self.write("Карточка.md", "# Монтаж\nПроверка креплений\nПодпись: Test Person")
        self.write("Узел-1.dxf", "\n".join((
            "0", "SECTION", "2", "HEADER", "9", "$INSUNITS", "70", "4", "0", "ENDSEC",
            "0", "SECTION", "2", "TABLES", "0", "LAYER", "2", "fixture layer", "0", "ENDSEC",
            "0", "SECTION", "2", "BLOCKS", "0", "BLOCK", "70", "4", "1",
            "https://example.invalid/fixture.dwg", "0", "ENDBLK", "0", "ENDSEC",
            "0", "SECTION", "2", "ENTITIES", "0", "LINE", "0", "CIRCLE", "0", "DIMENSION",
            "0", "ENDSEC", "0", "EOF",
        )))
        self.write("Узел-1.idw", b"fixture binary data")
        self.write("Узел-1.dwg", b"AC1032fixture binary data")
        self.write("Узел-1.step", "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('AUTOMOTIVE_DESIGN'));")
        self.zip("Узел-1 спецификация.xlsx", {
            "xl/sharedStrings.xml": f"<sst xmlns='{XLS_NS}'><si><t>Наименование</t></si>"
            "<si><t>Количество</t></si><si><t>Secret Fixture Bracket</t></si></sst>",
            "xl/worksheets/sheet1.xml": f"<worksheet xmlns='{XLS_NS}'><sheetData>"
            "<row><c r='A1' t='s'><v>0</v></c><c r='D1' t='s'><v>1</v></c></row>"
            "<row><c r='A2' t='s'><v>2</v></c><c r='D2'><v>3</v></c></row>"
            "<row><c r='A3' t='inlineStr'><is><t>Fixture</t></is></c>"
            "<c r='D3'><f>[evil.xlsx]Sheet!A1</f><v>9</v></c></row></sheetData></worksheet>",
        })
        result = self.describe("Узел-1.idw", "Узел-1.dxf", "Узел-1.dwg", "Узел-1.step", "Узел-1 спецификация.xlsx",
                               entry="Карточка.md")
        rows = {row["path"]: row for row in result["sources"]}
        self.assertEqual(result["parsed"], 3)
        self.assertEqual(rows["Карточка.md"]["topics"], ["installation", "inspection"])
        self.assertEqual(rows["Узел-1.dxf"]["entity_types"], {"LINE": 1, "CIRCLE": 1, "DIMENSION": 1})
        self.assertEqual(rows["Узел-1.dxf"]["units"], "mm")
        self.assertEqual(rows["Узел-1.dxf"]["external_blocks"], 1)
        self.assertEqual(rows["Узел-1.idw"]["reason"], "cad_geometry_unread")
        self.assertEqual(rows["Узел-1.dwg"]["version"], "AC1032")
        self.assertEqual(rows["Узел-1.step"]["schema"], "AUTOMOTIVE_DESIGN")
        self.assertEqual(rows["Узел-1 спецификация.xlsx"]["fields"], ["name", "quantity"])
        self.assertEqual(rows["Узел-1 спецификация.xlsx"]["item_rows"], 2)
        self.assertEqual(rows["Узел-1 спецификация.xlsx"]["quantity_rows"], 1)
        self.assertTrue(result["relations"])
        self.assertEqual(result["relations"][0]["basis"], "filename")
        self.assertIn("Узел-1 спецификация.xlsx", result["relations"][0]["files"])
        serialized = json.dumps(result, ensure_ascii=False)
        for value in ("Test Person", "example.invalid", "Fixture Bracket", "evil.xlsx"):
            self.assertNotIn(value, serialized)

    def test_reads_semicolon_csv_and_docx_without_project_macros_or_external_parts(self):
        self.write("Состав.csv", 'Сборочная единица;Детали\nАртикул;Наименование;Кол-во\n'
                                'A123;"Кронштейн, верхний";4\nB321;Вал;1,5\n'.encode("cp1251"))
        ns = MATERIALS["DOC_NS"].strip("{}")
        self.zip("Руководство.docx", {
            "word/document.xml": f'<w:document xmlns:w="{ns}"><w:body>'
                                 '<w:p><w:r><w:t>Техническое обслуживание</w:t></w:r></w:p>'
                                 '</w:body></w:document>',
            "word/vbaProject.bin": "never executed",
            "word/_rels/document.xml.rels": "never loaded",
        })
        result = self.describe("Состав.csv", "Руководство.docx", module_id="section-config")
        rows = {row["path"]: row for row in result["sources"]}
        self.assertEqual(rows["Состав.csv"]["fields"], ["name", "part", "quantity"])
        self.assertEqual(rows["Состав.csv"]["item_rows"], 2)
        self.assertEqual(rows["Состав.csv"]["quantity_rows"], 2)
        self.assertEqual(rows["Руководство.docx"]["topics"], ["maintenance"])

    def test_excludes_paths_outside_root_private_names_and_files_unassigned_to_module(self):
        outside = self.root.parent / "outside.dxf"
        outside.write_text("outside fixture", encoding="utf-8")
        self.write("nested/in-scope.txt", "Резка")
        self.write("elsewhere/unassigned.dxf", "unassigned fixture")
        self.write("tokens/credential-fixture.txt", "secret fixture")
        self.write("fixture@example.invalid.txt", "contact fixture")
        result = self.describe("../outside.dxf", str(outside), "../Проект/nested/in-scope.txt",
                               "nested\\in-scope.txt", "tokens/credential-fixture.txt",
                               "fixture@example.invalid.txt", "\\outside.dxf")
        self.assertEqual([row["path"] for row in result["sources"]], ["nested/in-scope.txt"])
        self.assertEqual(result["counts"], {"txt": 1})
        self.assertEqual(self.describe("nested/in-scope.txt", module_id="overview")["sources"], [])

    def test_reparse_directory_and_hard_link_are_excluded(self):
        outside = self.root.parent / "outside"
        outside.mkdir()
        payload = outside / "jump.dxf"
        payload.write_text("external fixture", encoding="utf-8")
        os.link(payload, self.root / "hard.dxf")
        jump = self.root / "linked"
        try:
            jump.symlink_to(outside, target_is_directory=True)
        except OSError:
            if os.name != "nt":
                raise
            done = subprocess.run(["cmd", "/c", "mklink", "/J", str(jump), str(outside)], capture_output=True)
            self.assertEqual(done.returncode, 0)
        self.addCleanup(jump.rmdir if os.name == "nt" else jump.unlink)
        result = self.describe("linked/jump.dxf", "hard.dxf")
        self.assertEqual(result["counts"], {})
        self.assertEqual(result["sources"], [])
        self.assertEqual(result["unavailable"], 2)

    def test_context_limit_and_malformed_formats(self):
        long_names = ["сборка-" + "я" * 190 + f"-{index}.txt" for index in range(20)]
        for path in long_names:
            self.write(path, "Контроль, сварка, резка")
        self.write("malformed.dxf", "0\nEOF\n")
        self.write("binary.dxf", b"AutoCAD Binary DXF\r\n\x1a\0")
        self.write("broken.xlsx", b"bad zip")
        self.zip("unsafe.xlsx", {"xl/worksheets/sheet1.xml": "<!DOCTYPE a><worksheet/>"})
        self.write("large.xlsx", b"0" * (MATERIALS["MAX_BYTES"] + 1))
        names = ["malformed.dxf", "binary.dxf", "broken.xlsx", "unsafe.xlsx", "large.xlsx"]
        rows = {row["path"]: row for row in self.describe(*names)["sources"]}
        self.assertEqual(rows["binary.dxf"]["status"], "inventory")
        self.assertEqual(rows["malformed.dxf"]["status"], "unreadable")
        self.assertEqual(rows["unsafe.xlsx"]["status"], "unreadable")
        self.assertEqual(rows["broken.xlsx"]["status"], "unreadable")
        self.assertEqual(rows["large.xlsx"]["reason"], "file_limit")
        result = self.describe(*long_names, *names)
        self.assertLessEqual(len(json.dumps(result, ensure_ascii=False)), MATERIALS["MAX_CONTEXT"])
        self.assertGreater(result["omitted"], 0)
        self.assertEqual(result["counts"]["txt"], len(long_names))

    def test_allows_sim_product_path_without_allowing_arbitrary_long_tokens(self):
        code = "ab" * 16
        product = f"sim-{code}/spec.csv"
        token = f"{code}/spec.csv"
        self.write(product, "Название;Количество\nДеталь;2\n")
        self.write(token, "Название;Количество\nДеталь;1\n")
        result = self.describe(token, product)
        self.assertEqual(result["counts"], {"csv": 1})
        self.assertEqual(result["sources"][0]["path"], product)

    def test_pdf_timeout_reports_a_limit(self):
        self.write("fixture.pdf", b"%PDF-1.4")
        with mock.patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("pdf", 4)):
            result = self.describe("fixture.pdf")
        self.assertEqual(result["sources"][0]["reason"], "pdf_timeout")

    def test_pdf_text_is_read_without_echoing_content(self):
        content = b"BT /F1 14 Tf 50 100 Td (Installation fixture) Tj ET"
        objects = (
            b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] "
            b"/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            b"<< /Length %d >>\nstream\n%s\nendstream" % (len(content), content),
            b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        )
        data = bytearray(b"%PDF-1.4\n")
        offsets = []
        for index, value in enumerate(objects, 1):
            offsets.append(len(data))
            data.extend(b"%d 0 obj\n%s\nendobj\n" % (index, value))
        xref = len(data)
        data.extend(b"xref\n0 6\n0000000000 65535 f \n")
        for offset in offsets:
            data.extend(b"%010d 00000 n \n" % offset)
        data.extend(b"trailer << /Size 6 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % xref)
        self.write("fixture.pdf", data)
        result = self.describe("fixture.pdf")
        report = result["sources"][0]
        if report.get("reason") == "pdf_reader_unavailable":
            self.skipTest("optional reader unavailable in isolated Python")
        self.assertEqual((report["status"], report["pages_examined"]), ("parsed", 1))
        self.assertEqual(report["topics"], ["installation"])
        self.assertNotIn("Installation fixture", json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    unittest.main()
