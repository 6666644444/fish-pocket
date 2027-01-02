// Local review of caller-supplied captures. Never calls a model, fetches a URL,
// reads an app database, or emits the assistant's text, card labels or formulas.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync, statSync } from 'node:fs';

const fixture = name => JSON.parse(readFileSync(new URL('../../engine/test/fixtures/' + name, import.meta.url), 'utf8'));
const corpus = fixture('intelligent-layout-questions.json');
const questions = new Map(corpus.map(item => [item.id, item]));
const sources = ['fixture', 'model', 'ordinary-chat', 'reference'];
const metrics = ['inputTokens', 'cachedInputTokens', 'outputTokens', 'modelCalls', 'firstTextMs', 'elapsedMs', 'peakMemoryBytes', 'maxFrameMs'];
const help = `Review local captures without sending their contents anywhere.
  node scripts/test/review-layout-outputs.mjs captures.jsonl
  bash scripts/test/review-layout-outputs.sh captures.jsonl
  bash scripts/test/review-layout-outputs.sh --self-test

Use the shell entry point on macOS/Linux to include production Swift decoding.
Use one JSON object per line, one source/model/effort/commit combination per file.
Required fields are id, question (exact corpus text), answer (one Markdown string),
attempt (1, 2, ... for that id), source (fixture, model, ordinary-chat or reference)
and status (completed, interrupted, truncated, blocked or failed).
Use an empty answer for failures without text. Include retries in order.
Optional model, effort and commit (full SHA) are self-reported. Optional numeric
fields are ${metrics.join(', ')}.
Missing measurements stay unmeasured. Never include private accounts or keys.
Each response is reviewed as one final text part. Keep multipart reassembly,
streaming, real-device visuals and answer quality under separate review.`;

function check(condition, message) {
  if (!condition) throw new Error(message);
}

export function parseCaptures(input) {
  const attempts = new Map();
  const records = [];
  let declared;
  for (const [index, line] of input.replace(/^\uFEFF/, '').split(/\r?\n/).entries()) {
    if (!line.trim()) continue;
    const at = 'Line ' + (index + 1) + ' ';
    let row;
    try { row = JSON.parse(line); } catch { throw new Error(at + 'has invalid JSON'); }
    check(row && typeof row === 'object' && questions.has(row.id), at + 'has no matching corpus id');
    const item = questions.get(row.id);
    check(row.question === item.question, at + 'does not match the exact question');
    check(row.attempt === (attempts.get(row.id) ?? 0) + 1, at + 'has a missing, repeated or out-of-order attempt');
    attempts.set(row.id, row.attempt);
    check(sources.includes(row.source), at + 'must specify a capture source');
    const { source, model = null, effort = null, commit = null } = row;
    for (const label of [model, effort]) {
      check(label === null || (typeof label === 'string' && /^[\w./:+-]{1,128}$/.test(label)), at + 'has an invalid model or effort');
    }
    check(commit === null || (typeof commit === 'string' && /^[a-f\d]{40}$/.test(commit)), at + 'has an invalid commit');
    const profile = { source, model, effort, commit };
    declared ??= profile;
    check(JSON.stringify(declared) === JSON.stringify(profile), at + 'mixes different capture profiles');
    check(['completed', 'interrupted', 'truncated', 'blocked', 'failed'].includes(row.status), at + 'has an invalid status');
    check(typeof row.answer === 'string' && (row.status !== 'completed' || row.answer.trim()), at + 'needs an answer string');
    check(Buffer.byteLength(row.answer) <= 256 * 1024, at + 'exceeds the 256 KiB review limit');
    const measurements = {};
    for (const key of metrics) {
      const value = row[key];
      if (value == null) continue;
      check(Number.isFinite(value) && value >= 0 && value <= Number.MAX_SAFE_INTEGER
        && (key.endsWith('Ms') || Number.isSafeInteger(value)), at + 'has invalid ' + key);
      measurements[key] = value;
    }
    const { cachedInputTokens, inputTokens, firstTextMs, elapsedMs } = measurements;
    check(!(cachedInputTokens > inputTokens), at + 'reports more cached than total input tokens');
    check(!(firstTextMs > elapsedMs), at + 'reports first text after completion');
    records.push({ item, attempt: row.attempt, status: row.status, answer: row.answer, measurements });
  }
  check(records.length, 'No captures supplied');
  return { declared, records };
}

function decode(records, binary) {
  const input = records.map(({ answer, status }) => JSON.stringify({ answer, completed: status === 'completed' })).join('\n') + '\n';
  const result = spawnSync(binary, [], { input, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024, timeout: 120_000 });
  check(!result.error && result.status === 0, 'Swift review failed. No partial counts were accepted.');
  const lines = result.stdout.trim().split('\n');
  check(lines.length === records.length, 'Incomplete Swift review');
  return lines.map(line => JSON.parse(line));
}

function summarize(rows, native) {
  const statuses = {};
  const measurements = {};
  const structure = native ? { answersWithFences: 0, answersWithAllFencesReady: 0, readyCards: 0, rejections: {} } : null;
  for (const row of rows) {
    statuses[row.status] = (statuses[row.status] ?? 0) + 1;
    if (!structure || !row.structure.markdown.layout) continue;
    const { ready, markdown, rejections } = row.structure;
    structure.answersWithFences++;
    if (ready === markdown.layout) structure.answersWithAllFencesReady++;
    structure.readyCards += ready;
    for (const [reason, count] of Object.entries(rejections)) {
      structure.rejections[reason] = (structure.rejections[reason] ?? 0) + count;
    }
  }
  for (const key of metrics) {
    const values = rows.map(row => row.measurements[key]).filter(Number.isFinite).sort((a, b) => a - b);
    const percentile = p => values[Math.ceil(p * values.length) - 1];
    measurements[key] = values.length ? { observed: values.length, p50: percentile(0.5), p95: percentile(0.95),
      ...(key.endsWith('Tokens') || key === 'modelCalls' ? { sum: values.reduce((a, b) => a + b) } : {}) } : null;
  }
  return { attempts: rows.length, statuses, structure, measurements };
}

export function reviewCaptures(input, binary) {
  const { declared, records } = parseCaptures(input);
  const parsed = binary ? decode(records, binary) : null;
  const ids = new Set();
  const rows = records.map(({ item, attempt, status, answer, measurements }, i) => {
    ids.add(item.id);
    const structure = parsed?.[i] ?? null;
    const flags = [];
    if (status !== 'completed') flags.push('unfinished');
    if (structure) {
      if (Object.keys(structure.rejections).length) flags.push('fallback');
      if (structure.initialFormulaErrors) flags.push('check-initial-formulas');
      if (structure.emptyPlotSeries) flags.push('check-empty-plot');
      if (item.minimumInputs && structure.mostInputsChangingOneResult < item.minimumInputs) flags.push('check-calculator-bindings');
      if (['text', 'clarify', 'code'].includes(item.expected) && structure.markdown.layout) flags.push('check-unnecessary-card');
    }
    return { id: item.id, category: item.category, preferred: item.expected, review: item.review, attempt, status,
      answerBytes: Buffer.byteLength(answer), measurements, structure, flags };
  });
  return {
    declared, corpusSize: corpus.length, missing: corpus.filter(item => !ids.has(item.id)).map(item => item.id),
    scope: 'Self-reported captures. Counts describe structure only. No model, visual or device quality score.',
    decoder: binary ? 'Swift MarkdownBlock + IntelligentLayout + ViewFormula' : null,
    firstAttempts: summarize(rows.filter(row => row.attempt === 1), parsed),
    allAttempts: summarize(rows, parsed), rows,
  };
}

// Synthetic decoder checks are kept separate from a user's capture file.
function selfTest(binary) {
  const examples = fixture('intelligent-layout-examples.json');
  const card = name => examples.find(example => example.id === name).card;
  const fence = body => ['```firefly-view', typeof body === 'string' ? body : JSON.stringify(body), '```'].join('\n');
  const sample = (id, answer, attempt = 1, status = 'completed') =>
    JSON.stringify({ source: 'fixture', id, question: questions.get(id).question, answer, attempt, status });
  const mortgage = fence(card('mortgage'));
  const inert = structuredClone(card('quantity'));
  inert.root.children[1].value = { '=': 'n*0' };
  const input = [
    sample('q31', 'You can drag all three controls.'),
    sample('q31', mortgage, 2),
    sample('q32', fence(inert)),
    sample('q33', mortgage, 1, 'truncated'),
    sample('q34', fence({ ...card('quantity'), version: 999 })),
    sample('q35', fence('bad-json')),
    sample('q36', mortgage.slice(0, -3)),
    sample('q37', Array(12).fill(fence(card('quantity'))).join('\n\n')),
    sample('q38', fence(card('choice'))),
    sample('q39', fence(card('motion'))),
    sample('q01', fence(card('trend'))),
    sample('q02', 'A private answer that must stay out of the report.'),
    sample('q31', Array(3).fill(fence(card('quantity'))).join('\n\n'), 3),
  ].join('\n');
  const report = reviewCaptures(input, binary);
  assert.equal(report.firstAttempts.attempts, 11);
  assert.equal(report.allAttempts.attempts, 13);
  assert.equal(report.firstAttempts.measurements.inputTokens, null);
  assert.ok(!JSON.stringify(report).includes('A private answer'));
  if (binary) {
    const [claim, corrected, dummy, stopped, version, broken, open, many, choice, plot, unwanted, prose, separate] = report.rows;
    assert.ok(claim.flags.includes('check-calculator-bindings'));
    assert.equal(corrected.structure.inputsChangingAFormula, 3);
    assert.equal(corrected.structure.components.slider, 3);
    assert.equal(corrected.structure.mostInputsChangingOneResult, 3);
    assert.equal(separate.structure.inputsChangingAFormula, 3);
    assert.equal(separate.structure.mostInputsChangingOneResult, 1);
    assert.ok(separate.flags.includes('check-calculator-bindings'));
    assert.equal(dummy.structure.adjustableInputs, 1);
    assert.equal(dummy.structure.inputsChangingAFormula, 0);
    assert.equal(stopped.structure.rejections.interrupted, 1);
    assert.equal(version.structure.rejections.version, 1);
    assert.equal(broken.structure.rejections.malformed, 1);
    assert.equal(open.structure.rejections.incomplete, 1);
    assert.equal(many.structure.ready, 12);
    assert.equal(many.structure.inputsChangingAFormula, 12);
    assert.deepEqual(many.structure.rejections, {});
    assert.equal(choice.structure.inputsChangingAFormula, 2);
    assert.equal(plot.structure.inputsChangingAFormula, 1);
    assert.ok(unwanted.flags.includes('check-unnecessary-card'));
    assert.equal(prose.structure.markdown.paragraph, 1);
    assert.equal(report.firstAttempts.structure.answersWithAllFencesReady, 5);
    assert.equal(report.allAttempts.structure.answersWithAllFencesReady, 7);

    // Separate the result a person can inspect from decorative formulas, invalid
    // numeric marks, and unrelated outputs in one card. A change in which samples
    // exist must not shift subsequent points into another series' result slots.
    const probe = output => fence({ version: 1, fallback: 'Probe', root: { type: 'stack', children: [
      ...['a', 'b'].map(id => ({ type: 'slider', id, label: id, min: 1, max: 4, step: 1, value: 2 })),
      output,
    ] } });
    const plotOf = (...sources) => ({ type: 'plot', min: -1, max: 1,
      series: sources.map((source, i) => ({ name: 's' + i, y: { '=': source } })) });
    const chartOf = (...sources) => ({ type: 'chart', kind: 'bar', categories: sources.map((_, i) => 'x' + i),
      series: [{ name: 'Values', values: sources.map(source => ({ '=': source })) }] });
    const probes = [
      plotOf('a*b*x*(x-1)*(x+1)'),
      plotOf('x<a/5?1/0:x', 'b*x'),
      { type: 'metric', label: { '=': 'a*b' }, caption: { '=': 'a+b' }, value: 10 },
      chartOf('format(a*b,2)', 'a*b*1000000000000'),
      chartOf('a', 'b'),
      chartOf('a*b'),
      plotOf('sqrt(-1)'),
      { type: 'metric', label: 'Interior', value: { '=': 'a==3?b:0' } },
    ];
    const checked = reviewCaptures(probes.map((output, i) => sample('q' + (33 + i), probe(output))).join('\n'), binary);
    assert.ok(checked.rows.every(row => row.structure.ready === 1));
    const [curve, gaps, label, chartErrors, separateCells, joint, empty, interior] = checked.rows;
    assert.equal(curve.structure.mostInputsChangingOneResult, 2);
    assert.equal(gaps.structure.inputsChangingAFormula, 1);
    assert.equal(gaps.structure.mostInputsChangingOneResult, 1);
    assert.equal(gaps.structure.emptyPlotSeries, 0);
    assert.equal(label.structure.inputsChangingAFormula, 0);
    assert.equal(chartErrors.structure.initialFormulaErrors, 2);
    assert.equal(chartErrors.structure.mostInputsChangingOneResult, 0);
    assert.ok(chartErrors.flags.includes('check-initial-formulas'));
    assert.equal(separateCells.structure.inputsChangingAFormula, 2);
    assert.equal(separateCells.structure.mostInputsChangingOneResult, 1);
    assert.ok(separateCells.flags.includes('check-calculator-bindings'));
    assert.equal(joint.structure.mostInputsChangingOneResult, 2);
    assert.ok(!joint.flags.includes('check-calculator-bindings'));
    assert.equal(empty.structure.emptyPlotSeries, 1);
    assert.ok(empty.flags.includes('check-empty-plot'));
    assert.equal(interior.structure.inputsChangingAFormula, 1);
  } else assert.equal(report.firstAttempts.structure, null);
  return { fixtureSelfTest: 'passed', decoder: report.decoder };
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  const binary = args[0] === '--decoder' ? args.splice(0, 2)[1] : null;
  try {
    if (args.length !== 1 || args[0] === '--help') {
      console.log(help);
      if (args.length !== 1) process.exitCode = 2;
    } else if (args[0] === '--self-test') {
      console.log(JSON.stringify(selfTest(binary)));
    } else {
      const file = statSync(args[0]);
      check(file.isFile() && file.size <= 32 * 1024 * 1024, 'Expected a regular capture file no larger than 32 MiB');
      console.log(JSON.stringify(reviewCaptures(readFileSync(args[0], 'utf8'), binary), null, 2));
    }
  } catch (error) {
    console.error(error.code && error.code !== 'ERR_ASSERTION' ? 'Unable to read capture file' : error.message);
    process.exitCode = 1;
  }
}
