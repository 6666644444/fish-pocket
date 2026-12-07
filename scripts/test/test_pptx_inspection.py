import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from zipfile import ZipFile

SCRIPT = Path(__file__).resolve().parents[2] / 'engine/plugins/ios-documents/pptx_inspect.py'
P = 'http://schemas.openxmlformats.org/presentationml/2006/main'
A = 'http://schemas.openxmlformats.org/drawingml/2006/main'
R = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
BASE = 'application/vnd.openxmlformats-officedocument.presentationml.'


def build(first='first', target='slides/slide2.xml', external=False, duplicate=False):
    parts = {
        '[Content_Types].xml': ('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                                f'<Override PartName="/ppt/presentation.xml" ContentType="{BASE}presentation.main+xml"/>'
                                + ''.join(f'<Override PartName="/ppt/slides/slide{i}.xml" ContentType="{BASE}slide+xml"/>' for i in (1, 2)) + '</Types>'),
        'ppt/presentation.xml': (f'<p:presentation xmlns:p="{P}" xmlns:r="{R}"><p:sldIdLst>'
                                 '<p:sldId id="257" r:id="r2"/><p:sldId id="256" r:id="r1"/>'
                                 '</p:sldIdLst></p:presentation>'),
        'ppt/_rels/presentation.xml.rels': ('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                                          f'<Relationship Id="r2" Type="{R}/slide" Target="{target}" TargetMode="{"External" if external else "Internal"}"/>'
                                          f'<Relationship Id="r1" Type="{R}/slide" Target="slides/slide{2 if duplicate else 1}.xml"/>'
                                          '</Relationships>'),
    }
    for i, text in ((1, 'second'), (2, first)):
        parts[f'ppt/slides/slide{i}.xml'] = (f'<p:sld xmlns:p="{P}" xmlns:a="{A}" show="{int(i==1)}"><p:cSld><p:spTree>'
                                           f'<p:sp><p:txBody><a:p><a:r><a:t>{text}</a:t></a:r></a:p></p:txBody></p:sp>'
                                           '<p:graphicFrame><a:graphic><a:graphicData><a:tbl><a:tr><a:tc><a:txBody>'
                                           '<a:p><a:r><a:t>table</a:t></a:r></a:p></a:txBody></a:tc></a:tr></a:tbl>'
                                           '</a:graphicData></a:graphic></p:graphicFrame></p:spTree></p:cSld></p:sld>')
    out = io.BytesIO()
    with ZipFile(out, 'w') as zip:
        for name, value in parts.items():
            zip.writestr(name, value)
    return out.getvalue()


class PowerPointInspection(unittest.TestCase):
    def inspect(self, data, **request):
        return json.loads(subprocess.run([sys.executable, '-BIS', str(SCRIPT)], input=json.dumps(request).encode()+b'\n'+data,
                                        capture_output=True, check=True, timeout=8).stdout)

    def test_reads_relationship_order_hidden_marker_and_table(self):
        data = build(first='\u4e2d\u6587')
        page = self.inspect(data, limit=1)['result']
        self.assertEqual(page['nextOffset'], 1)
        self.assertEqual(page['slides'], [dict(address='slide:0', hidden=True, text='\u4e2d\u6587\ntable', tableParagraphs=1, nextSourceOffset=None)])
        second = self.inspect(data, address='slide:1')['result']['slides'][0]
        self.assertEqual(second['text'], 'second\ntable')
        self.assertFalse(second['hidden'])

    def test_paging_and_text_continuation(self):
        data = build(first='\U0001f41f'*1030)
        part = self.inspect(data, address='slide:0')['result']['slides'][0]
        tail = self.inspect(data, address='slide:0', sourceOffset=part['nextSourceOffset'])['result']['slides'][0]
        self.assertEqual(part['text']+tail['text'], '\U0001f41f'*1030+'\ntable')
        self.assertFalse(self.inspect(data, address='slide:2')['ok'])
        self.assertFalse(self.inspect(data, sourceOffset=20)['ok'])

    def test_refuses_external_traversal_and_duplicate_targets(self):
        for data in (build(external=True), build(target='../slides/slide2.xml'), build(duplicate=True), b'invalid'):
            self.assertFalse(self.inspect(data)['ok'])
