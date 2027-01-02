// The websocket half of tests/sol-checks/sol-live.sol for tests/mvu/liveparts.fpr.
// It answers a transcript of what the pages saw, free of ports and times, so the
// same transcript is wanted of both servers.
import { open, pause, run, until } from './page.mjs';
run(async (port) => {
  const log = [];
  const say = (line) => log.push(line);
  const step = async (cond, what) => {
    try { await until(cond, what); } catch (e) { throw new Error(`${e.message}, after:\n${log.join('\n')}`); }
  };
  const get = async (path) => {
    const r = await fetch(`http://127.0.0.1:${port}${path}`);
    const body = await r.text();
    say(`GET ${path}: ${r.status} ${r.headers.get('content-type')}, ${/<title>(.*?)<\/title>/.exec(body)?.[1]}, ${/at (\S+);/.exec(body.replace(/<style[^]*?<\/style>/g, '').replace(/<[^>]*>/g, ''))?.[1]}`);
  };
  // an address is a page of its own, with a title and a status
  await get('/'); await get('/first'); await get('/first?q=1'); await get('/first?'); await get('/missing/here');

  // a session starts at the address its page was opened at
  const a = open(port, '&url=' + encodeURIComponent('/first?q=1'));
  await step(() => a.title !== '' && a.others.length > 0, 'a joins');
  say(`a: ${a.text}`); say(`a's title: ${a.title}`); say(`a's mirror: ${JSON.stringify(a.others.shift())}`);
  const b = open(port);
  await step(() => b.title !== '' && b.others.length > 0 && /2 here/.test(a.text), 'b joins');
  say(`b: ${b.text}`); say(`b's title: ${b.title}`);
  b.others.shift();

  // commands to one page, and to all of them
  a.send('=["Jump","/away"]');
  await step(() => a.others.length === 1, 'a is sent away'); say(`a got ${JSON.stringify(a.others.shift())}`);
  a.send('=["Shout",0,"to everyone"]');
  await step(() => a.others.length === 1 && b.others.length === 1, 'both hear it');
  say(`a got ${JSON.stringify(a.others.shift())}`); say(`b got ${JSON.stringify(b.others.shift())}`);
  a.send('=["Shout",2,"to b"]'); a.send('=["Draft","typed"]');
  await step(() => a.others.length === 1 && b.others.length === 1, 'one each');
  say(`a got ${JSON.stringify(a.others.shift())}`); say(`b got ${JSON.stringify(b.others.shift())}`);
  // a visit moves the page's address, and its route follows as its own message
  a.send('=["Walk",2,"/second"]');
  await step(() => b.others.length === 1 && b.title === 'at /second', 'b is walked on');
  say(`b got ${JSON.stringify(b.others.shift())}, then: ${b.text}`);
  a.send('=["Walk",0,"/third?x=1"]');
  await step(() => a.title === 'at /third?x=1' && b.title === 'at /third?x=1' && a.others.length === 1 && b.others.length === 1, 'both are walked on');
  say(`both got ${JSON.stringify([a.others.shift(), b.others.shift()])}`);
  // back and forward: the page says where it is
  a.ws.send(JSON.stringify({ nav: '/back' }));
  await step(() => a.title === 'at /back', 'a goes back'); say(`a's title: ${a.title}`);

  // work off the turn, and what comes back of it
  const heard = (line) => step(() => a.text.includes(line), line).then(() => say(line));
  a.send('=["Ask"]'); await heard('asked');
  a.send(`=["Fetch","http://127.0.0.1:${port}/served"]`); await heard('200 True');
  a.send('=["Forget"]'); a.send('=["Race"]'); await heard('second');
  await pause(200);
  if (/first|never/.test(a.text.replace('/first', ''))) throw new Error(`an answer that was replaced arrived: ${a.text}`);
  a.send('=["Save","kept"]'); await heard('saved not saved');
  a.send('=["Clock"]');
  await step(() => /spans 1/.test(a.text), 'the clock');
  { const now = +/now (\d+)/.exec(a.text)[1], off = Math.abs(now - Date.now() / 1000);
    if (off > 5) throw new Error(`the server's clock is ${off} s off`); }
  // the page's own state, as the page's script sends it; then a frame no codec knows
  a.send('*["Mirror"]', '["seen"]'); await heard('mirrored seen');
  a.send('=["Nope"]'); await heard('refused 1');
  // a burst inside one window of a throttled field
  for (let i = 0; i < 20; i++) a.send('=["Count"]');
  await step(() => /count 20\b/.test(a.text) && /count 20\b/.test(b.text), 'twenty'); say('counted to 20');
  await pause(600);
  a.send('=["Count"]');
  await step(() => /count 21\b/.test(b.text), 'one more');
  // every frame a page sent is acknowledged by its number, whether it changed
  // what the page shows, changed nothing, or was refused
  await step(() => a.done === a.posted && b.done === b.posted, `acknowledgements: a ${a.done} of ${a.posted}, b ${b.done} of ${b.posted}`);
  say(`acknowledged: a ${a.done}, b ${b.done}`);
  b.ws.close();
  await step(() => /1 here/.test(a.text), 'b leaves');
  say(`a: ${a.text.replace(/now \d+/, 'now N')}`);
  a.send('=["Stop"]');
  await step(() => a.closed !== 0, 'the server stops');
  return log.join('\n');
});
