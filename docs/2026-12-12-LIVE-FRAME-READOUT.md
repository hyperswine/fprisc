# std/live's frame readout times every frame (12 December)

Record of work. Branch `livejs-frame-timing`.

## What changed

std/live's browser runtime (`std/livejs`) has always written a timing into
the element whose id is `lv-wire`, when a page has one. Until now it stopped
its clock only at a **slot patch** (the frame that carries just the dynamic
values that changed). A route, a search or a sort usually changes the page's
markup, so its frame is a **structural patch** or the **whole page**, and the
clock ran on until some later slot patch, which it then timed. The
fpr-video-platform's Diagnostics panel dropped the readout for that reason.

Now:

- Every frame that renders stops the clock: slot patch, structural patch
  (protocol 2 or 3 splices) and whole page. Frames that do not render (`url`,
  `title`, `sync`, `emit`) leave it running.
- The clock starts at every send: a message (`send`), a route (`go`) and the
  mirrored fields (`flush`).
- The readout says what the frame was, its size in UTF-8 bytes (measured with
  `TextEncoder`, and only when the page has the element), and the time:

  ```
  structural patch · 32104 B · 41.3 ms after the page sent
  slot patch · 2 slots · 92 B · 12.1 ms after the page sent
  slot patch · 1 slot · 80 B · pushed by the server
  ```

  "pushed by the server" is a frame that came with nothing sent since the
  last one, such as another session's change.
- `std/livejs` exports `wire : G.Attr` (and `wireId`) for an app to put the
  readout on a node, beside the existing `link` for the connection state. The
  runtime writes the readout after `build`, so a structural patch that
  replaces the node still shows the new reading.

## Its limit

The wire has no acknowledgements: a frame does not say which send it answers.
The clock is the time from the **latest** send to the **first** rendering
frame after it. So a frame still in flight from an earlier send, arriving
after a later one, is credited to the later send (and reads short), and the
later send's own frame then reads as "pushed by the server". The common case,
the mirrored fields flushed just before a message, is not affected: both go
out in the same task, microseconds apart.

Making it exact needs a sequence number on sends that the server echoes on the
frame it renders for them: a wire protocol change, left for when an app needs
it.

## Checks

- `tests/check_live_patch.cjs`: a new readout check (every kind stops the
  clock, bytes are UTF-8, a push is marked). The check's generated client also
  gained its `profile extbase.` line, which it had lacked since the std layer
  gate, so it had not been running.
- Passed unchanged: `check_live_routes`, `check_live_dom`, `check_client_state`
  (1 and 4 harts), `check_live_media`, and the `sol-live` Sol check.
- `check_live_metrics` fails at its `bad-sum` case, expecting an Int overflow
  that exact Int no longer has. That case is a native program's statistics,
  before any browser code, and does not involve std/livejs.
