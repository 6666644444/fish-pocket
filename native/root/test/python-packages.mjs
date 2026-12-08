import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { editPptx, inspectPptx } from './plugins/ios-documents/pptx.mjs';
import { editDocx, inspectDocx } from './plugins/ios-documents/docx.mjs';
import { editXlsx, inspectXlsx, publishXlsx } from './plugins/ios-documents/xlsx.mjs';
import { planPython, startPython } from './runtime/python/index.mjs';
import { collect } from './runtime/native-process.mjs';

async function python(args, env = {}) {
  const cwd = '/home/dsh';
  const plan = planPython(['python3', ...args], { cwd, env });
  assert.ok(plan, 'the bundled Python runtime is available');
  const result = await collect(startPython({ ...plan, cwd }), {}, (text) => text);
  assert.equal(result.exitCode, 0, result.stderr);
  return result.stdout.trim();
}

assert.equal(await python(['-c', 'print("regular")']), 'regular');
const programs = await Promise.all([
  python(['--native', '-c', `
import io, os
from PIL import Image
from lxml import etree
payload = io.BytesIO()
Image.new('RGB', (2, 3), 'red').save(payload, 'PNG')
assert Image.open(payload).getpixel((0, 0)) == (255, 0, 0)
assert etree.fromstring(b'<root>first</root>').xpath('string()') == 'first'
os.environ['NATIVE_LEAK_TEST'] = 'set'
print('packed')
`]),
  python(['--native', '-c', `
import os, sys
from PIL import Image
from lxml import etree, objectify
assert sys.argv == ['-c']
assert 'NATIVE_LEAK_TEST' not in os.environ
assert Image.new('L', (1, 1)).size == (1, 1)
assert objectify.fromstring(b'<root><item>2</item></root>').item == 2
sheet = etree.XML(b'<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform"><xsl:template match="/"><out>ok</out></xsl:template></xsl:stylesheet>')
assert etree.XSLT(sheet)(etree.XML(b'<root/>')).getroot().text == 'ok'
print('repeated')
`]),
]);
assert.deepEqual(programs, ['packed', 'repeated']);
assert.equal(await python(['-c', 'print("regular again")']), 'regular again');
console.log('Pillow and lxml run repeatedly from the simulator app bundle');
const office = await python(['--native', '-c', `
from pathlib import Path
import runpy, sys

directory = Path('/home/dsh/office-smoke')
directory.mkdir()
fixture = '/opt/dsh/nodejs-project/office-fixture.py'
sys.argv = [fixture, str(directory)]
runpy.run_path(fixture, run_name='__main__')
assert {file.suffix for file in directory.glob('edited.*')} == {'.docx', '.xlsx', '.pptx'}
print('office-round-trip')
`]);
assert.equal(office.split('\n').at(-1), 'office-round-trip');
console.log('Word, Excel and PowerPoint editable files round-trip in the simulator app bundle');

const workbook = await readFile('/home/dsh/office-smoke/edited.xlsx');
const sheets = await inspectXlsx(workbook, {});
assert.equal(sheets.sheets[0].name, '\u9884\u7b97');
const range = await inspectXlsx(workbook, { sheet: '\u9884\u7b97', address: 'A2:A4' });
assert.deepEqual(range.cells.map(({ value }) => value), [5, 8, '=SUM(A2:A3)']);
assert.equal(range.recalculated, false);
assert.equal(range.version, sheets.version);
console.log('The workspace XLSX reader uses bundled Python and reads the edited workbook');

const officeRoot = '/home/dsh/office-smoke';
const copy = await editXlsx(workbook, { sheet: '\u9884\u7b97', address: 'A3', version: range.version, value: 9 });
await publishXlsx(officeRoot, 'workspace-copy.xlsx', copy, async () => {});
await assert.rejects(publishXlsx(officeRoot, 'workspace-copy.xlsx', copy, async () => {}), /new name/);
const reopened = await inspectXlsx(await readFile(`${officeRoot}/workspace-copy.xlsx`), { sheet: '\u9884\u7b97', address: 'A3:A4' });
assert.deepEqual(reopened.cells.map(({ value }) => value), [9, '=SUM(A2:A3)']);
assert.equal(reopened.version, copy.version);
assert.deepEqual(await readFile(`${officeRoot}/edited.xlsx`), workbook);
console.log('The workspace XLSX editor atomically publishes an editable copy without replacing the input');

const sharedSource = await readFile(`${officeRoot}/shared-text.xlsx`);
const sharedBefore = await inspectXlsx(sharedSource, { sheet: 'Primary', address: 'A1' });
const sharedEdit = await editXlsx(sharedSource, { sheet: 'Primary', address: 'A1', version: sharedBefore.version, value: 'Updated' });
const sharedPrimary = await inspectXlsx(sharedEdit.payload, { sheet: 'Primary', address: 'A1' });
const sharedSecondary = await inspectXlsx(sharedEdit.payload, { sheet: 'Secondary', address: 'A1' });
assert.equal(sharedPrimary.cells[0].value, 'Updated');
assert.equal(sharedSecondary.cells[0].value, sharedBefore.cells[0].value);
console.log('Shared-string editing preserves other worksheet references');

const cached = await inspectXlsx(sharedEdit.payload, { sheet: 'Primary', address: 'A2' });
assert.equal(cached.recalculated, false);
assert.equal(cached.cells[0].value, '=1+1');
assert.deepEqual(cached.cells[0].cachedResult, { state: 'stored_unverified', type: 'n', value: 99, truncated: false });

const wordFixture = await readFile(`${officeRoot}/edited.docx`);
const word = await inspectDocx(wordFixture, { limit: 4 });
assert.equal(word.paragraphs[0].text, '\u8424\u706b\u866b\u6587\u6863\u9a8c\u8bc1');
assert.deepEqual(word.paragraphs.filter(({ inTable }) => inTable).map(({ text }) => text), ['A', 'B']);
console.log('The workspace Word reader sees text and table cells from the generated document');

const editedWord = await editDocx(wordFixture, { address: 'p:0', version: word.version,
  expectedText: '\u6587\u6863', source: ' Word ' });
await publishXlsx(officeRoot, 'workspace-copy.docx', editedWord, async () => {});
const wordReopened = await inspectDocx(await readFile(`${officeRoot}/workspace-copy.docx`), {});
assert.equal(wordReopened.version, editedWord.version);
assert.equal(wordReopened.paragraphs[0].text, '\u8424\u706b\u866b Word \u9a8c\u8bc1');
assert.deepEqual(await readFile(`${officeRoot}/edited.docx`), wordFixture);

const slideFixture = await readFile(`${officeRoot}/edited.pptx`);
const presentation = await inspectPptx(slideFixture, { address: 'slide:0' });
assert.equal(presentation.total, 1);
assert.equal(presentation.slides[0].text, '\u8424\u706b\u866b\u6587\u6863\u9a8c\u8bc1');
const editedSlides = await editPptx(slideFixture, { address: 'slide:0', version: presentation.version,
  expectedText: '\u6587\u6863', source: ' PPT ' });
await publishXlsx(officeRoot, 'workspace-copy.pptx', editedSlides, async () => {});
const slidesReopened = await inspectPptx(await readFile(`${officeRoot}/workspace-copy.pptx`), { address: 'slide:0' });
assert.equal(slidesReopened.version, editedSlides.version);
assert.equal(slidesReopened.slides[0].text, '\u8424\u706b\u866b PPT \u9a8c\u8bc1');
assert.deepEqual(await readFile(`${officeRoot}/edited.pptx`), slideFixture);
