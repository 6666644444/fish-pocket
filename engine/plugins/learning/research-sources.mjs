// Relevance is a ranking hint, never proof of authority or of a claim.
// Keep resource identifiers; remove only known tracking tags and fragments.
export function sourceIdentity(source) {
  if (source.tool === 'kb') return 'kb:' + source.title;
  if (source.tool === 'python') return 'calculation';
  try {
    const url = new URL(source.url);
    url.hash = '';
    for (const key of [...url.searchParams.keys()]) {
      if (/^(?:utm_\w+|fbclid|gclid)$/i.test(key)) url.searchParams.delete(key);
    }
    url.searchParams.sort();
    return url.href;
  } catch { return String(source.url || source.title || source.snippet || '').trim(); }
}

const clean = text => String(text ?? '').normalize('NFKC').toLowerCase();
const han = /\p{Script=Han}/u;
const stop = new Set('the of in for on an or and with is to a about what how when where 年 最新 官方 信息 资料 查询'.split(' '));
function tokens(text) {
  const words = new Set();
  for (const term of clean(text).match(/\p{Script=Han}+|[[\p{L}\p{N}]--\p{Script=Han}]+[+#]*/gv) ?? []) {
    if (stop.has(term)) continue;
    if (han.test(term) && term.length > 1) {
      for (let i = 0; i + 1 < term.length; i++) {
        const pair = term.slice(i, i + 2);
        if (!stop.has(pair)) words.add(pair);
      }
    } else words.add(term);
  }
  return words;
}

// Strict mode rejects unrelated keyless fallback pages. A configured provider
// may translate or paraphrase a query, so retain its order if nothing matches.
// A matching year by itself is never enough for a topical search.
export function rankSources(query, sources, strict = false) {
  if (!Array.isArray(sources)) return [];
  const terms = [...tokens(String(query).slice(0, 512))];
  const topical = terms.filter(t => !/^\d+$/.test(t));
  const required = topical.length ? topical : terms;
  const dates = terms.filter(t => /^(?:19|20)\d\d$/.test(t));
  const best = new Map();
  for (const source of sources.slice(0, 100)) {
    if (!source || typeof source !== 'object') continue;
    const title = source.title === source.url ? '' : clean(source.title).slice(0, 512);
    const text = title + ' ' + clean(source.snippet ?? source.summary).slice(0, 1800);
    if (!text.trim()) continue;
    const words = tokens(text);
    const match = t => han.test(t) ? text.includes(t) : words.has(t);
    const hits = required.filter(match);
    const sameYear = dates.some(match);
    if (required.length && !hits.length && (strict || sameYear)) continue;
    const score = hits.length * 3 + hits.filter(t => title.includes(t)).length + Number(sameYear);
    const id = sourceIdentity(source);
    if (!best.has(id) || score > best.get(id).score) best.set(id, { source, score });
  }
  const ranked = [...best.values()].sort((a, b) => b.score - a.score);
  return ranked.filter(r => !ranked[0].score || r.score).map(r => r.source);
}

export function webRows(query, sources) {
  return { results: rankSources(query, sources).slice(0, 5).map(s => ({
    title: s.title ?? s.url, url: s.url, snippet: s.snippet ?? s.summary ?? '',
  })) };
}
