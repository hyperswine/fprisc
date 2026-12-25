// The websocket half of tests/sol-checks/sol-live.sol for sol/examples/live-counter.sol:
// every count the page showed, in order. A frame the codec refuses moves nothing,
// so it leaves no count of its own.
import { open, run, until } from './page.mjs';
run(async (port) => {
  const page = open(port);
  await until(() => page.seen.length > 0, 'the first page');
  page.send('=["Bump",5]');
  page.send('=["Nope"]');
  page.send('=["Bump",10]');
  await until(() => /Count 15\b/.test(page.text), 'count 15');
  page.send('=["Reset"]');
  await until(() => /Count 0\b/.test(page.text), 'count 0');
  return page.seen.map((t) => /Count (\d+)/.exec(t)[1]).join(' ');
});
