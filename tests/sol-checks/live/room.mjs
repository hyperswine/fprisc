// The websocket half of tests/sol-checks/sol-live.sol for examples/room.fpr: two
// pages (sessions), joined and left, a delayed message, a subscription, a frame
// the codec refuses, and Quit. The count goes on from whatever the store held.
import { open, pause, run, until } from './page.mjs';
run(async (port) => {
  const log = [];
  const count = (page) => +/Count (-?\d+)/.exec(page.text)[1];
  const ticks = (page) => +/(\d+) ticks/.exec(page.text)[1];
  const step = async (cond, what, said) => {
    try { await until(cond, what); } catch (e) { throw new Error(`${e.message}, after: ${log.join(', ')}`); }
    if (said) log.push(said);
  };
  const a = open(port);
  await step(() => /session 1; 1 online/.test(a.text), 'a joins', 'a joined');
  const start = count(a);
  const b = open(port);
  await step(() => /session 2; 2 online/.test(b.text), 'b joins');
  await step(() => /session 1; 2 online.*session 2 came in/.test(a.text), 'a sees b', 'a sees 2 online');
  a.send('=["Bump",5]');
  await step(() => count(b) === start + 5, 'bump reaches b', '5 more on b');
  a.send('=["Later"]');
  await step(() => count(a) === start + 105, 'later', '100 more later');
  a.send('=["Toggle"]');
  await step(() => ticks(a) >= 2, 'ticks', 'ticker ticks');
  a.send('=["Toggle"]');
  await step(() => !/stop ticking/.test(a.text), 'the ticker stops');
  const n = ticks(a);
  await pause(800);
  if (ticks(a) !== n) throw new Error('ticks went on after the subscription ended');
  log.push('ticker stopped');
  a.send('=["Nope"]');
  b.ws.close();
  await step(() => /session 1; 1 online.*session 2 left/.test(a.text), 'b leaves', 'a sees 1 online');
  a.send('=["Stop"]');
  await step(() => a.closed !== 0, 'the server stops', 'the server stopped');
  const kinds = Object.entries(a.kinds).filter(([, n]) => n > 0).map(([kind]) => kind);
  return `${start}: ${log.join(', ')}; ${kinds.join(', ')}`;
});
