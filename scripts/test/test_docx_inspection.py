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

    def test_exact_cross_run_edit_preserves_unrelated_bytes(self):
        import base64
        body = ('<w:p><w:r><w:rPr><w:b/></w:rPr><w:t>First &amp; n</w:t></w:r>'
                '<w:r><w:rPr><w:i/></w:rPr><w:t>ame last</w:t></w:r></w:p>'
                '<w:p><w:r><w:t>Other</w:t></w:r></w:p>')
        data = package(body, extra=[('word/media/item.png', b'image placeholder')])
        args = dict(action='edit_copy', version=hashlib.sha256(data).hexdigest(), address='p:0',
                    expectedText='name', source='\u8424\u706b <test>')
        output = self.inspect(data, **args)
        self.assertTrue(output['ok'], output)
        edited = base64.b64decode(output['result']['content'], validate=True)
        self.assertEqual(output['result']['version'], hashlib.sha256(edited).hexdigest())
        result = self.inspect(edited)['result']['paragraphs']
        self.assertEqual([p['text'] for p in result], ['First & \u8424\u706b <test> last', 'Other'])
        with ZipFile(io.BytesIO(edited)) as after:
            xml = after.read('word/document.xml')
            self.assertIn(b'<w:rPr><w:b/></w:rPr>', xml)
            self.assertIn(b'<w:rPr><w:i/></w:rPr>', xml)
            self.assertIn(b'<w:p><w:r><w:t>Other</w:t></w:r></w:p>', xml)
            self.assertEqual(after.read('word/media/item.png'), b'image placeholder')

    def test_edit_rejects_ambiguous_text_stale_versions_fields_and_links(self):
        cases = [('<w:r><w:t>old old</w:t></w:r>', None),
                 ('<w:r><w:t>old</w:t></w:r>', '0' * 64),
                 ('<w:r><w:t>old</w:t><w:instrText>FIELD</w:instrText></w:r>', None),
                 ('<w:hyperlink><w:r><w:t>old</w:t></w:r></w:hyperlink>', None)]
        for body, version in cases:
            with self.subTest(body=body):
                data = package('<w:p>' + body + '</w:p>')
                self.assertFalse(self.inspect(data, action='edit_copy', address='p:0', expectedText='old', source='new',
                                              version=version or hashlib.sha256(data).hexdigest())['ok'])
