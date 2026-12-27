// Sends a phone notification when several outlets start reporting the same story.
// Runs on GitHub after collect.ps1. The rule itself is in site/logic.js, shared with the app.
// NTFY_TOPIC is a repository secret: whoever knows it can read and send these notifications.
import { readFile, writeFile } from 'node:fs/promises';

const topic = (process.env.NTFY_TOPIC || '').trim(), site = process.env.SITE_URL || '', test = process.env.TEST_ALERT === 'true';
const read = f => readFile(new URL('../site/' + f, import.meta.url), 'utf8');
const { breaking } = await import('data:text/javascript;base64,' + Buffer.from(await read('logic.js')).toString('base64'));

async function send(message) {
  for (let attempt = 1; attempt <= 4; attempt++) {
    try {
      const r = await fetch('https://ntfy.sh/', { method: 'POST', body: JSON.stringify({ topic, ...message }), signal: AbortSignal.timeout(15000) });
      if (r.ok) return true;
      console.log(`Sending failed (${r.status}), attempt ${attempt}`);
      if (r.status < 500 && r.status !== 429) return false;
    } catch (e) { console.log(`Sending failed (${e.name}), attempt ${attempt}`) }
    if (attempt < 4) await new Promise(r => setTimeout(r, attempt * 10000));
  }
  return false;
}

if (test) {
  if (!topic) throw new Error('The NTFY_TOPIC secret is not set.');
  if (!await send({ title: 'U tijeku', message: 'Test: breaking news alerts are working.', click: site, tags: ['newspaper'] })) throw new Error('The test alert could not be sent.');
  console.log('Test alert sent.');
}

const data = JSON.parse(await read('news.json'));
// What was already announced is kept in the published site itself.
let sent = null, firstRun = false;
try {
  const r = await fetch(`${site}/alerts.json?x=${Date.now()}`, { signal: AbortSignal.timeout(15000) });
  if (r.status === 404) firstRun = true;
  else if (r.ok) sent = (await r.json()).sent;
} catch (e) { console.log('Earlier alerts could not be read: ' + e.name) }

const list = (sent || []).filter(s => data.updated - s.time < 86400);
const hour = Number(new Intl.DateTimeFormat('en-GB', { timeZone: 'Europe/Zagreb', hour: '2-digit', hourCycle: 'h23' }).format(data.updated * 1000));
for (const a of breaking(data, list, hour)) {
  console.log(`${a.region}, ${a.outlets} outlets: ${a.title}`);
  if (firstRun || !sent || !topic) { console.log('Noted without sending.'); list.push(a); continue }
  const hr = a.region === 'croatia';
  const ok = await send({
    title: hr ? `Najnovije: javlja ${a.outlets} izvora` : `Breaking: ${a.outlets} sources`,
    message: `${a.title} (${a.source})`, click: a.url, priority: 4
  });
  if (ok) list.push(a);   // otherwise the next update tries again
}
await writeFile(new URL('../site/alerts.json', import.meta.url), JSON.stringify({ sent: list }));
console.log(`${list.length} alerts in the last 24 hours.`);
