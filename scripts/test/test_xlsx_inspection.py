import base64
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import os
import re
import shutil
import unittest
from datetime import date
from zipfile import ZIP_DEFLATED, ZipFile

try:
    import openpyxl
    import et_xmlfile
    from openpyxl import load_workbook, Workbook, __version__ as OPENPYXL_VERSION
    from openpyxl.chart import BarChart
except ImportError:
    OPENPYXL_VERSION = None

SCRIPT = Path(__file__).resolve().parents[2] / 'engine/plugins/ios-documents/xlsx_inspect.py'


@unittest.skipUnless(OPENPYXL_VERSION == '3.1.5', 'requires the bundled openpyxl==3.1.5 contract')
class WorkbookInspection(unittest.TestCase):
    def setUp(self):
        book = Workbook()
        sheet = book.active
        sheet.title = '\u9884\u7b97'
        sheet.append(['\u4e2d\u6587', True, 1.25, date(2026, 12, 7), '=SUM(C1:C2)', 'a' * 520])
        sheet['C1'].number_format = '0.00'
        sheet.merge_cells('A3:B3')
        sheet['A3'] = 'merged anchor'
        book.create_sheet('hidden').sheet_state = 'hidden'
        out = io.BytesIO()
        book.save(out)
        self.book = out.getvalue()
        self.title = sheet.title

    def run_reader(self, book, **kwargs):
        result = subprocess.run([sys.executable, '-B', str(SCRIPT)],
                                input=json.dumps(kwargs).encode() + b'\n' + book,
                                capture_output=True, check=True, timeout=8)
        return json.loads(result.stdout)

    def patch_book(self, modify=None, extra=()):
        out = io.BytesIO()
        with ZipFile(io.BytesIO(self.book)) as before, ZipFile(out, 'w', ZIP_DEFLATED) as after:
            for part in before.namelist():
                original = before.read(part)
                after.writestr(part, modify(part, original) if modify else original)
            for part, payload in extra:
                after.writestr(part, payload)
        return out.getvalue()

    def test_unicode_formats_formula_and_blank_cells(self):
        sheets = self.run_reader(self.book)['result']['sheets']
        self.assertEqual([(s['name'], s['state']) for s in sheets], [(self.title, 'visible'), ('hidden', 'hidden')])
        result = self.run_reader(self.book, sheet=self.title, address='A1:F1')['result']
        self.assertFalse(result['recalculated'])
        cells = result['cells']
        self.assertEqual([c['type'] for c in cells], ['s', 'b', 'n', 'd', 'f', 's'])
        self.assertEqual([c['value'] for c in cells[:5]], ['\u4e2d\u6587', True, 1.25, '2026-12-07T00:00:00', '=SUM(C1:C2)'])
        self.assertEqual(cells[2]['numberFormat'], '0.00')
        self.assertTrue(cells[-1]['truncated'])
        self.assertEqual(len(cells[-1]['value']), 512)
        result = self.run_reader(self.book, sheet=self.title, address='A3:B4')['result']
        self.assertEqual([(c['address'], c['type'], c['value']) for c in result['cells']],
                         [('A3', 's', 'merged anchor'), ('B3', 'merged', None), ('A4', 'blank', None), ('B4', 'blank', None)])

    def test_range_and_exact_sheet_contract(self):
        for sheet, address in ((self.title, 'A1:A33'), (self.title, 'XFE1'), (self.title, 'B1:A1'),
                               (self.title, 'A1048577'), ('Hidden', 'A1'), (None, 'A1'), (self.title, None)):
            with self.subTest(sheet=sheet, address=address):
                self.assertFalse(self.run_reader(self.book, sheet=sheet, address=address)['ok'])
        self.assertTrue(self.run_reader(self.book, sheet=self.title, address='XFD1048576')['ok'])

    def test_rejects_unsafe_or_oversized_packages(self):
        cases = [
            (b'not a zip', 'could not be opened'),
            (self.patch_book(extra=[('xl/../evil.xml', b'<x />')]), 'unsafe'),
            (self.patch_book(extra=[('xl/WORKBOOK.xml', b'<x />')]), 'unsafe'),
            (self.patch_book(extra=[('xl/vbaProject.bin', b'placeholder')]), 'unsafe'),
            (self.patch_book(extra=[('xl/extra.xml', b'<x>' + b'a' * 1024 * 1024 + b'</x>')]), 'unsafe'),
            (self.patch_book(lambda part, data: data.replace(b'SUM(C1:C2)', b'1+' * 4097 + b'0') if 'sheet1.xml' in part else data), 'formula exceeds'),
            (self.patch_book(extra=[('xl/extra.xml', b'<x>' * 65 + b'</x>' * 65)]), 'structure limit'),
            (self.patch_book(extra=[('xl/extra.xml', b'<!DOCTYPE x [<!ENTITY x "value">]><x>&x;</x>')]), 'document type'),
            (self.patch_book(lambda part, data: data.replace(b'A3:B3', b'A3:XFD1048576') if 'sheet1.xml' in part else data), 'merged range limit'),
            (self.patch_book(lambda part, data: data.replace(b'Target="xl/workbook.xml"', b'TargetMode="External" Target="xl/workbook.xml"') if part == '_rels/.rels' else data), 'External'),
        ]
        for book, error in cases:
            with self.subTest(error=error):
                result = self.run_reader(book)
                self.assertFalse(result['ok'])
                self.assertIn(error, result['error'])

    def test_rejects_chart_only_sheet_without_loading_drawing(self):
        book = Workbook()
        book.create_chartsheet().add_chart(BarChart())
        out = io.BytesIO()
        book.save(out)
        result = self.run_reader(out.getvalue())
        self.assertFalse(result['ok'])
        self.assertIn('chart-only', result['error'].lower())

    def test_fixed_bundled_imports_work_with_site_and_environment_disabled(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            packages = root / 'python/native-packages'
            packages.mkdir(parents=True)
            for module in (openpyxl, et_xmlfile):
                shutil.copytree(Path(module.__file__).parent, packages / module.__name__)
            code = """
import runpy, sys
sys.builtin_module_names += ('_dsh',)
sys._stdlib_dir = sys.argv[2]
runpy.run_path(sys.argv[1], run_name='__main__')
"""
            command = [sys.executable, '-BIS', '-c', code, str(SCRIPT), str(root / 'python/lib/python3.15')]
            process = subprocess.run(command, input=b'{}\n' + self.book, cwd=root, capture_output=True,
                                     env={**os.environ, 'PYTHONPATH': str(root)}, check=True, timeout=8)
            self.assertEqual(json.loads(process.stdout)['result']['sheets'][0]['name'], self.title)


    def test_versioned_literal_edit_preserves_other_parts_and_external_readback(self):
        version = hashlib.sha256(self.book).hexdigest()
        for address, value in [('A1', '  =1+1 & <x>\r\n'), ('B1', False), ('C1', 42.5)]:
            with self.subTest(address=address):
                reply = self.run_reader(self.book, action='edit_literal', version=version,
                                        sheet=self.title, address=address, value=value)['result']
                copy = base64.b64decode(reply['content'], validate=True)
                self.assertEqual(reply['version'], hashlib.sha256(copy).hexdigest())
                self.assertFalse(reply['recalculated'])
                with ZipFile(io.BytesIO(self.book)) as before, ZipFile(io.BytesIO(copy)) as after:
                    self.assertEqual(before.namelist(), after.namelist())
                    for part in before.namelist():
                        if part != 'xl/worksheets/sheet1.xml':
                            self.assertEqual(before.read(part), after.read(part), part)
                    self.assertIn(b'<f>SUM(C1:C2)</f>', after.read('xl/worksheets/sheet1.xml'))
                book = load_workbook(io.BytesIO(copy))
                self.assertEqual(book[self.title][address].value, value)
                self.assertNotEqual(book[self.title][address].data_type, 'f')
                self.assertEqual(book[self.title]['C1'].number_format, '0.00')
                self.assertEqual(book['hidden'].sheet_state, 'hidden')
                book.close()

    def test_literal_edit_refuses_stale_formula_merged_and_missing_targets(self):
        version = hashlib.sha256(self.book).hexdigest()
        for address, expected, message in [('A1', '0' * 64, 'version changed'), ('E1', version, 'Formula'),
                                            ('A3', version, 'Merged'), ('B3', version, 'Merged'),
                                            ('A100', version, 'already exist'), ('A1:A2', version, 'single A1')]:
            with self.subTest(address=address):
                reply = self.run_reader(self.book, action='edit_literal', version=expected,
                                        sheet=self.title, address=address, value='new')
                self.assertFalse(reply['ok'])
                self.assertIn(message, reply['error'])
        reply = self.run_reader(self.book, action='edit_literal', version=version,
                                sheet=self.title, address='D1', value=123)
        self.assertFalse(reply['ok'])
        self.assertIn('existing style', reply['error'])


    def test_edit_shared_text_keeps_other_references_and_rich_text(self):
        ns = b'http://schemas.openxmlformats.org/spreadsheetml/2006/main'
        table = (b'<?xml version="1.0" encoding="UTF-8"?><x:sst xmlns:x="' + ns +
                 b'" uniqueCount="2" count=\'3\'><x:si><x:t>Common</x:t></x:si>'
                 b'<x:si><x:r><x:rPr><x:b/></x:rPr><x:t>Rich</x:t></x:r>'
                 b'<x:r><x:t>Text</x:t></x:r></x:si></x:sst>')
        def modify(part, data):
            if part == 'xl/worksheets/sheet1.xml':
                start = data.index(b'<c r="A1"')
                stop = data.index(b'</c>', start) + 4
                return data[:start] + b'<c r="A1" t="s"><v>0</v></c>' + data[stop:]
            if part == 'xl/worksheets/sheet2.xml':
                return data.replace(b'<sheetData></sheetData>',
                                    b'<sheetData><row r="1"><c r="A1" t="s"><v>0</v></c>'
                                    b'<c r="B1" t="s"><v>1</v></c></row></sheetData>')
            if part == '[Content_Types].xml':
                return data.replace(b'</Types>', b'<Override PartName="/xl/sharedStrings.xml" '
                                    b'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>')
            if part == 'xl/_rels/workbook.xml.rels':
                return data.replace(b'</Relationships>', b'<Relationship Id="rId99" Target="sharedStrings.xml" '
                                    b'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings"/></Relationships>')
            return data
        source = self.patch_book(modify, [('xl/sharedStrings.xml', table)])
        version = hashlib.sha256(source).hexdigest()
        reply = self.run_reader(source, action='edit_literal', version=version, sheet=self.title, address='A1', value='new')
        self.assertTrue(reply['ok'], reply)
        result = base64.b64decode(reply['result']['content'], validate=True)
        book = load_workbook(io.BytesIO(result), rich_text=True)
        self.assertEqual(book[self.title]['A1'].value, 'new')
        self.assertEqual(book['hidden']['A1'].value, 'Common')
        self.assertEqual(str(book['hidden']['B1'].value), 'RichText')
        self.assertTrue(book['hidden']['B1'].value[0].font.b)
        book.close()
        with ZipFile(io.BytesIO(source)) as before, ZipFile(io.BytesIO(result)) as after:
            self.assertEqual(after.read('xl/sharedStrings.xml'), table.replace(b" count='3'", b''))
            self.assertEqual(after.read('xl/worksheets/sheet2.xml'), before.read('xl/worksheets/sheet2.xml'))
        rich = self.run_reader(source, action='edit_literal', version=version, sheet='hidden', address='B1', value='new')
        self.assertFalse(rich['ok'])
        self.assertIn('Rich text', rich['error'])

    def test_formula_caches_are_stored_snapshot_values_not_recalculated(self):
        def modify(part, data):
            if part != 'xl/worksheets/sheet1.xml':
                return data
            data, count = re.subn(br'(<f>SUM\(C1:C2\)</f>)(?:<v\s*/>|<v></v>)', br'\g<1><v>99</v>', data)
            self.assertEqual(count, 1)
            return data.replace(b'</sheetData>', b'<row r="4">'
                                b'<c r="A4" t="b"><f>FALSE()</f><v>0</v></c>'
                                b'<c r="B4" t="e"><f>1/0</f><v>#DIV/0!</v></c>'
                                b'<c r="C4" t="str"><f>"text"</f><v>' + b'x' * 550 +
                                b'</v></c><c r="D4"><f>1+1</f><v/></c>'
                                b'</row></sheetData>')
        book = self.patch_book(modify)
        result = self.run_reader(book, sheet=self.title, address='E1')['result']
        self.assertFalse(result['recalculated'])
        self.assertEqual(result['cells'][0]['value'], '=SUM(C1:C2)')
        self.assertEqual(result['cells'][0]['cachedResult'],
                         dict(state='stored_unverified', type='n', value=99, truncated=False))
        cells = self.run_reader(book, sheet=self.title, address='A4:D4')['result']['cells']
        self.assertIs(cells[0]['cachedResult']['value'], False)
        self.assertEqual(cells[1]['cachedResult']['type'], 'e')
        self.assertEqual(cells[1]['cachedResult']['value'], '#DIV/0!')
        self.assertEqual(cells[2]['cachedResult']['value'], 'x' * 512)
        self.assertTrue(cells[2]['cachedResult']['truncated'])
        self.assertEqual(cells[3]['cachedResult'], dict(state='missing'))
