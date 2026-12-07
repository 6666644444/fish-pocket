"""Edit one existing literal cell without reserializing the workbook."""
import io
import math
import re
from xml.parsers import expat
from zipfile import ZipFile
from xml.sax.saxutils import escape

from xlsx_inspect import A1, MAX_BYTES, SHEET_NS, inspect_package


def rewrite_literal(data, request):
    from openpyxl import load_workbook
    from openpyxl.utils.cell import range_boundaries

    sheet, address = request.get('sheet'), request.get('address')
    if not isinstance(sheet, str) or not 1 <= len(sheet) <= 31 or not isinstance(address, str) or not A1.fullmatch(address):
        raise ValueError('Use an exact worksheet name and a single A1 cell.')
    x, y, _, _ = range_boundaries(address)
    if x > 16384 or y > 1048576:
        raise ValueError('Cell is outside Excel limits.')
    value = request.get('value')
    if isinstance(value, str):
        if len(value) > 512 or any(ord(c) < 32 and c not in '\n\r\t' or 0xd800 <= ord(c) <= 0xdfff or c in '\ufffe\uffff' for c in value):
            raise ValueError('Use up to 512 characters of valid XML text.')
        if re.search(r'_x[0-9a-f]{4}_', value, re.I):
            raise ValueError('OOXML escape-like text is not supported in this edit.')
        text = escape(value).replace('\r', '&#13;')
        kind, content = 'inlineStr', ('is', 't', text)
    elif type(value) is bool:
        kind, content = 'b', ('v', None, '1' if value else '0')
    elif type(value) in (int, float) and abs(value) <= 999_999_999_999_999 and math.isfinite(value):
        kind, content = 'n', ('v', None, repr(value))
    else:
        raise ValueError('Use a text, boolean or finite Excel number within 15 integer digits.')
    merged = inspect_package(data)
    with ZipFile(io.BytesIO(data)) as archive:
        if any(part.lower().endswith('/calcchain.xml') for part in archive.namelist()) or b'calcChain' in archive.read('[Content_Types].xml'):
            raise ValueError('Workbooks with an explicit calculation chain are not editable yet.')
        book = load_workbook(io.BytesIO(data), read_only=True, data_only=False, keep_links=False)
        try:
            matches = [ws for ws in book.worksheets if ws.title == sheet]
            if len(matches) != 1:
                raise ValueError('Worksheet not found or ambiguous.')
            part = matches[0]._worksheet_path  # pinned openpyxl archive path
        finally:
            book.close()
        if any(a <= x <= c and b <= y <= d for a, b, c, d in merged.get(part, ())):
            raise ValueError('Merged ranges cannot be edited by this operation.')
        original = archive.read(part)
        rewritten = edit_sheet_xml(original, address, kind, content)
        out = io.BytesIO()
        with ZipFile(out, 'w') as copy:
            copy.comment = archive.comment
            for info in archive.infolist():
                copy.writestr(info, rewritten if info.filename == part else archive.read(info))
    result = out.getvalue()
    inspect_package(result)
    verified = load_workbook(io.BytesIO(result), read_only=True, data_only=False, keep_links=False)
    try:
        cell = verified[sheet][address]
        same_type = type(cell.value) is type(value) or (kind == 'n' and type(cell.value) in (int, float))
        if not same_type or cell.value != value:
            raise ValueError('The edited cell cannot preserve the requested literal type with its existing style.')
    finally:
        verified.close()
    return result


def edit_sheet_xml(data, address, kind, content):
    # Expat reports byte offsets. Retain all surrounding XML verbatim, including
    # prefixes, style indexes, row attributes, comments and unrelated formulas.
    try:
        data.decode('utf-8-sig')
    except UnicodeError as error:
        raise ValueError('This edit requires UTF-8 worksheet XML.') from error
    if b'\x00' in data or re.search(br'<\?xml[^?]*\bencoding\s*=\s*[\'"](?!utf-8[\'"])', data[:256], re.I):
        raise ValueError('This edit requires UTF-8 worksheet XML.')
    parser = expat.ParserCreate(namespace_separator=' ')
    path = []
    match = None
    result = None
    local_namespaces = []

    def start(tag, attrs):
        nonlocal match
        path.append(tag)
        declarations = tuple(local_namespaces)
        local_namespaces.clear()
        if path == [SHEET_NS + name for name in ('worksheet', 'sheetData', 'row', 'c')] and attrs.get('r') == address:
            if result is not None or match is not None:
                raise ValueError('Duplicate cell address.')
            if declarations or attrs.keys() - {'r', 's', 't'} or attrs.get('t', 'n') not in ('n', 'inlineStr', 'b', 'str'):
                raise ValueError('Only ordinary literal cells can be edited.')
            style = attrs.get('s')
            if style is not None and not re.fullmatch(r'[0-9]{1,8}', style):
                raise ValueError('Invalid cell style.')
            match = (parser.CurrentByteIndex, style)
        elif match is not None and len(path) > 4:
            acceptable = (['v'], ['is'], ['is', 't'])
            if not any(path[4:] == [SHEET_NS + name for name in item] for item in acceptable):
                raise ValueError('Formula, rich text and extension cells cannot be replaced.')

    def end(_tag):
        nonlocal match, result
        if match is not None and len(path) == 4:
            begin, style = match
            header = re.match(br'<((?:[A-Za-z_][A-Za-z0-9_.-]*:)?)(c)(?=[\s/>])', data[begin:begin+256])
            if header is None:
                raise ValueError('Unsupported cell XML prefix.')
            prefix = header[1].decode('ascii')
            stop = parser.CurrentByteIndex
            closing = re.match(br'</' + re.escape(header[1]) + br'c\s*>', data[stop:stop+256])
            if closing:
                stop += len(closing[0])
            elif data[stop-2:stop] != b'/>':
                raise ValueError('Could not locate the complete cell.')
            outer, inner, value = content
            body = value if inner is None else f'<{prefix}{inner} xml:space="preserve">{value}</{prefix}{inner}>'
            styled = '' if style is None else f' s="{style}"'
            cell = f'<{prefix}c r="{address}"{styled} t="{kind}"><{prefix}{outer}>{body}</{prefix}{outer}></{prefix}c>'
            result = begin, stop, cell.encode('utf-8')
            match = None
        path.pop()

    parser.StartNamespaceDeclHandler = lambda prefix, uri: local_namespaces.append((prefix, uri))
    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.Parse(data, True)  # caller has already applied ZIP/XML preflight
    if result is None:
        raise ValueError('The cell must already exist in the worksheet.')
    begin, stop, replacement = result
    if not 0 <= begin < stop <= len(data) or len(data) - (stop - begin) + len(replacement) > MAX_BYTES:
        raise ValueError('Invalid or oversized worksheet edit.')
    return data[:begin] + replacement + data[stop:]
