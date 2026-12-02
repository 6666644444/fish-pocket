import { useEffect, useMemo, useRef, useState } from 'react';
import './style.css';
import { locale, t, weekStart } from './i18n.js';

const KEY = 'diary.v1';
const MOODS = ['#FFB020', '#6CC655', '#4FB3E8', '#8F86E3', '#EE6F6A'];

const iso = (date) => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
const parse = (text) => {
  const [y, m, d] = text.split('-').map(Number);
  return new Date(y, m - 1, d);
};
const shift = (key, days) => {
  const date = parse(key);
  date.setDate(date.getDate() + days);
  return iso(date);
};
const todayKey = () => iso(new Date());

const dayMonth = new Intl.DateTimeFormat(locale, { month: 'long', day: 'numeric' });
const weekday = new Intl.DateTimeFormat(locale, { weekday: 'long' });
const shortWeekday = new Intl.DateTimeFormat(locale, { weekday: 'short' });
const narrowWeekday = new Intl.DateTimeFormat(locale, { weekday: 'narrow' });
const monthTitle = new Intl.DateTimeFormat(locale, { year: 'numeric', month: 'long' });
const monthOnly = new Intl.DateTimeFormat(locale, { month: 'long' });
const fullDate = new Intl.DateTimeFormat(locale, { year: 'numeric', month: 'long', day: 'numeric', weekday: 'long' });

// Characters in Chinese, Japanese and Korean count one each; elsewhere, words.
const WIDE = /[぀-ヿ㐀-鿿豈-﫿가-힯]/g;
const countWords = (text) => (text.match(WIDE) || []).length + (text.replace(WIDE, ' ').match(/[\p{L}\p{N}][\p{L}\p{N}'’-]*/gu) || []).length;

function load() {
  try {
    const saved = JSON.parse(localStorage.getItem(KEY));
    if (saved && saved.entries && typeof saved.entries === 'object') {
      const entries = {};
      for (const [key, entry] of Object.entries(saved.entries)) {
        if (!/^\d{4}-\d{2}-\d{2}$/.test(key) || !entry) continue;
        const mood = Number.isInteger(entry.mood) && entry.mood >= 0 && entry.mood < MOODS.length ? entry.mood : null;
        const text = typeof entry.text === 'string' ? entry.text : '';
        if (text.trim() || mood != null) entries[key] = { mood, text, updated: entry.updated || 0 };
      }
      return { entries };
    }
  } catch {}
  return { entries: {} };
}

/// The date rolls over at midnight and when the app comes back the next morning.
function useToday() {
  const [today, setToday] = useState(todayKey);
  useEffect(() => {
    const check = () => setToday(todayKey());
    const timer = setInterval(check, 30000);
    document.addEventListener('visibilitychange', check);
    return () => {
      clearInterval(timer);
      document.removeEventListener('visibilitychange', check);
    };
  }, []);
  return today;
}

/// The day's prompt: the same all day, a different one tomorrow.
const promptFor = (key, turn = 0) => {
  const [y, m, d] = key.split('-').map(Number);
  return t.prompts[(y * 372 + m * 31 + d + turn) % t.prompts.length];
};

export default function App() {
  const [data, setData] = useState(load);
  const today = useToday();
  const [month, setMonth] = useState(() => today.slice(0, 7));
  const [writing, setWriting] = useState(null);
  const [query, setQuery] = useState('');

  useEffect(() => {
    localStorage.setItem(KEY, JSON.stringify(data));
  }, [data]);

  const entries = data.entries;
  const keys = useMemo(() => Object.keys(entries).sort().reverse(), [entries]);

  const update = (key, change) => {
    setData((current) => {
      const before = current.entries[key] || { mood: null, text: '' };
      const entry = { ...before, ...change, updated: Date.now() };
      const next = { ...current.entries };
      if (entry.text.trim() || entry.mood != null) next[key] = entry;
      else delete next[key];
      return { entries: next };
    });
  };
  const remove = (key) => {
    setData((current) => {
      const next = { ...current.entries };
      delete next[key];
      return { entries: next };
    });
  };

  const stats = useMemo(() => {
    let streak = 0;
    for (let key = entries[today] ? today : shift(today, -1); entries[key]; key = shift(key, -1)) streak++;
    const thisMonth = keys.filter((key) => key.startsWith(today.slice(0, 7))).length;
    const words = keys.reduce((sum, key) => sum + countWords(entries[key].text), 0);
    return { streak, thisMonth, words };
  }, [entries, keys, today]);

  // A day worth looking back on: a year, a month or a week ago, whichever was written.
  const memory = useMemo(() => {
    const now = parse(today);
    const yearAgo = iso(new Date(now.getFullYear() - 1, now.getMonth(), now.getDate()));
    const monthAgo = iso(new Date(now.getFullYear(), now.getMonth() - 1, now.getDate()));
    const found = [['year', yearAgo], ['month', monthAgo], ['week', shift(today, -7)]].find(([, key]) => entries[key]?.text.trim());
    return found && { label: t.earlier[found[0]], key: found[1] };
  }, [entries, today]);

  const open = (key) => setWriting(key);

  return (
    <main className="page">
      <Cover entry={entries[today]} today={today} onOpen={() => open(today)} />

      <div className="stats">
        <Stat label={t.streak} value={stats.streak} unit={t.unitDays} />
        <Stat label={t.thisMonth} value={stats.thisMonth} unit={t.unitEntries} />
        <Stat label={t.words} value={stats.words} unit={t.unitWords} />
      </div>

      {memory && (
        <button className="memory" onClick={() => open(memory.key)}>
          <span className="memory-label">{memory.label}</span>
          <span className="memory-body">
            {entries[memory.key].mood != null && <Face mood={entries[memory.key].mood} size={26} />}
            <span>{excerpt(entries[memory.key].text, 70)}</span>
          </span>
        </button>
      )}

      <Calendar month={month} setMonth={setMonth} entries={entries} today={today} onOpen={open} />

      <Entries keys={keys} entries={entries} today={today} query={query} setQuery={setQuery} onOpen={open} />

      {writing && (
        <Writer
          key={writing}
          date={writing}
          today={today}
          entry={entries[writing]}
          onChange={(change) => update(writing, change)}
          onRemove={() => remove(writing)}
          onClose={() => setWriting(null)}
        />
      )}
    </main>
  );
}

const excerpt = (text, length) => {
  const flat = text.trim().replace(/\s+/g, ' ');
  return flat.length > length ? `${flat.slice(0, length)}…` : flat;
};

/// A face for each mood, drawn, so it looks the same on every phone and in every language.
function Face({ mood, size = 32, ghost }) {
  const mouths = [
    'M10 18.5c1.6 3.6 10.4 3.6 12 0', // a wide open smile
    'M10.5 19c2.2 2.4 8.8 2.4 11 0',
    'M11 20h10',
    'M11 21.2c2.2-1.8 7.8-1.8 10 0',
    'M10.5 22.2c2.6-3 8.4-3 11 0',
  ];
  const color = MOODS[mood];
  return (
    <svg className={`face${ghost ? ' ghost' : ''}`} viewBox="0 0 32 32" width={size} height={size} aria-hidden="true" style={{ '--mood': color }}>
      <circle cx="16" cy="16" r="15" className="face-skin" />
      {mood === 0 ? (
        <path d="M9.5 13.2q2-2.4 4 0M18.5 13.2q2-2.4 4 0" className="face-line" />
      ) : (
        <>
          <circle cx="11.5" cy="13" r="1.7" className="face-eye" />
          <circle cx="20.5" cy="13" r="1.7" className="face-eye" />
        </>
      )}
      {mood === 4 && <path d="M9 10.2l3.6-1.2M23 10.2l-3.6-1.2" className="face-line thin" />}
      {mood === 0 ? <path d={`${mouths[0]}z`} className="face-mouth" /> : <path d={mouths[mood]} className="face-line" />}
      {mood <= 1 && (
        <>
          <circle cx="8" cy="18" r="2" className="face-cheek" />
          <circle cx="24" cy="18" r="2" className="face-cheek" />
        </>
      )}
    </svg>
  );
}

/// Today, large, like the page of a desk calendar: what was written, or an invitation to.
function Cover({ entry, today, onOpen }) {
  const date = parse(today);
  const written = entry && entry.text.trim();
  return (
    <button className={`cover${entry ? ' written' : ''}`} onClick={onOpen} style={entry?.mood != null ? { '--mood': MOODS[entry.mood] } : undefined}>
      <span className="cover-date">
        <b>{date.getDate()}</b>
        <span>
          <i>{monthOnly.format(date)}</i>
          <i>{weekday.format(date)}</i>
        </span>
        {entry?.mood != null && <Face mood={entry.mood} size={44} />}
      </span>
      {written ? (
        <span className="cover-text">{excerpt(entry.text, 120)}</span>
      ) : (
        <span className="cover-ask">
          <strong>{t.howWasToday}</strong>
          <span>{promptFor(today)}</span>
        </span>
      )}
      <span className="cover-action">
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 20h4L19 9a2.8 2.8 0 0 0-4-4L4 16v4z" fill="none" stroke="currentColor" strokeWidth="2" strokeLinejoin="round" /></svg>
        {written ? t.keepWriting : t.writeToday}
      </span>
    </button>
  );
}

function Stat({ label, value, unit }) {
  return (
    <div className="stat">
      <b>{value.toLocaleString(locale)}{unit && <i>{unit}</i>}</b>
      <span>{label}</span>
    </div>
  );
}

/// A month: each day written is a dot in its mood's colour. Tap a day to read or write it.
function Calendar({ month, setMonth, entries, today, onOpen }) {
  const [year, m] = month.split('-').map(Number);
  const first = new Date(year, m - 1, 1);
  const lead = (first.getDay() - weekStart + 7) % 7;
  const length = new Date(year, m, 0).getDate();
  const cells = [...Array(lead).fill(null), ...Array.from({ length }, (_, n) => iso(new Date(year, m - 1, n + 1)))];
  const go = (step) => setMonth(iso(new Date(year, m - 1 + step, 1)).slice(0, 7));
  const thisMonth = today.slice(0, 7);
  return (
    <section className="calendar">
      <header>
        <h2>{monthTitle.format(first)}</h2>
        {month !== thisMonth && <button className="calendar-today" onClick={() => setMonth(thisMonth)}>{t.backToday}</button>}
        <button className="calendar-step" onClick={() => go(-1)} aria-label={t.prevMonth}>
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M15 5l-7 7 7 7" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" /></svg>
        </button>
        <button className="calendar-step" onClick={() => go(1)} disabled={month >= thisMonth} aria-label={t.nextMonth}>
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 5l7 7-7 7" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" /></svg>
        </button>
      </header>
      <div className="calendar-grid" key={month}>
        {Array.from({ length: 7 }, (_, n) => (
          <span key={`h${n}`} className="calendar-weekday">{narrowWeekday.format(new Date(2023, 0, 1 + ((n + weekStart) % 7)))}</span>
        ))}
        {cells.map((key, n) => {
          if (!key) return <span key={`e${n}`} />;
          const entry = entries[key];
          const future = key > today;
          return (
            <button
              key={key}
              className={`calendar-day${entry ? ' written' : ''}${key === today ? ' today' : ''}`}
              style={entry ? { '--mood': entry.mood != null ? MOODS[entry.mood] : 'var(--accent)' } : undefined}
              disabled={future}
              onClick={() => onOpen(key)}
              aria-label={fullDate.format(parse(key))}
            >
              {parse(key).getDate()}
            </button>
          );
        })}
      </div>
    </section>
  );
}

/// Every entry, newest first, under its month. Searching narrows them to the ones that say it.
function Entries({ keys, entries, today, query, setQuery, onOpen }) {
  const needle = query.trim().toLowerCase();
  const shown = needle ? keys.filter((key) => entries[key].text.toLowerCase().includes(needle)) : keys;
  const groups = [];
  for (const key of shown) {
    const month = key.slice(0, 7);
    if (groups.at(-1)?.month !== month) groups.push({ month, keys: [] });
    groups.at(-1).keys.push(key);
  }
  if (!keys.length) return <p className="entries-empty">{t.empty}</p>;
  return (
    <section className="entries">
      <label className="search">
        <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="11" cy="11" r="6.5" fill="none" stroke="currentColor" strokeWidth="2.2" /><path d="M16 16l4.5 4.5" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round" /></svg>
        <input type="search" value={query} onChange={(e) => setQuery(e.target.value)} placeholder={t.search} enterKeyHint="search" />
        {needle && <span className="search-count">{t.results(shown.length)}</span>}
      </label>
      {needle && !shown.length && <p className="entries-empty">{t.noResults(query.trim())}</p>}
      {groups.map((group) => (
        <div key={group.month} className="entries-month">
          <h3>{group.month.slice(0, 4) === today.slice(0, 4) ? monthOnly.format(parse(`${group.month}-01`)) : monthTitle.format(parse(`${group.month}-01`))}</h3>
          <ul>
            {group.keys.map((key) => (
              <li key={key}>
                <EntryRow date={key} entry={entries[key]} today={today} needle={needle} onOpen={() => onOpen(key)} />
              </li>
            ))}
          </ul>
        </div>
      ))}
    </section>
  );
}

function EntryRow({ date, entry, today, needle, onOpen }) {
  const day = parse(date);
  const label = date === today ? t.today : date === shift(today, -1) ? t.yesterday : shortWeekday.format(day);
  const text = entry.text.trim().replace(/\s+/g, ' ');
  // Searching: the words around the first match, with the match marked.
  let body = excerpt(text, 80);
  if (needle) {
    const at = text.toLowerCase().indexOf(needle);
    const start = Math.max(0, at - 18);
    const piece = `${start > 0 ? '…' : ''}${text.slice(start, start + 80)}${start + 80 < text.length ? '…' : ''}`;
    const hit = piece.toLowerCase().indexOf(needle);
    body = (
      <>
        {piece.slice(0, hit)}
        <mark>{piece.slice(hit, hit + needle.length)}</mark>
        {piece.slice(hit + needle.length)}
      </>
    );
  }
  return (
    <button className="entry" onClick={onOpen} style={{ '--mood': entry.mood != null ? MOODS[entry.mood] : 'var(--accent)' }}>
      <span className="entry-date">
        <b>{day.getDate()}</b>
        <i>{label}</i>
      </span>
      <span className="entry-body">
        {text ? <span className="entry-text">{body}</span> : <span className="entry-text quiet">{t.moods[entry.mood]}</span>}
        <span className="entry-meta">
          {entry.mood != null && <Face mood={entry.mood} size={18} />}
          {text && t.wordCount(countWords(text))}
        </span>
      </span>
    </button>
  );
}

/// A day's page: its mood, and the writing, kept as it is typed.
function Writer({ date, today, entry, onChange, onRemove, onClose }) {
  const [shown, setShown] = useState(false);
  const [turn, setTurn] = useState(0);
  const [status, setStatus] = useState(null);
  const [sure, setSure] = useState(false);
  const area = useRef(null);
  const text = entry?.text || '';
  const mood = entry?.mood ?? null;

  useEffect(() => {
    const frame = requestAnimationFrame(() => setShown(true));
    return () => cancelAnimationFrame(frame);
  }, []);
  useEffect(() => {
    if (!sure) return;
    const timer = setTimeout(() => setSure(false), 3000);
    return () => clearTimeout(timer);
  }, [sure]);
  // The page grows with the writing, so the whole sheet scrolls as one.
  useEffect(() => {
    const field = area.current;
    if (!field) return;
    field.style.height = 'auto';
    field.style.height = `${Math.max(field.scrollHeight, 240)}px`;
  }, [text]);
  useEffect(() => {
    if (status !== 'saving') return;
    const timer = setTimeout(() => setStatus('saved'), 600);
    return () => clearTimeout(timer);
  }, [status, text]);

  const leave = (then) => {
    setShown(false);
    setTimeout(then, 280);
  };
  const close = () => leave(onClose);
  const write = (value) => {
    onChange({ text: value });
    setStatus('saving');
  };

  const day = parse(date);
  const label = date === today ? t.today : date === shift(today, -1) ? t.yesterday : '';
  const words = countWords(text);

  return (
    <div className={`writer-backdrop${shown ? ' shown' : ''}`}>
      <div className="writer" style={mood != null ? { '--mood': MOODS[mood] } : undefined}>
        <header className="writer-bar">
          <button className="writer-close" onClick={close} aria-label={t.done}>
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 9l6 6 6-6" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" /></svg>
          </button>
          <span className="writer-status">
            {status === 'saving' ? t.saving : status === 'saved' ? t.saved : ''}
          </span>
          <button className="writer-done" onClick={close}>{t.done}</button>
        </header>

        <div className="writer-page">
          <div className="writer-date">
            <b>{day.getDate()}</b>
            <span>
              <i>{label || weekday.format(day)}</i>
              <i>{monthTitle.format(day)}{label ? ` · ${weekday.format(day)}` : ''}</i>
            </span>
          </div>

          <div className="moods" role="radiogroup" aria-label={t.mood}>
            {MOODS.map((_, n) => (
              <button
                key={n}
                role="radio"
                aria-checked={mood === n}
                className={mood === n ? 'on' : ''}
                onClick={() => onChange({ mood: mood === n ? null : n })}
              >
                <Face mood={n} size={40} ghost={mood != null && mood !== n} />
                <span>{t.moods[n]}</span>
              </button>
            ))}
          </div>

          {!text.trim() && (
            <button className="prompt" onClick={() => setTurn((n) => n + 1)}>
              <span>{t.promptLabel}</span>
              <strong key={turn}>{promptFor(date, turn)}</strong>
              <i>
                <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20 12a8 8 0 1 1-2.4-5.7M20 4v4.5h-4.5" fill="none" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round" strokeLinejoin="round" /></svg>
                {t.another}
              </i>
            </button>
          )}

          <textarea
            ref={area}
            className="writer-text"
            value={text}
            onChange={(e) => write(e.target.value)}
            placeholder={t.placeholder}
            aria-label={fullDate.format(day)}
          />

          <footer className="writer-foot">
            <span>{t.wordCount(words)}</span>
            {entry && (
              <button
                className={`remove${sure ? ' sure' : ''}`}
                onClick={() => {
                  if (!sure) return setSure(true);
                  onRemove();
                  close();
                }}
              >
                {sure ? t.removeSure : t.remove}
              </button>
            )}
          </footer>
        </div>
      </div>
    </div>
  );
}
