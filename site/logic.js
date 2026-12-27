// Story matching and the breaking-news rule. Used by the app and by collector/alerts.mjs.

/* ---------- grouping: the same event reported by several outlets ---------- */
const STOP = new Set(('anti the and for with from that this has have had was were are will his her its their they you your who what when where why how not but over after before into out about more than new says said say can could would may amid as at by in of on to is be it an or up us live updates video ' +
  'koji koja koje kako sto sta samo jos nije nisu smo ste ali ili vec bio bila bilo biti sve svi ovo ova ovaj taj toj tko gdje kada zasto zbog nakon prije kod pod nad pri bez protiv iz na se je su da ne od do za ce uz sam ima imaju video foto uzivo evo ovako danas').split(' '));
export const plain = s => [...new Set(s.normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/đ/gi, 'd').toLowerCase()
  .replace(/['’‘]s\b/g, '').match(/[a-z0-9]+/g) || [])];
export const words = s => plain(s).filter(w => (w.length > 2 || /\d\d/.test(w)) && !STOP.has(w));

/* Finds stories by word. Croatian endings change (Ukrajina, Ukrajini), so a final vowel is dropped;
   short words such as AI must match exactly. */
export function finder(text) {
  const q = plain(text).map(w => w.length > 4 ? w.replace(/[aeiou]$/, '') : w);
  return i => { i.all ??= plain(i.title + ' ' + i.text + ' ' + i.name); return q.length > 0 && q.every(x => i.all.some(w => x.length < 4 ? w === x : w.startsWith(x))) };
}

export function group(items, now) {
  const df = new Map();
  for (const i of items) {
    i.w = [...new Set(words(i.title).map(w => w.slice(0, i.lang === 'hr' ? 5 : 6)))];
    for (const w of i.w) df.set(w, (df.get(w) || 0) + 1);
  }
  const idf = w => Math.log(1 + items.length / df.get(w));
  for (const i of items) i.n = Math.sqrt(i.w.reduce((a, w) => a + idf(w) ** 2, 0)) || 1;
  const like = (a, b) => {
    const both = a.w.filter(w => b.w.includes(w));
    // Two shared words can be a stock phrase ("private equity"), so they count for less.
    return both.length < 2 ? 0 : both.reduce((s, w) => s + idf(w) ** 2, 0) / (a.n * b.n) * (both.length === 2 ? .7 : 1);
  };
  const out = [];
  for (const i of [...items].sort((a, b) => b.time - a.time)) {
    let best = null, top = 0;
    for (const g of out) {
      const s = g.items.map(x => like(i, x)), v = (Math.max(...s) + s.reduce((a, b) => a + b, 0) / s.length) / 2;
      if (v > top) { top = v; best = g }
    }
    if (top >= .27) best.items.push(i); else out.push({ items: [i] });
  }
  for (const g of out) {
    const per = new Map();
    for (const i of g.items) {
      const place = i.ordered ? Math.max(0, 1 - (i.pos - 1) / 10) : 0;
      const v = (1 + place) * Math.exp(-(now - i.time) / 3600 / 14);
      per.set(i.source, Math.max(per.get(i.source) || 0, v));
    }
    g.score = [...per.values()].reduce((a, b) => a + b, 0);
    const day = new Map();   // for the summary: how many outlets ran it in the last 24 hours
    for (const i of g.items) if (now - i.time < 86400) day.set(i.source, Math.max(day.get(i.source) || 0, Math.exp(-(now - i.time) / 3600 / 30)));
    g.day = [...day.values()].reduce((a, b) => a + b, 0);
    g.all = g.items;
    g.time = Math.max(...g.items.map(i => i.time));
    const rate = i => (i.image ? 1 : 0) + (i.text ? .6 : 0) - (now - i.time) / 3600 / 12;
    g.items.sort((a, b) => rate(b) - rate(a));
    const seen = new Set();
    g.items = g.items.filter(i => !seen.has(i.source) && seen.add(i.source));
    g.main = g.items[0]; g.region = g.main.region;
  }
  return out;
}

/* ---------- breaking news ----------
   A story is breaking when several outlets start reporting it within a few hours.
   `sent` lists earlier alerts, so the same event is not announced twice. */
export const RULE = { hours: 3, world: 3, croatia: 5, night: 6, perDay: 6, repeatHours: 12 };

export function breaking(data, sent, hour, rule = RULE) {
  const now = data.updated, by = Object.fromEntries(data.sources.map(s => [s.id, s])), out = [];
  const recent = sent.filter(s => now - s.time < 86400);
  const night = hour >= 23 || hour < 7;   // at night only the very biggest stories
  const span = hour === 7 ? Math.max(9, rule.hours) : rule.hours;   // the first updates of the day catch up on the night
  for (const region of ['world', 'croatia']) {
    const items = data.items.filter(i => by[i.source]?.region === region && now - i.time < 86400 && i.time <= now)
      .map(i => ({ ...i, name: by[i.source].name, region, lang: by[i.source].lang, ordered: by[i.source].ordered }));
    const need = night ? Math.max(rule.night, rule[region]) : rule[region];
    const found = group(items, now).map(g => {
      const first = new Map();   // when each outlet first reported it
      for (const i of g.all) first.set(i.source, Math.min(first.get(i.source) ?? Infinity, i.time));
      const count = new Map();
      for (const i of g.all) for (const w of i.w) count.set(w, (count.get(w) || 0) + 1);
      const key = [...count].filter(([, n]) => n > 1).map(([w]) => w);
      const fresh = [...first.values()].filter(t => now - t <= span * 3600).length;
      return { g, key, fresh, outlets: first.size };
    }).filter(x => x.fresh >= need).sort((a, b) => b.fresh - a.fresh || b.g.score - a.g.score);
    for (const x of found) {
      const told = recent.concat(out).some(s => s.region === region && now - s.time < rule.repeatHours * 3600
        && s.words.filter(w => x.key.includes(w)).length >= 2);
      if (told) continue;
      if (recent.length + out.length >= rule.perDay) break;
      // The headline that names most of what the outlets agree on, with a direct link when there is one
      const best = [...x.g.items].sort((a, b) => hits(b, x.key) - hits(a, x.key) || (a.url.includes('news.google.com') ? 1 : 0) - (b.url.includes('news.google.com') ? 1 : 0))[0];
      out.push({ time: now, region, words: x.key, outlets: x.outlets, title: best.title, url: best.url, source: best.name });
      break;   // at most one per region in each update
    }
  }
  return out;
}
const hits = (i, key) => i.w.filter(w => key.includes(w)).length;
