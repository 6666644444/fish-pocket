"""Bounded, read-only XLSX inspection. stdin: one JSON request followed by XLSX bytes."""
import datetime
from importlib.machinery import PathFinder
import io
import json
import math
import os
import posixpath
import re
import sys
import zipfile
from xml.parsers import expat

MAX_BYTES = 8 * 1024 * 1024
MAX_PART_BYTES = 8 * 1024 * 1024
MAX_UNPACKED_BYTES = 24 * 1024 * 1024
A1 = re.compile(r"[A-Z]{1,3}[1-9][0-9]{0,6}\Z")
REL_ID = "http://schemas.openxmlformats.org/officeDocument/2006/relationships id"
SHEET_NS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main "
ALLOWED_PART = re.compile(r"(?:\[Content_Types\]\.xml|_rels/\.rels|(?:docProps|xl)/[A-Za-z0-9_./-]+)\Z")


class BundledWorkbookImports:
    """Use only the two pure-Python wheels, away from the shared native interpreter."""

    @staticmethod
    def find_spec(fullname, path=None, target=None):
        if fullname in ("xlsx_edit", "xlsx_inspect"):
            return PathFinder.find_spec(fullname, [os.path.dirname(__file__)])
        if fullname not in ("openpyxl", "et_xmlfile"):
            return None
        package_root = os.path.join(os.path.dirname(os.path.dirname(sys._stdlib_dir)), "native-packages")
        spec = PathFinder.find_spec(fullname, [package_root])
        if spec is None:
            raise ImportError("The bundled workbook reader is not installed.")
        return spec


def inspect_package(data):
    from openpyxl.utils.cell import range_boundaries

    if len(data) > MAX_BYTES:
        raise ValueError("Workbook exceeds the local read limit (8 MiB compressed).")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        members = archive.infolist()
        if len(members) > 256 or sum(m.file_size for m in members) > MAX_UNPACKED_BYTES:
            raise ValueError("Workbook exceeds the package expansion limit.")
        seen = set()
        merged = {}
        nodes = 0
        merged_area = 0
        sheet_ids = set()
        worksheet_targets = set()
        for member in members:
            name = member.filename
            folded = name.lower()
            if (folded in seen or member.orig_filename != name or not ALLOWED_PART.fullmatch(name)
                    or any(part in ("", ".", "..") for part in name.split("/"))
                    or member.flag_bits & 1 or member.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    or member.file_size > MAX_PART_BYTES or member.file_size > max(64 * 1024, member.compress_size * 240)
                    or re.search(r"(?:^|/)(?:externallinks|embeddings|activex|macrosheets|querytables|connections\.xml|vbaproject[^/]*)(?:/|$)", folded)):
                raise ValueError("Unsupported or unsafe workbook package part.")
            seen.add(folded)
            if not folded.endswith((".xml", ".rels")):
                if not folded.startswith("xl/media/") or not folded.endswith((".png", ".jpg", ".jpeg", ".gif")):
                    raise ValueError("Unsupported workbook package part.")
                continue
            parser = expat.ParserCreate(namespace_separator=" ")
            depth = 0
            formula_depth = None
            formula_length = 0
            formulas = 0
            max_formula_length = 0

            def start_element(tag, attrs):
                nonlocal depth, nodes, merged_area, formula_depth, formula_length, formulas
                depth += 1
                nodes += 1
                if depth > 64 or nodes > 140_000 or len(attrs) > 48:
                    raise ValueError("Workbook XML exceeds the structure limit.")
                if tag == SHEET_NS + "sheet":
                    sheet_id = attrs.get(REL_ID)
                    if not sheet_id or sheet_id in sheet_ids or len(sheet_ids) >= 128 or not 1 <= len(attrs.get("name", "")) <= 31:
                        raise ValueError("Invalid or excessive worksheet metadata.")
                    sheet_ids.add(sheet_id)
                if tag == SHEET_NS + "f":
                    if formula_depth is not None:
                        raise ValueError("Invalid nested workbook formula.")
                    formula_depth, formula_length = depth, 0
                    formulas += 1
                if tag == SHEET_NS + "mergeCell":
                    ref = attrs.get("ref", "").split(":")
                    if len(ref) != 2 or not all(A1.fullmatch(cell) for cell in ref):
                        raise ValueError("Invalid merged workbook range.")
                    x1, y1, x2, y2 = range_boundaries(":".join(ref))
                    merged_area += (x2 - x1 + 1) * (y2 - y1 + 1)
                    if not (x1 <= x2 <= 16384 and y1 <= y2 <= 1048576 and merged_area <= 32_000):
                        raise ValueError("Workbook exceeds the merged range limit.")
                    merged.setdefault(name, []).append((x1, y1, x2, y2))
                if folded.endswith(".rels") and (tag.endswith(" Relationship") or tag == "Relationship"):
                    target = attrs.get("Target", "")
                    if attrs.get("TargetMode", "Internal") != "Internal" or not re.fullmatch(r"/?[A-Za-z0-9_./-]+", target):
                        raise ValueError("External workbook relationships are not supported.")
                    if any(part in ("", ".") for part in target.lstrip("/").split("/")):
                        raise ValueError("Unsupported workbook relationship target.")
                    base = posixpath.dirname(posixpath.dirname(name))
                    rooted_candidate = posixpath.normpath(posixpath.join("/", base, target)).lstrip("/")
                    resolved = posixpath.normpath(posixpath.join(base, target)).lstrip("/")
                    image = (name.startswith("xl/drawings/_rels/") and resolved.startswith("xl/media/")
                             and attrs.get("Type", "").endswith("/image"))
                    if resolved != rooted_candidate or resolved.startswith("../") or not (resolved.endswith(".xml") or image):
                        raise ValueError("Unsupported workbook relationship target.")
                    if attrs.get("Type", "").lower().endswith("/chartsheet") or resolved.startswith("xl/chartsheets/"):
                        raise ValueError("Chart-only sheets are not supported.")
                    if name == "xl/_rels/workbook.xml.rels":
                        if resolved in worksheet_targets:
                            raise ValueError("Repeated workbook relationship target.")
                        worksheet_targets.add(resolved)
                if name == "[Content_Types].xml" and tag.endswith((" Override", " Default")):
                    content_type = attrs.get("ContentType", "").lower()
                    if any(marker in content_type for marker in ("macroenabled", "vbaproject", "oleobject", "activex", "chartsheet")):
                        raise ValueError("Active workbook parts and chart-only sheets are not supported.")
                    part = attrs.get("PartName", "")
                    if part and not part.endswith(".xml"):
                        raise ValueError("Unsupported workbook content type override.")

            def end_element(_tag):
                nonlocal depth, formula_depth, max_formula_length
                if depth == formula_depth:
                    formula_depth = None
                    max_formula_length = max(max_formula_length, formula_length)
                depth -= 1

            def text(value):
                nonlocal formula_length
                if formula_depth is not None:
                    formula_length += len(value)
                    if formula_length > 8192:
                        raise ValueError("Workbook formula exceeds the length limit.")

            def reject_dtd(*_):
                raise ValueError("XML document type declarations are not supported.")

            parser.StartElementHandler = start_element
            parser.EndElementHandler = end_element
            parser.CharacterDataHandler = text
            parser.StartDoctypeDeclHandler = reject_dtd
            with archive.open(member) as part:
                remaining = member.file_size
                while True:
                    chunk = part.read(64 * 1024)
                    remaining -= len(chunk)
                    if remaining < 0:
                        raise ValueError("Workbook part exceeded its declared size.")
                    parser.Parse(chunk, not chunk)
                    if not chunk:
                        break
                if remaining:
                    raise ValueError("Workbook part did not match its declared size.")
            if formulas * max_formula_length > 8 * 1024 * 1024:
                raise ValueError("Workbook exceeds the formula expansion limit.")
        if not {"[Content_Types].xml", "_rels/.rels", "xl/workbook.xml"}.issubset(archive.namelist()):
            raise ValueError("Expected a standard XLSX workbook package.")
    return merged


def bounded_value(value):
    if isinstance(value, (datetime.datetime, datetime.date, datetime.time, datetime.timedelta)):
        value = value.isoformat() if hasattr(value, "isoformat") else str(value)
    elif not isinstance(value, (str, int, float, bool, type(None))):
        value = getattr(value, "text", None)
    if isinstance(value, float) and not math.isfinite(value):
        raise ValueError("Cell contains a non-finite numeric value.")
    clipped = isinstance(value, str) and len(value) > 512
    return (value[:512] if clipped else value), clipped


def attach_formula_cache(data, sheet, coordinates, cells):
    # data_only reads serialized cache values from the same snapshot. It does
    # not evaluate or follow a formula, and is skipped for literal-only ranges.
    from openpyxl import load_workbook

    x1, y1, x2, y2 = coordinates
    book = load_workbook(io.BytesIO(data), read_only=True, keep_links=False, data_only=True)
    try:
        rows = book[sheet].iter_rows(min_row=y1, max_row=y2, min_col=x1, max_col=x2)
        try:
            for y in range(y2 - y1 + 1):
                row = next(rows, ())
                for x in range(x2 - x1 + 1):
                    entry = cells[y * (x2 - x1 + 1) + x]
                    if entry["type"] != "f":
                        continue
                    cell = row[x] if x < len(row) else None
                    stored = cell.value if cell is not None else None
                    if stored is None:
                        entry["cachedResult"] = {"state": "missing"}
                    else:
                        value, truncated = bounded_value(stored)
                        entry["cachedResult"] = {"state": "stored_unverified", "type": cell.data_type,
                                                 "value": value, "truncated": truncated}
        finally:
            rows.close()
    finally:
        book.close()


def inspect(data, request):
    # Resolve the sheet and window before doing workbook-dependent work.
    from openpyxl import load_workbook
    from openpyxl.utils.cell import get_column_letter, range_boundaries

    address = request.get("address")
    sheet = request.get("sheet")
    if address is not None:
        pieces = address.split(":") if isinstance(address, str) else []
        if not 1 <= len(pieces) <= 2 or not all(A1.fullmatch(piece) for piece in pieces):
            raise ValueError("Use an exact A1 cell or rectangular A1:A1 range.")
        x1, y1, x2, y2 = range_boundaries(address)
        if not (x1 <= x2 <= 16384 and y1 <= y2 <= 1048576 and (x2-x1+1)*(y2-y1+1) <= 32):
            raise ValueError("Range must contain at most 32 cells within Excel limits.")
        if not isinstance(sheet, str) or not sheet or len(sheet) > 31:
            raise ValueError("A cell range requires an exact worksheet name.")
    elif sheet is not None:
        raise ValueError("A worksheet name requires a cell range.")
    merged = inspect_package(data)
    book = load_workbook(io.BytesIO(data), read_only=True, keep_links=False, data_only=False)
    try:
        if address is None:
            return {"sheets": [{"name": s.title, "state": s.sheet_state, "maxRow": s.max_row,
                                "maxColumn": s.max_column} for s in book.worksheets]}
        matches = [s for s in book.worksheets if s.title == sheet]
        if not matches:
            raise ValueError("Worksheet not found.")
        worksheet = matches[0]
        # openpyxl 3.1.5 uses this archive part path for read-only sheets.
        ranges = merged.get(worksheet._worksheet_path, ())
        rows = worksheet.iter_rows(min_row=y1, max_row=y2, min_col=x1, max_col=x2)
        cells = []
        for y in range(y1, y2 + 1):
            row = next(rows, ())
            for x in range(x1, x2 + 1):
                cell = row[x - x1] if x - x1 < len(row) else None
                covered = any(a <= x <= c and b <= y <= d and (x, y) != (a, b) for a, b, c, d in ranges)
                value = cell.value if cell is not None and not covered else None
                kind = "merged" if covered else "blank" if value is None else cell.data_type
                value, truncated = bounded_value(value)
                fmt = getattr(cell, "number_format", None) if not covered else None
                cells.append(dict(address=f"{get_column_letter(x)}{y}", type=kind, value=value,
                                  truncated=truncated, numberFormat=fmt[:120] if fmt else None))
        rows.close()
        if any(cell["type"] == "f" for cell in cells):
            attach_formula_cache(data, sheet, (x1, y1, x2, y2), cells)
        return {"sheet": sheet, "cells": cells, "recalculated": False}
    finally:
        book.close()


def main():
    if "_dsh" in sys.builtin_module_names:
        sys.meta_path.insert(0, BundledWorkbookImports())
    try:
        request = json.loads(sys.stdin.buffer.readline(8193))
        if not isinstance(request, dict):
            raise ValueError("Invalid workbook request.")
        data = sys.stdin.buffer.read(MAX_BYTES + 1)
        if request.get("action") == "edit_literal":
            import base64
            import hashlib
            from xlsx_edit import rewrite_literal

            expected = request.get("version")
            if expected != hashlib.sha256(data).hexdigest():
                raise ValueError("Workbook version changed; inspect it again before editing.")
            edited = rewrite_literal(data, request)
            result = {"ok": True, "result": {"content": base64.b64encode(edited).decode("ascii"),
                                                "version": hashlib.sha256(edited).hexdigest(), "recalculated": False}}
        else:
            result = {"ok": True, "result": inspect(data, request)}
    except ValueError as error:
        result = {"ok": False, "error": str(error)[:240]}
    except Exception:
        result = {"ok": False, "error": "Workbook could not be opened by the local XLSX reader."}
    print(json.dumps(result, ensure_ascii=True, allow_nan=False))


if __name__ == "__main__":
    main()
