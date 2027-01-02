// A page of a std/live server without a browser: what std/livejs keeps of one,
// and how each frame changes it. The clients beside this file are written on it.
//
// Intent: the same client must do for both servers (std/live.fpr and
// sol/lib/live.sol), so it applies every frame either may choose to send --
// a snapshot, changed slots, or a list of splices -- and counts which it saw.
export function open(port, query = '') {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?lv=3${query}`);
  const page = { ws, s: [], d: [], text: '', title: '', others: [], seen: [], closed: 0, posted: 0, done: 0,
                 kinds: { snapshot: 0, slots: 0, splices: 0 } };
  // every frame this page sends is counted, as std/livejs counts them: the
  // server acknowledges them by that number ({"done": n})
  const post = ws.send.bind(ws);
  ws.send = (text) => { page.posted++; post(text); };
  const splice = (arr, [at, n, ins]) => {
    if (at < 0 || n < 0 || at + n > arr.length) throw new Error(`splice ${at},${n} of ${arr.length}`);
    return arr.slice(0, at).concat(ins, arr.slice(at + n));
  };
  ws.onclose = (e) => { page.closed = e.code; };
  ws.onmessage = (e) => {
    const f = JSON.parse(e.data);
    if (f.p === 3) { page.kinds.splices++; page.s = f.s.reduce(splice, page.s); page.d = f.d.reduce(splice, page.d); }
    else if (f.p !== undefined) throw new Error(`protocol ${f.p} on a page that said 3`);
    else if (f.s) { page.kinds.snapshot++; page.s = f.s; page.d = f.d; }
    else if (f.d) { page.kinds.slots++; for (const i of Object.keys(f.d)) page.d[+i] = f.d[i]; }
    else if (typeof f.title === 'string') { page.title = f.title; return; }
    else if (typeof f.done === 'number') {
      if (f.done <= page.done || f.done > page.posted) throw new Error(`acknowledged ${f.done} after ${page.done}, of ${page.posted} sent`);
      page.done = f.done; return;
    }
    else { page.others.push(f); return; }
    if (page.s.length !== page.d.length + 1) throw new Error(`${page.s.length} statics, ${page.d.length} dynamics`);
    page.text = page.s.map((t, i) => t + (page.d[i] ?? '')).join('')
      .replace(/<style[^]*?<\/style>/g, '').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim();
    page.seen.push(page.text);
  };
  // a message as the page's script sends one: its wire form, and its argument
  page.send = (wire, arg = '') => ws.send(JSON.stringify({ msg: wire, arg }));
  return page;
}

export const pause = (ms) => new Promise((ok) => setTimeout(ok, ms));
export async function until(cond, what, ms = 8000) {
  for (const t0 = Date.now(); !cond(); await pause(10))
    if (Date.now() - t0 > ms) throw new Error('timeout: ' + what);
}
// run a client: print what it answers, or why it stopped
export function run(client) {
  client(process.argv[2]).then((said) => { console.log(said); process.exit(0); },
    (e) => { console.log('FAIL ' + e.message); process.exit(1); });
}
