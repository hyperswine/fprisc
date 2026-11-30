# Video platform proposal

Status: draft 1, 1 Dec 2026
Scope: a low-volume video streaming and sharing platform written in FP-RISC: storage, origin server, canonical web viewer, keypair accounts, comments.

## 1. Goals and non-goals

Goals

- Watch, upload, comment, search. Nothing else.
- Never feels frozen, clunky or intrusive. Responsiveness is specified as measured budgets (section 7.3), not as an aspiration.
- Media is trivially cacheable by any HTTP cache: edge nodes, browser cache, service worker.
- Demonstrates good streaming practice: adaptive bitrate, fast start, instant seek feedback, heuristic on-device caching.
- Accounts are a keypair plus a handle. No email, no password, no cookies.
- Strangers can register and upload from the web page.
- A plain video URL exists for every video so it embeds with a bare `<video src>`. No iframes.

Non-goals

- Votes, likes, recommendations, subscriptions, notifications.
- Live streaming.
- Private videos with access control (see 4.4 for why).
- DRM.
- High volume. Simplicity wins over throughput wherever they conflict.

## 2. Summary of recommended decisions

| Question | Decision |
|---|---|
| Architecture | Two planes: immutable content-addressed media over plain HTTP; small signed append-only control log for everything else |
| Transcoding | Done by the uploader (browser via WebCodecs, or a CLI). Server validates and never encodes |
| Format | CMAF fMP4 segments, H.264 + AAC, HLS manifest, plus one progressive MP4 per video |
| Player | Native HLS where available, otherwise a small MSE player written for this project |
| TLS | Reverse proxy terminates TLS at first; origin speaks plain HTTP behind it. Native FP-RISC TLS 1.3 is a separate later project |
| Identity | Ed25519 keypair generated in the browser; handle registered by challenge-response plus proof-of-work |
| Authentication | Every write is an individually signed record. No sessions |
| Upload policy | Open registration; new keys are on probation (uploads unlisted, small quota) until promoted |
| Comments | Signed (account) or anonymous with a per-video salted IP tag |
| Search | Whole catalogue index shipped to the client while small; server-side index past a size threshold |
| Edge | Design only against standard HTTP caching plus content hashes; any CDN or self-run pull-through node then works |
| Deletion | Removed from origin and index immediately; cached copies expire on their own. Stated plainly to users |
| Key loss | Lost key means lost handle. Export offered at registration. Rotation records come later |

## 3. Architecture

```
uploader browser/CLI --signed records + chunks--> origin (FP-RISC)
                                                    |-- object store (content-addressed, append-only)
                                                    |-- control log (signed records, append-only)
                                                    '-- derived views (catalogue, search index, comment pages)
viewer browser <--immutable media-- edge cache(s) <--pull-through-- origin
viewer browser <--short-TTL JSON/HTML-- edge cache(s) <-- origin
```

Media plane: bytes addressed by hash. Never changes, never needs invalidation, never carries identity.

Control plane: a single append-only log of signed records (registration, publish, comment, tombstone, moderation). Every mutable thing a client sees is a view derived from this log and can be rebuilt from it.

The origin is the single writer of the log. It assigns each accepted record a sequence number, which is the only ordering clients rely on.

## 4. Media plane

### 4.1 Format

- Container: CMAF fragmented MP4. One init segment per rendition, media segments of 4 s.
- Video: H.264, closed GOP, keyframe at the start of every segment, segment boundaries aligned across renditions.
- Audio: AAC-LC as a separate track, shared by all video renditions.
- Manifest: HLS multivariant playlist plus one media playlist per rendition.
- Progressive file: one faststart MP4 (moov first) at a middle rendition, served with Range support. This is the embed URL.
- Thumbnails: a poster image and a sprite sheet (one frame per 10 s) with a small index, used for seek preview.

Suggested ladder (the uploader supplies whichever are at or below the source resolution):

| Name | Height | Video bitrate | Required |
|---|---|---|---|
| low | 360 | ~0.6 Mbit/s | yes |
| mid | 720 | ~2.5 Mbit/s | if source allows |
| high | 1080 | ~5 Mbit/s | optional |

Requiring only `low` keeps uploading viable from weak devices.

AV1 and Opus can be added later as extra renditions without changing anything else.

### 4.2 Object classes and cache headers

| Class | URL shape | Cache-Control | Notes |
|---|---|---|---|
| Media/init segment, progressive MP4, poster, sprite | `/o/<hash>` | `public, max-age=31536000, immutable` | ETag is the hash; Range supported |
| Manifest (playlists) | `/o/<hash>` | same as above | Manifests are immutable too |
| Video pointer | `/v/<video-id>` | `public, max-age=60, stale-while-revalidate=600` | Small JSON: manifest hash, progressive hash, title, uploader, duration, state |
| Catalogue / search index | `/catalogue/<epoch>` and `/catalogue/latest` | epoch immutable; `latest` max-age 60 | |
| Comment pages | `/c/<video-id>/<page>` | full pages immutable; tail page max-age 5 | |
| App shell (HTML, JS, CSS) | hashed asset names | immutable; entry HTML max-age 60 | |

Rules for anything under `/o/`: no cookies, no `Vary`, no query strings, `Access-Control-Allow-Origin: *`.

### 4.3 Verifiability

Because a URL is a hash, any client or edge can verify what it received. The service worker checks hashes of manifests and init segments always, and of media segments when idle time allows. An edge node therefore does not have to be trusted for integrity.

### 4.4 Consequences accepted

- Anything published is public to whoever has the URL. "Unlisted" means an unguessable video ID and absence from the catalogue, nothing stronger.
- Deletion cannot recall copies already cached. See section 10.

## 5. Identity

### 5.1 Keys

- Ed25519, generated in the browser with WebCrypto. (Supported in current major browsers; confirm minimum versions before committing, and decide whether to ship a small fallback implementation.)
- Stored in IndexedDB. Registration ends with an explicit "export your key" step, because there is no recovery.
- Account ID is the public key. The handle is a human-readable alias for it.

### 5.2 Handles

- Lowercase ASCII letters, digits, hyphen. 3 to 24 characters. No leading or trailing hyphen.
- First come, first served. A reserved list covers obvious administrative names.
- A handle is never reassigned, even after the account is banned or tombstoned.

### 5.3 Registration protocol

1. Client -> server: `REGISTER_BEGIN { handle, pubkey }`
2. Server -> client: `CHALLENGE { nonce, pow_difficulty, expires }`. The nonce is single-use and bound to (handle, pubkey, client IP).
3. Client finds `pow` such that `H(nonce || pow)` meets the difficulty, then signs `"vp/register/v1" || origin || handle || pubkey || nonce`.
4. Client -> server: `REGISTER_FINISH { handle, pubkey, nonce, pow, signature }`
5. Server verifies signature, proof-of-work, expiry and handle availability, then appends a `Register` record and returns its sequence number.

States: `None -> Challenged -> Registered`, with `Challenged -> None` on expiry. Step 5 is idempotent for the same (handle, pubkey).

Proof-of-work difficulty is a server-side dial, raised automatically when registrations per hour exceed a threshold. Registrations are also rate-limited per IP.

### 5.4 Signed records

Every write after registration is one self-contained record:

```
record = {
  type,            -- Publish | Comment | Tombstone | ...
  author,          -- public key
  body,            -- type-specific fields
  ts,              -- client timestamp, must be within +/- 5 min of server time
  nonce            -- random; server rejects repeats from the same author within the ts window
}
signature = Sign(priv, "vp/record/v1" || origin || canonical_bytes(record))
```

- `canonical_bytes` is one fixed binary encoding, specified field by field. It is the only thing ever signed or hashed.
- The record ID is the hash of the canonical bytes plus signature.
- There are no sessions and no cookies. Pages stay cacheable and "who am I" is resolved in the client from the local key.

### 5.5 Later

- Key rotation: a `Rotate` record signed by the old key naming the new one.
- Device delegation: a `Delegate` record authorising a second key with an expiry.

## 6. Upload

### 6.1 Encoding on the uploader's side

Two clients, one protocol:

- Web uploader: decodes the source and encodes the ladder with WebCodecs, muxes fMP4 in JS, shows per-rendition progress, and can run while the tab is in the background. Encoding support varies between browsers; the page feature-detects and, where encoding is unavailable, offers the progressive-only path (the file is uploaded as is, if it is already H.264/AAC MP4 within limits) or points to the CLI.
- CLI uploader: wraps ffmpeg with fixed settings and speaks the same protocol.

A progressive-only video is valid. It simply has no adaptive ladder.

### 6.2 Protocol

1. `UPLOAD_BEGIN` (signed): declares intended renditions, total bytes and a list of chunk hashes (chunks are whole segments, or 4 MiB pieces of the progressive file). Server checks quota and returns an upload ID.
2. `HAVE?`: client asks which hashes the server lacks. Server replies with the missing set.
3. `PUT /upload/<id>/<hash>`: body is the chunk. Server verifies the hash before storing. Repeating a PUT is harmless.
4. `UPLOAD_COMMIT` (signed): client sends the manifest and metadata (title, description, language).
5. Server validates (6.3), then appends a `Publish` record pointing at the manifest hash.

States: `Created -> Uploading -> Validating -> Published | Rejected`, plus `Abandoned` after 24 h without progress. Resuming after a dropped connection is step 2 again.

### 6.3 Validation (the server's main media job)

Reject unless all hold:

- Every referenced object exists and matches its hash.
- Box structure parses with a strict fMP4 parser; no unknown top-level boxes; sizes consistent.
- Codec parameters are within the allowed profile, level, resolution and frame-rate limits.
- Every media segment starts with a keyframe; segment durations are within tolerance of 4 s; total durations agree across renditions and with audio.
- The `low` rendition is present (or the upload is progressive-only).
- Declared bitrates are within tolerance of actual bytes over duration.
- Size, duration and per-key quota limits are respected.

The parser treats all input as hostile: bounded recursion, bounded allocation, no trust in declared sizes.

### 6.4 Upload policy

Open registration with friction instead of an allowlist:

- New keys are `Probation`: uploads publish as unlisted (playable by link, absent from catalogue and search), with a small quota (for example 3 videos, 500 MB, 20 min each).
- The operator promotes a key to `Trusted` with a signed `Grant` record. Trusted uploads are listed immediately and have a larger quota.
- A `Report` endpoint (rate-limited, anonymous allowed) feeds an operator queue.
- Operator actions are log records: `Tombstone` (video or comment), `Ban` (key), `Block` (IP range, time-limited).
- An invite mechanism can be added later as `Grant` records signed by trusted users, with revocation of a subtree.

This is the part of the design that carries real-world risk: an open upload site hosts whatever arrives. Probation limits exposure to people who already hold the link, and the report queue plus tombstones is the minimum response path. Check what your hosting provider and local law require of you before opening registration.

## 7. Player

### 7.1 State machine

```
Idle -> LoadingPointer -> LoadingManifest -> Buffering -> Playing
Playing <-> Stalled
Playing | Paused | Stalled -> Seeking -> Buffering
Playing <-> Paused
Playing -> Ended
any -> Error(kind) -> (retry) -> previous loading state
```

Each state has exactly one defined UI. `Stalled` shows a spinner only after 300 ms, so brief stalls are invisible.

### 7.2 Adaptive bitrate

A pure function, so it can be replayed against recorded network traces:

```
choose : { buffer_s, throughput_samples, viewport_h, current, saveData } -> rendition
```

- Start at `low` for a fast first frame.
- Switch up when the buffer exceeds 10 s and estimated throughput (harmonic mean of the last 5 segments, times 0.8) covers the next rendition.
- Switch down when the buffer drops below 5 s or estimated throughput falls below the current bitrate.
- Never select a rendition taller than the viewport needs.
- Never flush already-buffered media on a switch.
- With Save-Data set, cap at `low` or `mid`.

### 7.3 Timing contract

| Event | Budget |
|---|---|
| Any input to visible acknowledgement | 50 ms |
| Navigation to player shell with poster | 200 ms (warm cache) |
| Play pressed to first frame | 1 s on a 5 Mbit/s link |
| Seek to preview thumbnail | 50 ms |
| Seek to playing frames | 1.5 s |
| Rebuffer ratio | under 1% on the reference trace set |

A harness replays throttled-network traces and fails the build when a budget is missed.

### 7.4 Feeling fast

- Hover or scroll-into-view on a search result prefetches the pointer, manifest, init segment and first `low` segment.
- Navigation between pages never reloads the document, so playback can continue.
- All main-thread work is chunked; hashing and muxing run in workers.
- Nothing autoplays with sound, nothing overlays the video uninvited.

## 8. On-device caching

- Service worker, cache-first for `/o/`, network-first with fallback for pointers and comment tails.
- Budget: a fraction of `navigator.storage.estimate()` quota with a hard ceiling (for example 1 GB), LRU eviction.
- Pin: segments of partly watched videos near the resume position, until finished or 14 days old.
- Read-ahead: 30 s beyond the playhead by default, 120 s on unmetered connections, never beyond the buffer target when Save-Data is set.
- Resume positions and watch history live only on the device.

## 9. Comments

- A comment is a record: `{ video_id, text, parent? }`, at most 2,000 characters, one level of replies.
- Signed comments show the handle.
- Anonymous comments carry no signature. The server attaches `tag = first 8 chars of H(video_salt || ip_prefix)`, where `ip_prefix` is the IPv4 address or the IPv6 /64. The tag is stable within one video and unlinkable across videos. Raw IPs are kept only in a short-lived rate-limit table, never in the log.
- Anonymous posting requires a small proof-of-work and is rate-limited per IP prefix.
- Order is log sequence number. Pages are fixed-size and immutable once full; only the tail page changes.
- Live updates: the client polls the tail page while the comment panel is visible. A push channel can replace polling later without changing the data model.
- The author (by signature) or the operator can tombstone a comment. Anonymous comments can only be removed by the operator.

## 10. Deletion

- A `Tombstone` record removes the video from the catalogue, makes the pointer return `410`, and schedules its objects for removal from origin when no other video references them.
- Copies in edge caches, browser caches and service workers remain until they expire or are evicted. The UI says so in plain words at the point of deletion.
- If a stronger guarantee is ever needed, the lever is a shorter max-age on `/o/` for affected classes, at a real cost in cache efficiency. Not recommended now.

## 11. Search and catalogue

- The catalogue is a compact file of (video ID, title, handle, duration, published time, poster hash) for all listed videos, published as immutable epochs plus a `latest` pointer.
- The client downloads it once, keeps it in the service worker cache, and searches locally with a prefix and token index built in a worker. Results appear per keystroke with no network.
- Threshold: when the catalogue exceeds about 2 MB compressed, move to a server-side index exposed as `/search/<normalised-query>` with a short TTL, keeping the same result shape.

## 12. Serving and edge

- Origin speaks HTTP/1.1 with Range, conditional requests and keep-alive. A reverse proxy in front provides TLS and HTTP/2 or 3.
- Any standards-following cache can sit in front of `/o/` with no configuration beyond honouring the headers.
- Self-run edge node (later): a pull-through cache that verifies hashes on fill. The pointer JSON may list several base URLs; the player measures and picks, and fails over on error.
- Native TLS 1.3 (later, separate project): one suite (ChaCha20-Poly1305, X25519, Ed25519 certificates), no resumption. It replaces the proxy without touching the platform.

## 13. Measurement

- The player records time to first frame, stalls, rendition switches and seek latency.
- Reports are opt-in, anonymous, batched and sent on page hide. No identifiers.
- The same event format drives the trace-replay harness.

## 14. Specifications to write before coding

1. Canonical record encoding and the signing rules.
2. Record types and their validity rules (Register, Publish, Comment, Tombstone, Grant, Ban, Block, Report).
3. Registration challenge protocol.
4. Upload protocol and state machine.
5. Media profile: container constraints, ladder, validation rules.
6. URL scheme and cache header table.
7. Player state machine, ABR function and timing contract.
8. Service worker cache policy.
9. Anonymous tag derivation and rate-limit rules.
10. Deletion semantics.

## 15. Milestones

1. **Static playback.** One hand-prepared video in the object store; origin with Range; player state machine, ABR and timing harness.
2. **Device cache.** Service worker, prefetch, resume, seek thumbnails.
3. **Log and identity.** Canonical encoding, registration, signed records, pointer and catalogue views, client-side search.
4. **Upload via CLI.** Upload protocol and the validating parser.
5. **Upload via browser.** WebCodecs encoder and muxer, progressive-only fallback.
6. **Comments.** Signed and anonymous, tombstones.
7. **Opening up.** Probation, quotas, report queue, operator tools. Registration opens to strangers only after this.
8. **Later.** Self-run edge node, key rotation, invites, native TLS, AV1.

## 16. Open questions

- Minimum browser versions for WebCrypto Ed25519 and WebCodecs encoding, and whether to ship fallbacks.
- Whether probation uploads should be unlisted (as proposed) or held entirely until reviewed.
- Quota numbers and the proof-of-work difficulty schedule.
- Whether the web uploader may also upload the original file for later re-encoding by a future server-side encoder.
- Captions: format (WebVTT) and whether they are part of the first media profile.
- Retention: whether old, never-watched videos expire.
