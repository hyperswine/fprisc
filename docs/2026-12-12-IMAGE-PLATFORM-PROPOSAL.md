# Image sharing platform proposal (image.cswine.cloud)

Status: preliminary proposal, draft 1, 12 December 2026. Intended to be
amended as implementation and real use inform it.

Scope: a low-volume image sharing, browsing and retrieval platform written
in FP-RISC alongside [video.cswine.cloud](https://video.cswine.cloud),
following the two-plane architecture of
[the video platform proposal](2026-12-01-VIDEO-PLATFORM-PROPOSAL.md) and
the `std/live` / `std/ui` model of
[the video platform on std/live and std/ui](2026-12-10-VIDEO-PLATFORM-ON-STD-LIVE.md).
The user-facing experience this proposal serves is recorded in
[the image platform intent](2026-12-12-IMAGE-PLATFORM-INTENT.md).

## 1. Goals and non-goals

Goals

- Share an image in seconds (CLI or browser paste/drop), browse a public
  gallery with stable pagination, and find an image again months later.
- Same operational simplicity as `fpr-video-platform`: immutable
  content-addressed media over plain HTTP, and a small signed append-only
  control log for everything else.
- Media is trivially cacheable by any HTTP cache: edge nodes, browser
  cache, or service worker.
- Accounts are an Ed25519 keypair plus a handle. No email, no password,
  no cookies, no server sessions for auth.
- Direct image and thumbnail URLs embed cleanly in Markdown, READMEs,
  HTML and chat without iframes or per-request auth checks.
- Built on FP-RISC `std/live`, `std/ui` and `std/media`, adding only
  reusable browser capabilities to `std` that also serve the video
  platform.

Non-goals (for v1)

- Private images with per-request access control (see section 4.4).
- Anonymous guest uploads with separate secret management tokens.
- Server-side transcoding of untrusted image files on the origin.
- Social feeds, voting, follows, direct messages or notifications.
- High volume. Simplicity wins over throughput wherever they conflict.

## 2. Summary of preliminary decisions

| Question | Preliminary decision |
|---|---|
| Architecture | Two planes: immutable content-addressed objects under `/o/<hash>` over plain HTTP; signed append-only control log for all metadata, albums, tags and tombstones |
| Serving | Single FP-RISC process using `std/live` (`serveRouted`) with prefix route handlers for `/o/`, `/f/`, `/t/` and `/upload/`, behind a reverse proxy for TLS |
| Visibility | `Public` (in gallery, profile and search) and `Unlisted` (unguessable ID, absent from catalogue and search). No `Private` ACLs in v1 |
| Identity | Ed25519 keypair generated in browser (IndexedDB + export) or CLI; handle registered by challenge-response plus proof-of-work |
| Authentication | Every write is an individually signed record (`ip/record/v1`). No cookies or auth sessions |
| Upload policy | Operator-only during Milestones 1-2; open registration later with `Probation` (unlisted uploads, small quota) until promoted via signed `Grant` |
| Derivative generation | Done by the uploader (browser Canvas/WebCodecs or CLI `csi` wrapping `vips`/`ffmpeg`). Server validates headers, dimensions, limits and hashes; never decodes untrusted images |
| Originals | EXIF/GPS-stripped full-resolution file is the stored original by default; raw unstripped originals are not retained |
| Formats | PNG, JPEG and WebP in v1 (oriented and stripped on upload). Animated GIF, AVIF, HEIC and rasterised SVG deferred |
| Gallery entries | Mixed feed with one card per upload batch: a single image is a card of 1; a multi-image upload is an album card with cover and count badge |
| Link readiness | All required sizes exist in `/o/` before `UPLOAD_COMMIT`, so share links work immediately. Only optional indexing (OCR) runs asynchronously |
| Deletion & expiry | Signed `Tombstone` (or expiry timestamp on `Publish`) removes from catalogue/search and returns `410` on `/i/<id>`; offline sweep reclaims unreferenced `/o/` objects on origin; cached copies expire on their own |
| Search | Whole public catalogue shipped to client while small (~2 MB compressed); server-side `/search` index past threshold. Optional async OCR later |

## 3. Architecture

```text
uploader browser / CLI (csi) --signed records + blobs--> origin (FP-RISC, std/live)
                                                           |-- object store (/o/<hash>, immutable)
                                                           |-- control log (signed records, append-only)
                                                           '-- derived views (gallery, albums, tags, search)
viewer browser <--immutable images-- edge cache(s) <--pull-through-- origin
viewer browser <--pages & live updates-- origin (std/live serveRouted)
```

Media plane: image bytes addressed by SHA-256 hash. Never mutated, never
needs invalidation, never carries identity or cookies.

Control plane: a single append-only log of signed records (`Register`,
`Publish`, `Revise`, `PublishAlbum`, `UpdateMeta`, `Tombstone`, `Grant`,
`Ban`, `Block`, `Report`). Every mutable view (gallery pages, tag lists,
album order, search index, `/i/<id>` pointers) is derived from this log
and can be rebuilt from it.

The origin is the single writer of the log and assigns each accepted
record a monotonic sequence number.

## 4. Media plane

### 4.1 Formats and derived sizes

Supported formats in v1: PNG, JPEG and WebP. Uploaders apply EXIF
orientation to the pixel data and strip EXIF/GPS/camera metadata before
hashing and uploading.

The uploader supplies a small ladder of derived files without upscaling
above the source dimensions:

| Variant | Max long edge | Format guidance | Required |
|---|---|---|---|
| `thumb` | 480 px | WebP or JPEG (PNG for small crisp diagrams/screenshots) | yes |
| `preview` | 1600 px | WebP or JPEG (PNG if source is lossless and smaller) | if source > 480 px |
| `full` | source size | Stripped original format (PNG, JPEG or WebP) | yes |

A 160 px micro-thumbnail (for dense grids or contact sheets) can be added
if measurements show 480 px thumbnails are too heavy for 96/192-per-page
views.

Preserve the full frame in `thumb` and `preview` (no centre cropping) so
screenshots, schematics and diagrams remain legible in the gallery.

### 4.2 URL scheme and cache headers

| Class | URL shape | Cache-Control | Notes |
|---|---|---|---|
| Content-addressed blob | `/o/<hash>` | `public, max-age=31536000, immutable` | ETag is the hash; `Access-Control-Allow-Origin: *` |
| Direct image embed | `/f/<id>.<ext>` | `public, max-age=300` (or redirect to `/o/<hash>`) | Stable embed URL for READMEs and chat; resolves latest revision |
| Direct thumbnail | `/t/<id>` | `public, max-age=300` (or redirect to `/o/<hash>`) | Small thumbnail for previews and Open Graph cards |
| Image viewer page | `/i/<id>` | `public, max-age=60` (or live session) | Latest revision; title, caption, metadata, copy-link controls |
| Pinned revision page | `/i/<id>/v/<rev>` | `public, max-age=300` | Permanent link to a specific revision; supports `?x=&y=&zoom=` |
| Album viewer page | `/a/<album-id>` | `public, max-age=60` | Ordered sequence of images with cover and navigation |
| Gallery, tags, search | `/`, `/tag/<tag>`, `/@<handle>`, `/search` | dynamic / short-TTL | Query, filters, sort, page and `per_page` carried in URL |

Rules for `/o/`: no cookies, no `Vary`, no query strings.

### 4.3 Verifiability

Because `/o/<hash>` names the SHA-256 of the bytes, any edge node, CLI
or browser client can verify integrity without trusting intermediaries.

### 4.4 Consequences accepted

- Anything uploaded is readable by anyone who holds the URL. `Unlisted`
  means a high-entropy unguessable ID and exclusion from the public
  catalogue, profiles and search—nothing stronger.
- Deletion cannot recall copies already downloaded or held in edge or
  browser caches. The UI states this plainly at upload and deletion.
- Adding an unlisted image to a public album explicitly promotes its
  visibility only if the uploader confirms; the server rejects a public
  album referencing an unlisted image unless published together.

## 5. Data model and gallery

### 5.1 Records

- **Image (`Publish`)**: stable public or unlisted ID, owner public key,
  revision 1, visibility (`Public | Unlisted`), optional `expires_at`,
  title, caption, alt text, category, tags, dimensions (`width`,
  `height`), MIME type, byte sizes, `has_alpha`, and hashes for `full`,
  `preview` (optional) and `thumb`.
- **Revision (`Revise`)**: appends revision `n + 1` to an existing image
  ID with new variant hashes and dimensions. `/i/<id>` serves the latest
  revision; `/i/<id>/v/<n>` stays pinned forever.
- **Album (`PublishAlbum`)**: stable album ID, owner public key,
  visibility, title, caption, tags, cover image ID, and an ordered list
  of `(image_id, revision?, caption?)` entries.

### 5.2 Gallery and pagination

- Default home view: regular grid, newest first, 24 items per page,
  preserving aspect ratio (`G.Contain` for diagrams/screenshots or full
  frame cards).
- Mixed feed: a single-image publish appears as one card; a multi-image
  upload creates an album and appears as one card with its cover and
  image count. Individual `/i/<id>` links always remain valid.
- All view state lives in the URL:
  - `/?sort=latest&page=3&per_page=48`
  - `/?sort=views&period=week`
  - `/search?q=pcb&tag=electronics&page=2`
  - `/tag/electronics`, `/@handle`
- Ties break by stable log sequence number. Random browse carries a
  `seed` query parameter so Next/Previous stay deterministic. Changing a
  filter resets `page=1`. Back navigation preserves scroll and focus.

## 6. Identity and signed records

Identical to `fpr-video-platform` (§5) so both sites can eventually share
the same `std` key capability:

- **Keys**: Ed25519 generated in browser via WebCrypto (stored in
  IndexedDB with an explicit export prompt) or in the CLI (`csi`).
- **Handles**: lowercase ASCII letters, digits and hyphen, 3-24 chars,
  first come first served, never reassigned.
- **Registration**: `REGISTER_BEGIN` -> `CHALLENGE { nonce, pow_difficulty, expires }` ->
  client solves PoW and signs `"ip/register/v1" || origin || handle || pubkey || nonce` ->
  `REGISTER_FINISH`.
- **Signed writes**: every mutation carries `{ type, author, body, ts, nonce }`
  signed with `"ip/record/v1" || origin || canonical_bytes(record)`,
  validated within `+/- 5 min` of server time with nonce replay
  rejection.

## 7. Upload and validation

### 7.1 Two clients, one protocol

- **CLI (`csi`)**: wraps `vips` or `ffmpeg` to orient, strip metadata,
  produce `thumb`/`preview`/`full`, hash each blob, and execute the
  upload protocol. Prints the share URL to stdout for scripts (PCB
  Planner renders, CoSCAD previews, Terra II screenshots, HDL waveforms).
  ```sh
  csi upload blinker.png
  csi upload *.png --album "PCB experiments"
  csi upload --clipboard
  csi search "555 blinker"
  ```
- **Browser uploader**: accepts clipboard paste, drag-and-drop, file
  picker and mobile camera; orients, strips and resizes in a worker
  (OffscreenCanvas/WebCodecs); shows per-file progress and per-file
  retry.

### 7.2 Protocol

1. `UPLOAD_BEGIN` (signed): declares intended blobs (`hash`, `bytes`,
   `mime`), total bytes and target visibility. Server checks quota and
   returns an upload ID.
2. `HAVE?`: client asks which hashes the server already stores. Server
   returns the missing set (deduplication and resume in one step).
3. `PUT /upload/<id>/<hash>`: raw blob bytes. Server verifies SHA-256
   and declared size before storing. Idempotent.
4. `UPLOAD_COMMIT` (signed): sends the `Publish` (or `PublishAlbum`)
   metadata referencing the uploaded hashes.
5. Server validates (7.3), appends the record to the control log, and
   returns the share URLs (`/i/<id>`, `/f/<id>.<ext>`, `/t/<id>`, and
   `/a/<album-id>` for batches).

States: `Created -> Uploading -> Validating -> Published | Rejected`,
with `Abandoned` cleanup after 24 h.

### 7.3 Validation (server-side)

The server treats all uploaded bytes as hostile and rejects unless all
hold:

- Every referenced hash exists and matches its SHA-256.
- Magic bytes and container headers parse strictly as PNG, JPEG or WebP
  with bounded header inspection (no full server-side pixel decode in
  the origin process).
- Declared width/height match the container header and stay within
  configured limits (e.g. max 16384 px per side, max 64 MP, max 25 MiB
  per `full` file).
- `thumb` is present and within the 480 px bound; `preview` is present
  whenever `full` exceeds 480 px.
- EXIF/GPS chunks are absent (or flagged/rejected by header scan) on
  stripped uploads.
- Per-key quota and rate limits are respected.

### 7.4 Upload policy

- Milestones 1-2: operator-only keys (allowlisted in config).
- Milestone 3+: open registration with `Probation` keys (uploads default
  to `Unlisted`, strict quota such as 20 images / 100 MiB) until
  promoted to `Trusted` via a signed `Grant` record.
- Anonymous rate-limited `Report` endpoint feeds an operator moderation
  queue (`Tombstone`, `Ban`, `Block`).

## 8. Viewer and timing contract

### 8.1 Viewer behaviour

- Fit-to-window by default, toggle actual pixels (`1:1`), pointer-centred
  zoom, drag/touch pan, light/dark/checkerboard background toggle (for
  transparent PNGs), and nearest-neighbour zoom option for pixel art.
- Keyboard navigation: `J`/`K` in galleries, Left/Right arrows in
  albums, `/` to focus search, `0` to fit, `1` for actual pixels.
- One-click **Copy link** plus copyable direct image, thumbnail,
  Markdown, HTML and BBCode snippets.
- Detail links: `/i/<id>/v/<rev>?x=<px>&y=<px>&zoom=<factor>` using
  full-resolution oriented image coordinates, with a one-click reset to
  the full frame.
- Revision comparison (later milestone): side-by-side or draggable
  before/after divider with synchronised zoom.

### 8.2 Timing budgets

| Event | Budget |
|---|---|
| Input to visible acknowledgement (copy, zoom, backdrop, key nav) | 50 ms |
| Gallery navigation (warm cache) | 150 ms |
| Viewer open to visible `preview` image (warm cache / 5 Mbit/s) | 200 ms / 600 ms |
| Client-side catalogue search keystroke | 20 ms |

## 9. Search and optional OCR

- **Metadata search (v1)**: searches titles, captions, tags, uploader
  handle and album names across public images (or scoped to one's own
  uploads/album). Supports typed filters matching the intent doc:
  `tag:`, `-tag:`, `user:`, `type:`, `width:>=`, `after:`, `before:`,
  `album:`, `orientation:`, `has:transparency`.
- **Execution**: identical to `fpr-video-platform` (§11)—ship a compact
  immutable epoch catalogue to the client while under ~2 MB compressed
  for instant search, switching to `/search` server-side queries past
  that threshold with the same result shape.
- **Optional OCR (later milestone)**: an isolated out-of-process worker
  watches new `Publish` / `Revise` records, extracts text and bounding
  boxes into a rebuildable index, and powers `text:"..."` queries with
  match snippets and highlighted regions. Changing visibility or
  tombstoning immediately removes OCR hits from search results.

## 10. Deletion, expiry and reclamation

- A signed `Tombstone` record (by the author or operator) removes the
  image or album from the public catalogue, search index and OCR index
  immediately, and makes `/i/<id>`, `/f/<id>.*` and `/t/<id>` return
  `410 Gone`.
- Optional expiry (`expires_at` on `Publish`) behaves identically once
  past the deadline.
- An offline origin sweep scans live control-log references and deletes
  unreferenced blobs from `/o/` (with a grace window for in-flight
  uploads).
- Copies already in edge or browser caches expire naturally.

## 11. Relationship to FP-RISC `std/`

Already available in `fprisc` today:
- `std/live.fpr`: `serveRouted`, `serveRoutedStatus`, history navigation
  without full reloads, and prefix route handlers.
- `std/media.fpr`: `Media.image` / `Media.still` (lazy `<img>` with
  `aspect-ratio`, `width`/`height`, `G.Contain` / `G.Cover`).
- `std/ui.fpr`, `std/view.fpr`, `std/browser.fpr`: layout, overlays,
  sliders, icon buttons, typed client state, keyboard listeners.
- `std/ed25519.fpr`, `std/sha.fpr`, `std/http.fpr`, `std/json.fpr`,
  `std/kvlog.fpr`, `std/store.fpr`, `std/proc.fpr`.

Shared `std` capabilities to add (reusable by both `image` and `video`):
1. **Ed25519 keys capability**: WebCrypto keygen/sign, IndexedDB
   storage, key export/import.
2. **Upload capability**: file picker, drag-and-drop, clipboard paste,
   client-side worker hook (resize/strip/hash), and chunked/blob `PUT`
   with per-file progress and retry.
3. **Clipboard copy + pan/zoom image viewer**: declarative copy-to-clipboard
   action and an owned pan/zoom/backdrop image stage in `std/media` (or
   `std/browser`) so the application carries no hand-written HTML/CSS/JS.

## 12. Milestones

1. **Store, log, gallery and CLI upload.** Object store (`/o/`), signed
   control log, header validator, `std/live` routed gallery + basic
   viewer (`/`, `/i/<id>`, `/a/<id>`, `/f/<id>.<ext>`, `/t/<id>`), and
   `csi` CLI uploader. Operator keys only.
2. **Browser paste/drop upload and copy-link.** Add the `std` upload,
   clipboard-copy and Ed25519 key capabilities; enable pasting a
   screenshot on the home page, getting a share link immediately, and
   tombstoning it.
3. **Browsing, albums, tags and search.** Sorting, filtering, numbered
   pagination with URL state, multi-image albums, client-side catalogue
   search with typed filters, and open registration with `Probation`.
4. **Technical viewer tools.** Pan/zoom stage, backdrop toggles,
   pixel/dimension readout, nearest-neighbour mode, detail coordinate
   links (`/i/<id>/v/<rev>?x=&y=&zoom=`) and revision comparison.
5. **Async OCR retrieval.** Isolated OCR worker, `text:"..."` search,
   match attribution and region highlighting, verified against
   visibility/tombstone removal.
6. **Later experiments.** Collections, animated GIF/AVIF/HEIC/SVG
   support, region-anchored comments, contact sheets, and visual
   similarity search—driven by actual usage.

## 13. Open items for amendment

These are left intentionally adjustable as Milestone 1-2 proceeds:

- Exact derivative breakpoints (`480`/`1600` vs. `160`/`480`/`960`/`1920`)
  and whether lossless PNGs should prefer PNG or lossless WebP for
  `preview`.
- Quota ceilings (file size, pixel count, per-key Probation and Trusted
  storage) and PoW difficulty schedule.
- Whether `/f/<id>.<ext>` and `/t/<id>` should issue `302`/`307`
  redirects to `/o/<hash>` (maximum cache sharing) or stream directly
  (better compatibility with strict chat unfurlers).
- Animated GIF, AVIF, HEIC and sanitised/rasterised SVG support rules.
- Whether favourites or comments belong in v1 or stay deferred until
  there are multiple regular uploaders.
