"""Bounded inspection of Word document body paragraphs, including table cells."""
import base64
import hashlib
import io
import json
import re
import sys
import zipfile
from xml.parsers import expat
from xml.sax.saxutils import escape

MAX_BYTES = 8 * 1024 * 1024
MAX_PART = 8 * 1024 * 1024
NS = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main '
TYPES = 'http://schemas.openxmlformats.org/package/2006/content-types '
WORD_MAIN = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml'


def parse(archive, name, start, end=None, text=None):
    info = archive.getinfo(name)
    if info.file_size > MAX_PART or info.file_size > max(65536, info.compress_size * 240):
        raise ValueError('Office XML exceeds the expansion limit.')
    parser = expat.ParserCreate(namespace_separator=' ')
    depth = nodes = 0

    def begin(tag, attrs):
        nonlocal depth, nodes
        depth += 1
        nodes += 1
        if depth > 64 or nodes > 160_000 or len(attrs) > 48:
            raise ValueError('Office XML exceeds the structure limit.')
        start(tag, attrs, parser.CurrentByteIndex)

    def finish(tag):
        nonlocal depth
        if end:
            end(tag, parser.CurrentByteIndex)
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


def validate_parts(archive):
    parts = archive.infolist()
    if len(parts) > 512 or sum(p.file_size for p in parts) > 40 * 1024 * 1024:
        raise ValueError('Office package exceeds the expansion limit.')
    seen = set()
    for item in parts:
        name = item.filename
        folded = name.casefold()
        if (item.orig_filename != name or folded in seen or not re.fullmatch(r'[A-Za-z0-9_./\[\]-]+', name)
                or any(segment in ('', '.', '..') for segment in name.split('/')) or item.flag_bits & 1
                or item.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                or re.search(r'(?:^|/)(?:embeddings|activex|vbaproject[^/]*|afchunk[^/]*)(?:/|$)', folded)):
            raise ValueError('Unsupported Office package part.')
        seen.add(folded)


def inspect(data, request, edit=None):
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
        validate_parts(archive)
        main = []

        def content_type(tag, attrs, _position):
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

        def begin(tag, attrs, position):
            nonlocal active, total, root_valid
            name = tag[len(NS):] if tag.startswith(NS) else None
            path.append(name)
            if len(path) == 1:
                root_valid = name == 'document'
            if path[:2] != ['document', 'body'] or ignored.intersection(path):
                if edit is not None and active is not None:
                    edit.unsupported = True
                return
            if name == 'p' and active is None:
                index = total
                total += 1
                if offset <= index < offset + limit:
                    active = dict(depth=len(path), index=index, length=0, chunks=[], style=None,
                                  inTable='tc' in path, hasLinks=False)
                    if edit is not None:
                        edit.start(path, attrs, position)
            elif active is not None:
                if edit is not None:
                    edit.start(path, attrs, position)
                if name == 'pStyle' and path[-2] == 'pPr':
                    active['style'] = attrs.get(NS + 'val', '')[:96] or None
                elif name == 'hyperlink':
                    active['hasLinks'] = True
                elif name in ('tab', 'br', 'cr') and path[-2] == 'r':
                    append('\t' if name == 'tab' else '\n')

        def text(value):
            if edit is not None and active is not None:
                edit.text(value)
            if path[-2:] == ['r', 't'] and not ignored.intersection(path):
                append(value)

        def finish(_tag, position):
            nonlocal active
            if edit is not None and active is not None:
                edit.end(path, position)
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


class ParagraphEdit:
    """Recording XML byte offsets and decoded text for an exact, unique match."""

    format_name = 'Word'
    force_preserve_space = True

    def __init__(self):
        self.depth = None
        self.unsupported = False
        self.runs = []
        self.current = None

    def start(self, path, attrs, position):
        if self.depth is None:
            self.depth = len(path)
            # Block tracked/content-control containers rather than changing their semantics.
            self.unsupported = any(name not in ('document', 'body', 'tbl', 'tr', 'tc', 'p') for name in path)
            return
        relative = path[self.depth:]
        if relative[:1] == ['pPr']:
            if relative[-1] in ('pPrChange', 'rPrChange'):
                self.unsupported = True
            return
        if relative in (['r'], ['r', 'rPr']):
            return
        if relative[:2] == ['r', 'rPr']:
            if relative[-1] == 'rPrChange':
                self.unsupported = True
            return
        if relative == ['r', 't'] and not attrs.keys() - {'http://www.w3.org/XML/1998/namespace space'}:
            self.current = [position, None, []]
        else:
            self.unsupported = True

    def text(self, value):
        if self.current is not None:
            self.current[2].append(value)

    def end(self, path, position):
        if self.current is not None and path[self.depth:] == ['r', 't']:
            self.current[1] = position
            self.runs.append(self.current)
            self.current = None

    def apply(self, raw, old, new):
        if self.unsupported:
            raise ValueError('Cannot edit paragraphs containing fields, links, tracked changes or other complex content.')
        try:
            raw.decode('utf-8-sig')
        except UnicodeError as error:
            raise ValueError(f'{self.format_name} editing requires UTF-8 document XML.') from error
        if b'\x00' in raw or re.search(br'<\?xml[^?]*\bencoding\s*=\s*[\'"](?!utf-8[\'"])', raw[:256], re.I):
            raise ValueError(f'{self.format_name} editing requires UTF-8 document XML.')
        values = [''.join(run[2]) for run in self.runs]
        whole = ''.join(values)
        start = whole.find(old)
        if start < 0 or whole.find(old, start + 1) >= 0:
            raise ValueError('The expected text must occur exactly once in the paragraph.')
        finish = start + len(old)
        result, cursor, offset = [], 0, 0
        for (first, last, _), text in zip(self.runs, values):
            end = offset + len(text)
            if offset < finish and end > start and end > offset:
                head = re.match(br'<((?:[A-Za-z_][A-Za-z0-9_.-]*:)?t)(?=[\s/>])[^<>]*>', raw[first:first+256])
                closing = re.match(br'</' + re.escape(head[1]) + br'\s*>', raw[last:last+256]) if head else None
                if not closing or raw[first+head.end():last].find(b'<') >= 0:
                    raise ValueError('Unsupported text element encoding.')
                replaced = text[:max(0, start-offset)]
                if offset <= start < end:
                    replaced += new
                replaced += text[max(0, finish-offset):]
                if self.force_preserve_space:
                    opening = b'<' + head[1] + b' xml:space="preserve">'
                else:
                    opening = head[0]
                result.extend((raw[cursor:first], opening, escape(replaced).encode(), closing[0]))
                cursor = last + len(closing[0])
            offset = end
        result.append(raw[cursor:])
        return b''.join(result), whole[:start] + new + whole[finish:]


def edit_copy(data, request):
    address, old, new = (request.get(key) for key in ('address', 'expectedText', 'source'))
    if not isinstance(address, str) or not isinstance(old, str) or not old or not isinstance(new, str):
        raise ValueError('Specify a paragraph, the exact current text and the replacement.')
    if len(old) > 512 or len(new) > 512 or any(ord(c) < 32 or 0xd800 <= ord(c) <= 0xdfff or c in '\ufffe\uffff' for c in old + new):
        raise ValueError('Use at most 512 characters of ordinary Word text per value.')
    if request.get('version') != hashlib.sha256(data).hexdigest():
        raise ValueError('Word version changed; inspect it again before editing.')
    capture = ParagraphEdit()
    inspect(data, {'address': address}, capture)
    # Signed copies would invalidate the package signature silently.
    output = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if any(part.casefold().startswith('_xmlsignatures/') for part in archive.namelist()):
            raise ValueError('Signed Word documents cannot be edited by this operation.')
        rewritten, expected = capture.apply(archive.read('word/document.xml'), old, new)
        with zipfile.ZipFile(output, 'w') as copy:
            copy.comment = archive.comment
            for entry in archive.infolist():
                copy.writestr(entry, rewritten if entry.filename == 'word/document.xml' else archive.read(entry))
    result = output.getvalue()
    proof = ParagraphEdit()
    inspect(result, {'address': address}, proof)
    if ''.join(''.join(run[2]) for run in proof.runs) != expected:
        raise ValueError('Word copy failed text read-back.')
    return {'version': hashlib.sha256(result).hexdigest(), 'content': base64.b64encode(result).decode('ascii')}


def main():
    try:
        request = json.loads(sys.stdin.buffer.readline(8193))
        if not isinstance(request, dict):
            raise ValueError('Invalid Word request.')
        data = sys.stdin.buffer.read(MAX_BYTES + 1)
        operation = edit_copy if request.get('action') == 'edit_copy' else inspect
        result = {'ok': True, 'result': operation(data, request)}
    except ValueError as error:
        result = {'ok': False, 'error': str(error)[:240]}
    except (KeyError, OSError, zipfile.BadZipFile, expat.ExpatError):
        result = {'ok': False, 'error': 'The Word package could not be read.'}
    print(json.dumps(result, ensure_ascii=True))


if __name__ == '__main__':
    main()
