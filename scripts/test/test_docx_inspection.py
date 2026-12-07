import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from zipfile import ZipFile

SCRIPT = Path(__file__).resolve().parents[2] / 'engine/plugins/ios-documents/docx_inspect.py'
WORD = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
CT = ('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
      '</Types>')


def package(body, manifest=CT, extra=(), declaration=''):
    document = f'{declaration}<w:document xmlns:w="{WORD}"><w:body>{body}</w:body></w:document>'
    output = io.BytesIO()
    with ZipFile(output, 'w') as archive:
        archive.writestr('[Content_Types].xml', manifest)
        archive.writestr('word/document.xml', document)
        for name, data in extra:
            archive.writestr(name, data)
    return output.getvalue()


class WordInspection(unittest.TestCase):
    def inspect(self, data, **params):
        return json.loads(subprocess.run([sys.executable, '-BIS', str(SCRIPT)],
                                        input=json.dumps(params).encode() + b'\n' + data,
                                        capture_output=True, check=True, timeout=8).stdout)

    def test_body_order_styles_table_and_inert_field_or_link(self):
        body = ('<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>\u4e2d\u6587</w:t><w:tab/></w:r>'
                '<w:hyperlink><w:r><w:t>link label</w:t></w:r></w:hyperlink><w:r><w:br/><w:instrText>SECRET</w:instrText></w:r>'
                '<w:del><w:r><w:t>deleted</w:t></w:r></w:del></w:p>'
                '<w:tbl><w:tr><w:tc><w:p><w:r><w:t>table cell</w:t></w:r></w:p></w:tc></w:tr></w:tbl>')
        data = package(body, extra=[('word/_rels/document.xml.rels', b'not parsed or followed')])
        result = self.inspect(data, limit=1)['result']
        self.assertEqual(result['version'], hashlib.sha256(data).hexdigest())
        self.assertEqual(result['total'], 2)
        self.assertEqual(result['nextOffset'], 1)
        self.assertEqual(result['paragraphs'], [dict(address='p:0', text='\u4e2d\u6587\tlink label\n', nextSourceOffset=None,
                                                    style='Heading1', inTable=False, hasLinks=True)])
        self.assertTrue(self.inspect(data, address='p:1')['result']['paragraphs'][0]['inTable'])

    def test_exact_text_continuation_and_invalid_address(self):
        text = '\U0001f41f' * 1026
        data = package(f'<w:p><w:r><w:t>{text}</w:t></w:r></w:p>')
        first = self.inspect(data, address='p:0')['result']['paragraphs'][0]
        self.assertEqual(first['nextSourceOffset'], 1024)
        second = self.inspect(data, address='p:0', sourceOffset=1024)['result']['paragraphs'][0]
        self.assertEqual(first['text'] + second['text'], text)
        self.assertFalse(self.inspect(data, address='p:1')['ok'])
        self.assertFalse(self.inspect(data, sourceOffset=1)['ok'])

    def test_rejects_macro_content_unsafe_zip_members_and_dtd(self):
        cases = [package('', CT.replace('document.main+xml', 'document.macroEnabled.main+xml')),
                 package('', extra=[('../outside.xml', b'ignored')]),
                 package('', extra=[('WORD/DOCUMENT.XML', b'duplicate')]),
                 package('', declaration='<!DOCTYPE word [<!ENTITY secret "not expanded">]>'),
                 package('<w:sdt>' * 65 + '</w:sdt>' * 65), b'not a zip']
        for data in cases:
            with self.subTest(size=len(data)):
                self.assertFalse(self.inspect(data)['ok'])
