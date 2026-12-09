# The video platform on std/live and std/ui (10 December 2026)

Kind: proposal, draft 1. Nothing here is built. It answers the owner's question: what would have to change
for the video platform ([hyperswine/fpr-video-platform](https://github.com/hyperswine/fpr-video-platform),
served at video.cswine.cloud) to be written like the other apps, in FP-RISC on std/live and std/ui, with
no web code in the application. "No web code" here means no HTML, CSS or JavaScript in any form,
`std/javascript` syntax values included.

The short answer: the application change is small, and most of the work is in std. std has no way today to
show a video, drive Media Source Extensions or fetch hash-checked objects, so the browser half of the
player has to move into std, where any application can use it by configuration.

References are to fprisc `main` at `4891bd72` and to fpr-video-platform at `560391b`. The design being
changed is [the video platform proposal](2026-12-01-VIDEO-PLATFORM-PROPOSAL.md) (draft 1).

## 1. Where the web code is now

The server side is FP-RISC already. The web code is in three files:

| File | Lines | What it is |
|---|---|---|
| `src/pages.fpr` | 122 | The index and the watch page as HTML strings: the `<video>`, the control bar, a `<noscript>` MP4, and the state machine as JSON in a `<script>` element |
| `web/player.css` | 106 | The player's look |
| `web/player.js` | 748 | A twin of `src/abr.fpr` (lines 15-71), playlists (72-134), hash-checked fetches (135-177), the MSE engine (178-441), and the player: state machine driver, controls, keyboard and metrics (442-748) |

What stays:

- `src/store.fpr`, the object store.
- `src/origin.fpr`, the routes and the cache header table.
- `src/http1.fpr` and `src/serve.fpr`. std/http still writes `connection: close` on every response, which is
  why the origin has its own HTTP/1.1 (the gap list in the project's README).
- `src/mp4.fpr`, the init segment probe.
- `src/machine.fpr` and `src/abr.fpr`. These become the only definitions; today `web/player.js` carries a
  JavaScript twin of the ABR, which the browser check compares with the FP-RISC one on 516 cases. Under
  D1's recommendation `src/abr.fpr` keeps its rules but changes form (S5).
- `tools/ingest.sol`.

## 2. What std offers today

- **std/live** is a server-driven UI over a websocket, LiveView's way. One register owns the model, and each
  tab is a session whose writer ships changed dynamics.
  - It answers `/ws` and `/`, and 404 for anything else (`std/live.fpr:699-701`). `page` takes no request
    (`:703`), so the first render cannot know which URL was asked for.
  - `Navigate sid url` sends a session's browser somewhere (`:103`), as a full page load: the page sets
    `location.href` (`std/livejs.fpr:327`).
  - The configuration's `script` field (`:336`) adds client programs to the page.
- **std/ui** is layout in the application's own words. An application names no tag, class or CSS property,
  except through the `element` escape hatch (`std/ui.fpr:31`).
  - There is no image, video, slider or icon node.
  - std/view's background images are gradients and theme tokens (`std/view.fpr:296`). Its inputs are text
    inputs (`:42`).
- **std/view client state** is typed records that the page holds, with `setTo`, `showIf`, `step`, `toggle`,
  `bind` and `text`. `sendWith` carries their values to the server, and std/live's `SyncClientState` mirrors
  them (`std/view.fpr:15` onwards).
- **std/browser** has declarative DOM effects, including key listeners (`std/browser.fpr:103`), and a set of
  capabilities.
  - Its "media" capability (`:706`) shows each camera as an image whose source is a server route (a stream
    or snapshots). It reconnects with backoff, and is active only while the card is selected, the tab is
    visible and the session is live.
  - The Live metrics capability starts at `:818`.
- **std/clientcalc** is small pure expressions, evaluated natively (`evalInt`) or lowered to JavaScript with
  checked BigInt arithmetic (`std/clientcalc.fpr:1-4`).
  - Its integer lists have `Length`, `Sum`, `Maximum`, `At`, `Snoc`, `TakeLast` and `Sorted` (`:12-24`).
  - `IfInt` evaluates one branch on both sides.
  - There is no map or fold.
- **std/javascript** is structured JavaScript with deliberately no raw node (`std/javascript.fpr:1`).

The nearest precedent is the printer dashboard, and it is not free of web code either:

- Its H.264 camera player (`examples/printer-dashboard/videoplayer.fpr`, 234 lines) is a structured
  JavaScript program in the application.
- That player carries one raw HTML and CSS string (`:37`).
- It reaches the page through `script` (`examples/printer-host.fpr:189`).

Its FP-RISC gateway (`examples/printer-dashboard/gateway.fpr`) answers health and sign-in itself. It relays
everything else, `/ws` included, to private Live and camera services that run as actors in the same process.
No application is "pure" yet, so the video platform would be the first.

## 3. The application after the change

- The origin stays the front door. It serves `/o/`, `/v/` and `/health` itself, and the pages and `/ws` go to
  Live (decision D2 says how).
- The rest is a Live application:
  - **model:** the catalogue, read from the video pointers, and each session's watch state: the video, and
    the player state and rendition that the page reports.
  - **view:** std/ui pages. The index is a list of videos. The watch page has the title, std's video node,
    the controls and the links.
  - **update:** applies `src/machine.fpr` to the player events the page reports, for the model and the
    metrics.
  - `src/abr.fpr` gives the page its ABR for each video's ladder (D1).
- `web/` goes, `src/pages.fpr` becomes view functions, and the browser check's ABR comparison goes with the
  twin.

## 4. What std needs

**S1. Routing in std/live.**
- The first render and the session see the path and query, so `/watch/<id>` works as a link.
- Links inside the application change the session's page, with history, without loading a new document.
  §7.4 asks that moving between pages never reload the document, so that playback can continue.
  `Navigate`'s full page load does not meet that.
- A way to put other handlers in front of the page: either route handlers that take over the connection
  (as the session takes over `/ws`), or the gateway pattern (D2). The origin's serve loop must keep
  keep-alive and streamed bodies, so a route handler has to take the connection, not answer one request.

**S2. A video node and an image node in std/ui and std/view.**
- **Attributes:** the poster (an object URL), the aspect ratio and fit, preload, text tracks (WebVTT, for the
  captions in the draft amendment named in section 6), and the muted and autoplay policy.
- **A declared client record** (say `@Player`) that the client keeps current from the media element's events:
  state, position, duration, buffered, rendition, muted, volume, full screen and error. The controls bind to
  it, so an input is acknowledged on the page within §7.3's 50 ms without a trip to the server.
- **Without scripts,** the node renders the browser's own controls and the progressive MP4, which is today's
  `<noscript>` fallback (D6).
- **The image node** is for posters and thumbnails now, and the seek-preview sprite sheet of milestone 2.

**S3. A playback engine in std.** This is structured JavaScript that std generates, configured by FP-RISC
values. It is the largest piece: a port of `web/player.js` lines 72-441 (playlists, fetching, the MSE
engine), plus the media handling in its player section (442-748).
- **The engine:** Media Source Extensions wherever they can play §4.1's format, through ManagedMediaSource
  where the browser has it, and the browser's own HLS only where they cannot.
  - This is the owner's decision of 10 December (the video repository's `docs/2026-12-10-MILESTONE-1.md`).
  - It went in with `8e81d1b` (`web/player.js:430-440`).
- **The manifest:** the HLS playlists as now, or a JSON form of the video pointer, which is JSON already.
- **Fetching:** every object fetched by its URL and checked against its name with WebCrypto SHA-256 before
  use (§4.3).
- **Buffering:** buffer targets ahead and behind, seeking (abort, remove, fetch again), end of stream, stall
  detection, and retries with backoff.
- **ABR:** the clientcalc expression that the application gives (S5), evaluated at each segment boundary.
- **Reports:** events go into the client record of S2 (locally, for the input budget). Messages go to the
  session through the application's codec: the state transitions the model needs, and each segment's
  measurements if D1 puts the ABR on the server.
- **Commands:** from the controls, play, pause, seek, mute and full screen; from the session, a rendition
  if D1 puts the ABR there.
- **The socket:** playback continues if the socket drops, because media is plain HTTP.
- **Tests:** like the dashboard's player, an export checked with `node --check`, and a Playwright check
  against a fixture store.

**S4. Controls in std/ui.**
- **A slider** bound to a client field, with `min`, `max` and `step` from values and a message on commit
  (seeking; volume).
- **Icon buttons:** play, pause, mute, unmute, full screen and exit, as a small icon set that std draws, not
  the application.
- **An overlay layer,** for the large play button over the video. std/view already has `Absolute`
  positioning and `AspectRatio`, so this is vocabulary in std/ui.
- **Full screen,** as a capability.
- **Keyboard shortcuts bound to client actions:** `k` and space toggle, the arrows seek. std/browser already
  has key listeners.
- **Time shown from client fields.** std/clientcalc has `PadZero`.

**S5. Where ABR runs (D1).** The loops in `src/abr.fpr` are bounded. The estimate reads at most the last five
samples, and the ladder is known when the page is rendered. So both placements work.
- **A, the server.** The engine reports each segment (bytes, time, buffer), the session runs `choose`, and
  the answer comes back by `Emit`. `src/abr.fpr` is unchanged.
  - Every decision waits for a round trip. The decisions that matter most come right after a seek or a
    stall, inside §7.3's 1.5 s seek budget.
  - Without the socket the engine cannot adapt. It would need a fallback rule of its own, which is a second
    definition.
- **B, the page, with std/clientcalc as it is.** `src/abr.fpr` builds the decision as a clientcalc
  expression for a given ladder.
  - The five-sample window unrolls through `At` and `IfInt`, keeping `estimate`'s 10^12 reciprocals.
    `viewportCap` and `fits` unroll over the ladder's rungs.
  - `choose` becomes `evalInt` of that expression. `tests/abr.fpr` and the trace replays then test exactly
    what the page runs.
  - std's engine takes the expression as its ABR and supplies the inputs by name: buffer, current
    rendition, viewport height, Save-Data and the samples. std has no ABR of its own.
  - Decisions are local and as fast as today's, with or without the socket.
- **Recommended: B.** It keeps one definition and today's timing. The cost is that `src/abr.fpr` becomes an
  expression builder, which reads less directly than the function it is now.

**S6. The state machine.** The table goes to the engine as a value, as the page's JSON does today, so there
is one definition. The engine applies it to what the viewer sees within 50 ms (button state, spinner). The
session is told the transitions it needs, for the model and the metrics.

**S7. Metric marks.** The engine records first frame, seek to playing frames, input acknowledgements and
stalls in a documented shape in std/browser's metrics. `tests/browser/playback.cjs` reads that shape instead
of `window.vpPlayer` and `window.vpMetrics`. §13's reports (opt-in, batched, sent on page hide) are the same
capability.

## 5. Decisions for the owner

- **D1. ABR on the server or in the page.** The recommendation is the page, as a clientcalc expression that
  `src/abr.fpr` builds (S5).
- **D2. How objects and pages share a port.** The options:
  1. std/live gains route handlers, and the origin's routes register with it: one process and one port.
  2. The front door with a private Live service, as the dashboard's gateway does.
  3. Two listeners, with nginx routing by path.

  The recommendation is 1. It needs S1's handlers to take the connection.
- **D3. How strict.** If structured JavaScript in an application is never acceptable, the dashboard's
  camera player should move onto std's engine too (a live H.264 source kind next to the playlist one), or
  stay as a documented exception.
- **D4. A session per viewer.** Every viewer holds a socket and a session on the mini, and the watch page is
  rendered per session.
  - The edge can no longer cache the entry HTML, which §4.2 gives `max-age 60`. The objects stay
    cacheable, and they are nearly all of the bytes.
  - This is acceptable for a low-volume site.
- **D5. Where the engine lives.** It could be a section of std/browser, as media and metrics are, or a new
  `std/media` at the extbase layer (`std/layers.tsv`). The recommendation is `std/media`: it is large, and
  only media applications need it.
- **D6. Viewers without scripts.** Keep the native-controls fallback (S2) or drop it.

## 6. Later milestones need the same treatment

Each browser feature that the proposal plans becomes a std capability, or the rule breaks again:

- **§5.1 keys:** Ed25519 through WebCrypto, kept in IndexedDB, with an export step. This is a keys capability:
  generate, sign, store and export.
- **§6.1 the web uploader:** WebCodecs decoding and encoding, and fMP4 muxing in the browser. This is a large
  capability. The draft amendment in the video repository
  (`docs/2026-12-10-CONTENT-SEARCH-AND-SERVER-MEDIA.md`, B.1, not accepted yet) adds a path where the server
  encodes one original file, which would reduce the browser's part to a chunked upload with progress.
- **§7.4 and milestone 2:** seek previews from the sprite sheet, prefetch and resume.
- **§8 on-device caching:** a service worker that is cache-first for `/o/`, a storage budget, pinning and
  read-ahead. That is a generated service worker configured by values.
- **The amendment's §11.2:** the catalogue searched in the page, instantly. This needs clientcalc filtering
  over a list, or the server answering each keystroke, which is std/live's usual path; the search budget
  decides.

## 7. What changes for the video platform

- **The proposal.** Once accepted, this page supersedes these parts of it:
  - §3: the player becomes std's engine inside a Live application.
  - §7.1 and §7.2: the state machine and the ABR reach the engine as FP-RISC values. If D1 chooses the
    server, the ABR runs there instead.
  - §4.2 and §12: the entry HTML is per session and not cached at the edge, and a websocket passes through
    the proxy.
- **Hosting.** The Linode site needs WebSocket upgrade headers for `/ws`, as pos.cswine.cloud and
  logbook.cswine.cloud have; video.cswine.cloud has none today. Sessions live in the mini's memory.
- **Tests.** The browser check reads std's metric shape, and §7.3's budgets are measured again. The ABR
  comparison is retired.

## 8. Order of work

1. **fprisc:** S1, S2, S4 and S7, each with a small Live example and a check.
2. **fprisc:** S3, the engine, tested headless as the dashboard's player is.
3. **Release** FP-RISC 0.20.0 with them. The video platform pins a release, so it cannot use these from main.
4. **fpr-video-platform:**
   - Write the Live application and delete `web/` and the HTML strings.
   - Port the browser check and measure §7.3 again.
   - Redeploy.
5. **Optional (D3):** move the dashboard's camera player onto the engine.

The application side is a few hundred lines of view and update. S3 is the bulk: it replaces lines 72-441
of `web/player.js` (370 lines) and the media handling in lines 442-748. The controls in that section become
std/ui and the application's view. S1, S2 and S4 are moderate additions to std/live, std/view and std/ui.
