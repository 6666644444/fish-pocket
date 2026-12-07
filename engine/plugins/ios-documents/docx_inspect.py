"""Bounded inspection of Word document body paragraphs, including table cells."""
import hashlib
import io
import json
import re
import sys
import zipfile
from xml.parsers import expat

MAX_BYTES = 8 * 1024 * 1024
MAX_PART = 8 * 1024 * 1024
NS = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main '
TYPES = 'http://schemas.openxmlformats.org/package/2006/content-types '
WORD_MAIN = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml'


def parse(archive, name, start, end=None, text=None):
    info = archive.getinfo(name)
    if info.file_size > MAX_PART or info.file_size > max(65536, info.compress_size * 240):
        raise ValueError('Word XML exceeds the expansion limit.')
    parser = expat.ParserCreate(namespace_separator=' ')
    depth = nodes = 0

    def begin(tag, attrs):
        nonlocal depth, nodes
        depth += 1
        nodes += 1
        if depth > 64 or nodes > 160_000 or len(attrs) > 48:
            raise ValueError('Word XML exceeds the structure limit.')
        start(tag, attrs)

    def finish(tag):
        nonlocal depth
        if end:
            end(tag)
        depth -= 1

    def refuse_dtd(*_):
        raise ValueError('XML document type declarations are not supported.')

    parser.StartElementHandler = begin
    parser.EndElementHandler = finish
    parser.CharacterDataHandler = text
    parser.StartDoctypeDeclHandler = refuse_dtd
    with archive.open(info) as part:
        while chunk := part.read(65536):
            parser.Parse(chunk, False)
        parser.Parse(b'', True)


def inspect(data, request):
    offset = request.get('offset', 0)
    limit = request.get('limit', 4)
    address = request.get('address')
    text_offset = request.get('sourceOffset', 0)
    if address is not None:
        if not isinstance(address, str) or not re.fullmatch(r'p:[0-9]{1,6}', address):
            raise ValueError('Use an exact Word paragraph address such as p:0.')
        offset, limit = int(address[2:]), 1
    if type(offset) is not int or offset < 0 or offset > 160_000 or type(limit) is not int or not 1 <= limit <= 8:
        raise ValueError('Use a valid paragraph page offset and a limit from 1 to 8.')
    if type(text_offset) is not int or not 0 <= text_offset <= MAX_PART or (address is None and text_offset):
        raise ValueError('Text continuation requires an exact paragraph address.')
    if len(data) > MAX_BYTES:
        raise ValueError('Word file exceeds the local size limit.')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        parts = archive.infolist()
        if len(parts) > 512 or sum(p.file_size for p in parts) > 40 * 1024 * 1024:
            raise ValueError('Word package exceeds the expansion limit.')
        seen = set()
        for item in parts:
            name = item.filename
            folded = name.casefold()
            if (item.orig_filename != name or folded in seen or not re.fullmatch(r'[A-Za-z0-9_./\[\]-]+', name)
                    or any(segment in ('', '.', '..') for segment in name.split('/')) or item.flag_bits & 1
                    or item.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    or re.search(r'(?:^|/)(?:embeddings|activex|vbaproject[^/]*|afchunk[^/]*)(?:/|$)', folded)):
                raise ValueError('Unsupported Word package part.')
            seen.add(folded)
        main = []

        def content_type(tag, attrs):
            kind = attrs.get('ContentType', '')
            if any(x in kind.lower() for x in ('macroenabled', 'vbaproject', 'oleobject', 'activex')):
                raise ValueError('Active Word content is not supported.')
            if tag == TYPES + 'Override' and kind == WORD_MAIN:
                main.append(attrs.get('PartName'))

        parse(archive, '[Content_Types].xml', content_type)
        if main != ['/word/document.xml']:
            raise ValueError('Expected a standard DOCX main document.')
        path = []
        ignored = {'del', 'moveFrom', 'drawing', 'pict', 'object', 'txbxContent', 'sdtPr'}
        paragraphs = []
        total = 0
        active = None
        root_valid = False

        def append(value):
            if active is None:
                return
            start_pos = active['length']
            active['length'] += len(value)
            a = max(0, text_offset - start_pos)
            b = max(0, text_offset + 1024 - start_pos)
            if a < min(len(value), b):
                active['chunks'].append(value[a:b])

        def begin(tag, attrs):
            nonlocal active, total, root_valid
            name = tag[len(NS):] if tag.startswith(NS) else None
            path.append(name)
            if len(path) == 1:
                root_valid = name == 'document'
            if path[:2] != ['document', 'body'] or ignored.intersection(path):
                return
            if name == 'p' and active is None:
                index = total
                total += 1
                if offset <= index < offset + limit:
                    active = dict(depth=len(path), index=index, length=0, chunks=[], style=None,
                                  inTable='tc' in path, hasLinks=False)
            elif active is not None:
                if name == 'pStyle' and path[-2] == 'pPr':
                    active['style'] = attrs.get(NS + 'val', '')[:96] or None
                elif name == 'hyperlink':
                    active['hasLinks'] = True
                elif name in ('tab', 'br', 'cr') and path[-2] == 'r':
                    append('\t' if name == 'tab' else '\n')

        def text(value):
            if path[-2:] == ['r', 't'] and not ignored.intersection(path):
                append(value)

        def finish(_tag):
            nonlocal active
            if active is not None and len(path) == active['depth']:
                next_text = text_offset + 1024 if active['length'] > text_offset + 1024 else None
                paragraphs.append(dict(address=f"p:{active['index']}", text=''.join(active['chunks']),
                                       nextSourceOffset=next_text, style=active['style'],
                                       inTable=active['inTable'], hasLinks=active['hasLinks']))
                active = None
            path.pop()

        parse(archive, 'word/document.xml', begin, finish, text)
        if not root_valid:
            raise ValueError('Invalid Word main document.')
        if address is not None and not paragraphs:
            raise ValueError('Word paragraph not found.')
        return dict(version=hashlib.sha256(data).hexdigest(), total=total, paragraphs=paragraphs,
                    nextOffset=offset + limit if address is None and offset + limit < total else None)


def main():
    try:
        request = json.loads(sys.stdin.buffer.readline(8193))
        if not isinstance(request, dict):
            raise ValueError('Invalid Word request.')
        result = {'ok': True, 'result': inspect(sys.stdin.buffer.read(MAX_BYTES + 1), request)}
    except ValueError as error:
        result = {'ok': False, 'error': str(error)[:240]}
    except (KeyError, OSError, zipfile.BadZipFile, expat.ExpatError):
        result = {'ok': False, 'error': 'The Word package could not be read.'}
    print(json.dumps(result, ensure_ascii=True))


if __name__ == '__main__':
    main()
