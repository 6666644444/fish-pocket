"""Read bounded text from slides in presentation order without resolving external resources."""
import hashlib
import io
import json
import re
import sys
import zipfile
from pathlib import Path
from runpy import run_path
from xml.parsers import expat

# Fixed sibling within the signed bundle. Isolated Python does not use PYTHONPATH.
_COMMON = run_path(str(Path(__file__).with_name('docx_inspect.py')))
parse = _COMMON['parse']
validate_parts = _COMMON['validate_parts']
MAX_BYTES = _COMMON['MAX_BYTES']
TYPES = _COMMON['TYPES']
P = 'http://schemas.openxmlformats.org/presentationml/2006/main '
A = 'http://schemas.openxmlformats.org/drawingml/2006/main '
R = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
PACKAGE_R = 'http://schemas.openxmlformats.org/package/2006/relationships '
MAIN_TYPE = 'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml'
SLIDE_TYPE = 'application/vnd.openxmlformats-officedocument.presentationml.slide+xml'


def scan_slide(archive, name, offset):
    path, chunks = [], []
    length = 0
    root = False
    hidden = False
    table_paragraphs = 0

    def append(value):
        nonlocal length
        start = max(0, offset - length)
        stop = max(0, offset + 1024 - length)
        if start < min(len(value), stop):
            chunks.append(value[start:stop])
        length += len(value)

    def begin(tag, attrs, _):
        nonlocal root, hidden, table_paragraphs
        path.append(tag)
        if len(path) == 1:
            root = tag == P + 'sld'
            hidden = attrs.get('show') in ('0', 'false')
        if P + 'spTree' in path and tag == A + 'p' and path[-2] in (P + 'txBody', A + 'txBody'):
            if length:
                append('\n')
            if A + 'tc' in path:
                table_paragraphs += 1
        if path[-2:] == [A + 'p', A + 'br'] and P + 'spTree' in path:
            append('\n')

    def text(value):
        if path[-3:] in ([A + 'p', A + 'r', A + 't'], [A + 'p', A + 'fld', A + 't']) and P + 'spTree' in path:
            if path[-4:-3] in ([P + 'txBody'], [A + 'txBody']):
                append(value)

    parse(archive, name, begin, lambda *_: path.pop(), text)
    if not root:
        raise ValueError('Invalid PowerPoint slide part.')
    return dict(text=''.join(chunks), hidden=hidden, tableParagraphs=table_paragraphs,
                nextSourceOffset=offset + 1024 if length > offset + 1024 else None)


def inspect(data, request):
    if len(data) > MAX_BYTES:
        raise ValueError('PowerPoint file exceeds the local size limit.')
    offset, limit = request.get('offset', 0), request.get('limit', 4)
    address = request.get('address')
    text_offset = request.get('sourceOffset', 0)
    if address is not None:
        if not isinstance(address, str) or not re.fullmatch(r'slide:[0-9]{1,4}', address):
            raise ValueError('Use an exact PowerPoint address such as slide:0.')
        offset, limit = int(address[6:]), 1
    if type(offset) is not int or not 0 <= offset <= 9999 or type(limit) is not int or not 1 <= limit <= 8:
        raise ValueError('Use a valid slide page offset and a limit from 1 to 8.')
    if type(text_offset) is not int or not 0 <= text_offset <= _COMMON['MAX_PART'] or (address is None and text_offset):
        raise ValueError('Text continuation requires an exact slide address.')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        validate_parts(archive)
        mains, slide_parts = [], set()
        ids, relation_ids, slide_ids, targets = [], set(), set(), {}

        def content_type(tag, attrs, _):
            kind = attrs.get('ContentType', '')
            if any(marker in kind.lower() for marker in ('macroenabled', 'vbaproject', 'oleobject', 'activex')):
                raise ValueError('Active presentation content is not supported.')
            if tag == TYPES + 'Override' and kind == MAIN_TYPE:
                mains.append(attrs.get('PartName'))
            elif tag == TYPES + 'Override' and kind == SLIDE_TYPE:
                name = attrs.get('PartName', '')
                if not re.fullmatch(r'/ppt/slides/[A-Za-z0-9_.-]+\.xml', name) or name in slide_parts:
                    raise ValueError('Invalid or duplicate PowerPoint slide part.')
                slide_parts.add(name)

        parse(archive, '[Content_Types].xml', content_type)
        if mains != ['/ppt/presentation.xml']:
            raise ValueError('Expected a standard PPTX main document.')
        path = []
        def presentation(tag, attrs, _):
            path.append(tag)
            if path == [P+'presentation', P+'sldIdLst', P+'sldId']:
                rid, sid = attrs.get(R + ' id'), attrs.get('id')
                if not rid or not sid or rid in relation_ids or sid in slide_ids or len(ids) >= 256:
                    raise ValueError('Invalid or excessive PowerPoint slide IDs.')
                ids.append(rid)
                relation_ids.add(rid)
                slide_ids.add(sid)

        def relationship(tag, attrs, _):
            if tag != PACKAGE_R + 'Relationship' or attrs.get('Id') not in relation_ids:
                return
            target = attrs.get('Target', '')
            rid = attrs['Id']
            if (rid in targets or attrs.get('TargetMode', 'Internal') != 'Internal' or attrs.get('Type') != R + '/slide'
                    or not re.fullmatch(r'(?:/ppt/)?slides/[A-Za-z0-9_.-]+\.xml', target)):
                raise ValueError('Invalid PowerPoint slide relationship.')
            name = target if target.startswith('/') else '/ppt/' + target
            if name not in slide_parts:
                raise ValueError('PowerPoint slide is not listed in the package manifest.')
            targets[rid] = name[1:]

        root_ok = []
        def presentation_start(tag, attrs, position):
            if not path:
                root_ok.append(tag == P + 'presentation')
            presentation(tag, attrs, position)

        parse(archive, 'ppt/presentation.xml', presentation_start, lambda *_: path.pop())
        if root_ok != [True]:
            raise ValueError('Invalid PowerPoint main document.')
        if ids:
            parse(archive, 'ppt/_rels/presentation.xml.rels', relationship)
        if targets.keys() != relation_ids or len(set(targets.values())) != len(ids):
            raise ValueError('Missing or repeated PowerPoint slide targets.')
        if address is not None and offset >= len(ids):
            raise ValueError('PowerPoint slide not found.')
        slides = [dict(address=f'slide:{i}', **scan_slide(archive, targets[ids[i]], text_offset))
                  for i in range(offset, min(offset + limit, len(ids)))]
    return dict(version=hashlib.sha256(data).hexdigest(), total=len(ids), slides=slides,
                nextOffset=offset+limit if address is None and offset+limit < len(ids) else None)


def main():
    try:
        request = json.loads(sys.stdin.buffer.readline(8193))
        if not isinstance(request, dict):
            raise ValueError('Invalid PowerPoint request.')
        result = {'ok': True, 'result': inspect(sys.stdin.buffer.read(MAX_BYTES + 1), request)}
    except ValueError as error:
        result = {'ok': False, 'error': str(error)[:240]}
    except (KeyError, OSError, zipfile.BadZipFile, expat.ExpatError):
        result = {'ok': False, 'error': 'The PowerPoint package could not be read.'}
    print(json.dumps(result, ensure_ascii=True))


if __name__ == '__main__':
    main()
