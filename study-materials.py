#!/usr/bin/env python3
"""Collect bounded, read-only evidence for an engineering study module."""

from collections import Counter, defaultdict
import csv
import io
from itertools import islice
import json
import ntpath
import os
from pathlib import Path, PureWindowsPath
import re
import stat
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
import zipfile
import zlib


TEXT = {".md", ".txt", ".rst"}
CAD = {".dwg", ".idw", ".ipt", ".iam", ".sldasm", ".sldprt", ".slddrw",
       ".igs", ".iges", ".stp", ".step", ".stl", ".jt", ".x_t", ".x_b", ".ifc"}
FORMATS = CAD | TEXT | {".dxf", ".xlsx", ".csv", ".tsv", ".pdf", ".docx", ".doc", ".rtf", ".xls", ".xlsm"}
MAX_REFS = 1024
MAX_READS = 12
MAX_BYTES = 2 * 1024 * 1024
MAX_XML = 512 * 1024
MAX_CONTEXT = 2000
MAX_PDF = 2
MAX_SCAN_SECONDS = 3
MAX_SAMPLE_SECONDS = 9
PRODUCT_PATH_ID = re.compile(r"(?i)(^|/)sim-[0-9a-f]{32}(?=$|[./])")
FILE_ROLE = re.compile(r"(?i)[\s_.-]+(?:спецификация|черт[её]ж|сборка|паспорт|bom|drawing|assembly)$")
PRIVATE_PATH = re.compile(
    r"(?i)@|(?:^|[/_. -])(?:secrets?|tokens?|credentials?|passwords?|личное|персональн\w*|парол\w*)(?:$|[/_. -])"
    r"|\+\d[ .()-]*(?:\d[ .()-]*){9,}|(?:^|[^\w])\d{3}[- ]\d{3}[- ]\d{3}[ -]\d{2}(?:$|[^\w])"
    r"|[a-z0-9_+=-]{32,}"
)
OPERATIONS = {
    "assembly": r"(?i)\b(?:сборк\w*|assembl(?:y|e))\b",
    "installation": r"(?i)\b(?:монтаж\w*|установк\w*|install\w*)\b",
    "maintenance": r"(?i)\b(?:обслуживани\w*|уход|maintenance)\b",
    "inspection": r"(?i)\b(?:провер\w*|контрол\w*|inspect\w*)\b",
    "safety": r"(?i)\b(?:безопасност\w*|safety)\b",
    "welding": r"(?i)\b(?:свар\w*|weld\w*)\b",
    "cutting": r"(?i)\b(?:резк\w*|раскро\w*|cutting)\b",
}
DXF_ENTITIES = set("LINE CIRCLE ARC ELLIPSE POINT INSERT TEXT MTEXT POLYLINE LWPOLYLINE SPLINE "
                   "DIMENSION HATCH SOLID 3DFACE 3DSOLID MESH LEADER IMAGE VIEWPORT".split())
DXF_UNITS = {0: "unspecified", 1: "inch", 2: "foot", 4: "mm", 5: "cm", 6: "m", 13: "um"}
XLS_NS = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
DOC_NS = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
HEADERS = {
    "position": {"поз", "позиция", "pos", "position", "item", "itemno"},
    "name": {"наименование", "деталь", "описание", "название", "description", "name", "partname"},
    "part": {"обозначение", "артикул", "код", "номердетали", "partnumber", "partno", "article", "sku"},
    "quantity": {"колво", "колич", "количество", "кол", "шт", "quantity", "qty"},
    "material": {"материал", "material"},
}
HEADER_FIELDS = {label: key for key, labels in HEADERS.items() for label in labels}


def is_reserved(part):
    checker = getattr(ntpath, "isreserved", None)
    if checker is not None:
        return checker(part)
    return PureWindowsPath(part).is_reserved()


def path_parts(value):
    if not isinstance(value, str) or not value or len(value) > 400:
        return ()
    if any(ord(char) < 32 or ord(char) == 127 for char in value) or any(
        char in value for char in ':*?"<>|'
    ):
        return ()
    value = value.replace("\\", "/")
    if PRIVATE_PATH.search(PRODUCT_PATH_ID.sub(r"\1sim-item", value)):
        return ()
    parts = tuple(value.split("/"))
    if any(not part or part.startswith((".", "~")) or part.endswith((".", " "))
           or is_reserved(part) for part in parts):
        return ()
    return parts


def link(info):
    return stat.S_ISLNK(info.st_mode) or bool(getattr(info, "st_file_attributes", 0) & 0x400)


def in_project(root, parts):
    """Return file metadata after checking every relative component."""
    cursor = root
    try:
        for part in parts[:-1]:
            cursor /= part
            info = cursor.lstat()
            if not stat.S_ISDIR(info.st_mode) or link(info):
                return None
        path = cursor / parts[-1]
        info = path.lstat()
        if stat.S_ISREG(info.st_mode) and not link(info) and info.st_nlink <= 1:
            return info
    except OSError:
        pass
    return None


def decode_text(data):
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16", errors="ignore")
    try:
        return data.decode("utf-8-sig")
    except UnicodeError:
        return data.decode("cp1251", errors="replace")


def topics(text):
    return [label for label, pattern in OPERATIONS.items() if re.search(pattern, text)]


def technical_text(data, truncated):
    text = decode_text(data)
    if "\x00" in text or not text.strip():
        return {"status": "limited", "reason": "no_text"}
    lines = text.splitlines()
    return {"status": "parsed", "sample": truncated, "lines": len(lines),
            "topics": topics(text)}


def dxf(data, truncated):
    if data.startswith(b"AutoCAD Binary DXF"):
        return {"status": "inventory", "reason": "binary_dxf"}
    lines = decode_text(data).splitlines()
    if truncated:
        lines.pop()
    pairs = zip(lines[::2], lines[1::2])
    section = None
    section_start = False
    header_variable = None
    sections = set()
    entities = Counter()
    layers = 0
    block_refs = 0
    block = False
    units = None
    eof = False
    for code, value in pairs:
        code = code.strip()
        value = value.strip()
        if code == "0" and value == "SECTION":
            section_start = True
        elif section_start and code == "2":
            section = value
            sections.add(section)
            section_start = False
        elif code == "0" and value == "ENDSEC":
            section = None
        elif code == "0" and value == "EOF":
            eof = True
            break
        elif section == "HEADER" and code == "9":
            header_variable = value
        elif section == "HEADER" and header_variable == "$INSUNITS" and code == "70":
            units = DXF_UNITS.get(int(value), "other") if value.isascii() and value.isdigit() and len(value) < 6 else None
        elif section == "TABLES" and code == "0" and value == "LAYER":
            layers += 1
        elif section == "BLOCKS" and code == "0":
            block = value == "BLOCK"
        elif section == "BLOCKS" and block and code == "70":
            if value.isascii() and value.isdigit() and len(value) < 6 and int(value) & 12:
                block_refs += 1
        elif section == "ENTITIES" and code == "0":
            entities[value if value in DXF_ENTITIES else "other"] += 1
    if not sections.intersection({"HEADER", "TABLES", "ENTITIES", "BLOCKS"}):
        return {"status": "unreadable", "reason": "missing_dxf_sections"}
    shape_counts = dict(entities.most_common(6))
    return {"status": "parsed", "sample": truncated or not eof, "units": units, "layers": layers,
            "entity_count": sum(entities.values()), "entity_types": shape_counts, "external_blocks": block_refs}


def normalized(value):
    return "".join(char for char in value.casefold() if char.isalnum())


def specification(rows):
    populated = 0
    item_rows = 0
    quantity_rows = 0
    columns = {}
    for index, row in enumerate(rows):
        if not any(value.strip() for value in row.values()):
            continue
        populated += 1
        if index < 30 and not columns:
            candidate = {HEADER_FIELDS[key]: col for col, value in row.items()
                         if (key := normalized(value)) in HEADER_FIELDS}
            if len(candidate) >= 2 and candidate.keys() & {"name", "part"}:
                columns = candidate
            continue
        if columns and any(row.get(columns.get(key), "").strip() for key in ("name", "part")):
            item_rows += 1
            quantity = row.get(columns.get("quantity"), "").strip()
            if re.fullmatch(r"[0-9]{1,10}(?:[.,][0-9]{1,6})?", quantity):
                quantity_rows += 1
    return {"populated_rows": populated, "fields": sorted(columns),
            "item_rows": item_rows, "quantity_rows": quantity_rows}


def csv_spec(data, truncated, extension):
    text = decode_text(data)
    if "\x00" in text:
        return {"status": "unreadable", "reason": "binary_text"}
    lines = text.splitlines(keepends=True)
    if truncated:
        lines = lines[:-1]
    delimiters = ("\t",) if extension == ".tsv" else (";", "\t", ",")
    sampled = lines[:30]
    try:
        delimiter = csv.Sniffer().sniff("".join(sampled)[:8000], "".join(delimiters)).delimiter
    except csv.Error:
        delimiter = max(delimiters, key=lambda mark: sum(line.count(mark) for line in sampled))
    rows = (dict(enumerate(row[:128])) for row in islice(csv.reader(lines, delimiter=delimiter), 501))
    sample = list(rows)
    return {"status": "parsed", "sample": truncated or len(sample) > 500, **specification(sample[:500])}


def xml_member(archive, name):
    with archive.open(name) as stream:
        payload = stream.read(MAX_XML + 1)
    if len(payload) > MAX_XML:
        raise OverflowError
    xml = payload.decode("utf-8-sig")
    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)", xml, re.IGNORECASE):
        raise ValueError("unsupported XML declaration")
    return ET.fromstring(xml)


def cell_text(node):
    return "".join(value.text or "" for value in node.iter(XLS_NS + "t"))


def xlsx_rows(sheet, shared):
    for row in sheet.iter(XLS_NS + "row"):
        values = {}
        for col, cell in enumerate(islice(row.iterfind(XLS_NS + "c"), 128)):
            if cell.find(XLS_NS + "f") is not None:
                continue
            value = cell.findtext(XLS_NS + "v", default="")
            kind = cell.get("t")
            if kind == "s":
                index = int(value) if re.fullmatch(r"[0-9]{1,6}", value) else len(shared)
                value = shared[index] if index < len(shared) else ""
            elif kind == "inlineStr":
                value = cell_text(cell)
            elif kind in {"b", "e", "d"}:
                continue
            ref = re.match(r"[A-Z]{1,3}(?=[0-9]+\Z)", cell.get("r", ""))
            values[ref[0] if ref else col] = value
        yield values


def xlsx_spec(data):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        names = archive.namelist()
        if len(names) > 2048:
            raise OverflowError
        sheets = sorted((name for name in names if re.fullmatch(r"xl/worksheets/sheet[1-9][0-9]{0,5}\.xml", name)),
                        key=lambda name: int(name[19:-4]))
        if not sheets:
            return {"status": "limited", "reason": "no_standard_sheets"}
        shared = []
        if "xl/sharedStrings.xml" in names:
            shared = [cell_text(node) for node in xml_member(archive, "xl/sharedStrings.xml").iter(XLS_NS + "si")]
        stats = []
        truncated = False
        for name in sheets[:3]:
            try:
                rows = list(islice(xlsx_rows(xml_member(archive, name), shared), 501))
            except OverflowError:
                continue
            stats.append(specification(rows[:500]))
            truncated = truncated or len(rows) > 500
    if not stats:
        return {"status": "limited", "reason": "sheet_limit", "sheets": len(sheets)}
    return {"status": "parsed", "sample": truncated or len(stats) != len(sheets), "sheets": len(sheets),
            "sheets_read": len(stats), "fields": sorted({key for row in stats for key in row["fields"]}),
            **{key: sum(row[key] for row in stats) for key in ("populated_rows", "item_rows", "quantity_rows")}}


def docx(data):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        body = xml_member(archive, "word/document.xml")
    paragraphs = list(islice(body.iter(DOC_NS + "p"), 251))
    text = "\n".join("".join(node.text or "" for node in para.iter(DOC_NS + "t"))
                     for para in paragraphs[:250])
    return technical_text(text.encode(), len(paragraphs) > 250)


def pdf_worker(data):
    """Extract text-derived counts from at most two PDF pages in a separate process."""
    try:
        import pymupdf
        with pymupdf.open(stream=data, filetype="pdf") as document:
            if document.needs_pass:
                return {"status": "limited", "reason": "encrypted_pdf"}
            pages = document.page_count
            excerpts = [document[index].get_text()[:16000] for index in range(min(2, pages))]
    except ImportError:
        try:
            from pypdf import PdfReader
        except ImportError:
            return {"status": "limited", "reason": "pdf_reader_unavailable"}
        document = PdfReader(io.BytesIO(data))
        if document.is_encrypted:
            return {"status": "limited", "reason": "encrypted_pdf"}
        pages = len(document.pages)
        excerpts = [(document.pages[index].extract_text() or "")[:16000] for index in range(min(2, pages))]
    evidence = technical_text("\n".join(excerpts).encode(), pages > len(excerpts))
    return {**evidence, "pages": pages, "pages_examined": len(excerpts)}


def pdf(data):
    command = [sys.executable, "-I", "-B", str(Path(__file__).absolute()), "--pdf"]
    try:
        process = subprocess.run(command, input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 timeout=4, check=False)
    except subprocess.TimeoutExpired:
        return {"status": "limited", "reason": "pdf_timeout"}
    if process.returncode:
        return {"status": "unreadable", "reason": "pdf_error"}
    return json.loads(process.stdout)


def cad_header(data, extension):
    result = {"status": "inventory", "reason": "cad_geometry_unread"}
    if extension == ".dwg":
        version = re.match(rb"AC10[0-9]{2}", data)
        if version:
            result["version"] = version[0].decode("ascii")
    if extension in {".stp", ".step"} and data.lstrip().startswith(b"ISO-10303-21;"):
        result["format"] = "ISO-10303-21"
        schema = re.search(rb"FILE_SCHEMA\s*\(\s*\(\s*'([A-Z0-9_ ]{1,64})", data)
        if schema:
            for name in (b"CONFIG_CONTROL_DESIGN", b"AUTOMOTIVE_DESIGN", b"AP242"):
                if schema[1].startswith(name):
                    result["schema"] = name.decode("ascii")
                    break
    return result


def inspect(root, parts, initial, extension):
    path = root.joinpath(*parts)
    if extension in CAD - {".step", ".stp", ".dwg"}:
        return {"status": "inventory", "reason": "cad_geometry_unread"}
    if extension in {".doc", ".rtf", ".xls", ".xlsm"}:
        return {"status": "inventory", "reason": "format_unparsed"}
    limit = 4096 if extension in CAD else MAX_BYTES
    whole_file = extension in {".xlsx", ".pdf", ".docx"}
    if whole_file and initial.st_size > limit:
        return {"status": "limited", "reason": "file_limit"}
    try:
        with path.open("rb") as stream:
            opened = os.fstat(stream.fileno())
            current = in_project(root, parts)
            if current is None or not os.path.samestat(opened, current) or not os.path.samestat(opened, initial):
                return {"status": "unreadable", "reason": "file_changed"}
            data = stream.read(limit + 1)
        truncated = len(data) > limit
        data = data[:limit]
        if extension in CAD:
            return cad_header(data, extension)
        if extension == ".dxf":
            return dxf(data, truncated)
        if extension in {".csv", ".tsv"}:
            return csv_spec(data, truncated, extension)
        if whole_file and truncated:
            return {"status": "limited", "reason": "file_limit"}
        if extension == ".xlsx":
            return xlsx_spec(data)
        if extension == ".docx":
            return docx(data)
        if extension == ".pdf":
            return pdf(data)
        return technical_text(data, truncated)
    except OverflowError:
        return {"status": "limited", "reason": "parser_limit"}
    except (OSError, ValueError, RuntimeError, NotImplementedError, KeyError, ET.ParseError,
            zipfile.BadZipFile, zlib.error, csv.Error):
        return {"status": "unreadable", "reason": "parser_error"}


def compact(result, key, value, limit=MAX_CONTEXT):
    result[key].append(value)
    if len(json.dumps(result, ensure_ascii=False)) > limit:
        result[key].pop()
        return False
    return True


def describe(root, module):
    """Return JSON-ready inventory, sampled parsing evidence and inferred filename ties."""
    result = {"counts": {}, "sources": [], "relations": []}
    if not module.id.startswith(("product-", "section-")):
        return result
    root = Path(root).absolute()
    try:
        info = root.lstat()
        if not stat.S_ISDIR(info.st_mode) or link(info):
            return result
    except OSError:
        return result
    refs = module.refs - {module.entry}
    ordered = [module.entry, *sorted(value for value in refs if isinstance(value, str))[:MAX_REFS]]
    files = []
    seen = set()
    missing = 0
    counts = Counter()
    groups = defaultdict(list)
    scan_deadline = time.monotonic() + MAX_SCAN_SECONDS
    skipped = max(0, len(refs) - MAX_REFS)
    for index, value in enumerate(ordered):
        if time.monotonic() >= scan_deadline:
            skipped += len(ordered) - index
            break
        parts = path_parts(value)
        if not parts:
            continue
        path = "/".join(parts)
        extension = Path(parts[-1]).suffix.casefold()
        identity = os.path.normcase(path)
        if extension not in FORMATS or identity in seen:
            continue
        seen.add(identity)
        info = in_project(root, parts)
        if info is None:
            missing += 1
            continue
        counts[extension[1:]] += 1
        files.append((path, parts, extension, info))
        name = normalized(FILE_ROLE.sub("", Path(parts[-1]).stem))
        if name:
            groups[name].append((path, extension))

    result["counts"] = dict(sorted(counts.items()))
    result["unavailable"] = missing
    result["references_skipped"] = skipped
    result["omitted"] = len(files)
    result["parsed"] = 0
    for choices in groups.values():
        formats = {extension for _, extension in choices}
        if len(choices) != len(formats) or len(formats) < 2 or not formats.intersection(CAD | {".dxf"}):
            continue
        paths = [path for path, _ in sorted(choices, key=lambda item: (item[1] in CAD, item[1]))[:4]]
        if len(result["relations"]) >= 4:
            break
        compact(result, "relations", {"files": paths, "basis": "filename"}, 600)

    pdfs = 0
    # Sample one card first, then diversify across formats before taking repeat samples.
    per_format = Counter()
    priority = []
    for index, candidate in enumerate(files):
        extension = candidate[2]
        priority.append((-1 if candidate[0] == module.entry else per_format[extension],
                         extension in CAD, index, candidate))
        per_format[extension] += 1
    sample_deadline = time.monotonic() + MAX_SAMPLE_SECONDS
    for _, _, _, (path, parts, extension, info) in sorted(priority)[:MAX_READS]:
        if time.monotonic() >= sample_deadline:
            break
        if extension == ".pdf":
            pdfs += 1
            if pdfs > MAX_PDF:
                continue
        report = inspect(root, parts, info, extension)
        source = {"path": path, **report}
        if compact(result, "sources", source, MAX_CONTEXT - 8):
            result["omitted"] -= 1
            result["parsed"] += report["status"] == "parsed"
    return result


if __name__ == "__main__" and sys.argv[1:] == ["--pdf"]:
    try:
        raw = sys.stdin.buffer.read(MAX_BYTES + 1)
        evidence = pdf_worker(raw) if len(raw) <= MAX_BYTES else {"status": "limited", "reason": "file_limit"}
    except Exception:
        evidence = {"status": "unreadable", "reason": "pdf_error"}
    print(json.dumps(evidence))
