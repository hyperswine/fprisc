# Typed HTTP APIs: a plan (12 December)

Date: 12 December 2026. Kind: plan. **Built in the compiler and std, with the
recommended option of each decision D1 to D8:** reads on
[14 December](2026-12-14-TYPED-READ-APIS.md); writes, the client and costs on
[24 December](2026-12-24-TYPED-WRITE-APIS.md), which says what was left out. The video
platform's endpoints (step 4) are in its own repository. Base: main `8ef6613f`,
fprisc 0.22.0.

## Why

The owner asked for an API to the video platform (fpr-video-platform,
video.cswine.cloud), documented with types: OpenAPI, or a scheme of our own
that says more: refinements, properties, and in time worst-case costs.

What the video platform answers today:

| route | what |
|---|---|
| `GET/HEAD /o/<hash>` | stored objects (segments, thumbnails, captions), content-addressed; ranges, conditional requests, CORS |
| `GET/HEAD /v/<id>` | a video's pointer: a small JSON document (title, renditions, captions, state), revalidated by its hash |
| `GET /health` | liveness |

Everything else (the list and its orders, search, a video's comments and
likes, sign-up and sign-in, uploads) exists only as std/live messages over the
page's WebSocket: `{msg, arg}` for the app's own `Pages.Msg`. That is the
page's private channel, not an API: its names change with the page, it carries
no schema, and the `/v/` document is not specified either.

## What there is to build on

Most of what a typed API needs is already in the language; what is missing is
the glue.

- **Refinements and preconditions.** `(n : Int | n >= 1)` in a signature is
  proved at each call, refused when provably false, or given one run-time check
  that blames the caller. Refined aliases (`Page = Type (n : Int | n >= 1).`)
  name them. A request decoder is exactly a caller that cannot prove anything:
  its check becomes a 400 naming the predicate.
- **Termination.** Every function is proved to terminate (a measure) or marked
  `unsafe`. A handler that is not `unsafe` provably answers.
- **Cost bounds.** `fpr build --cost` derives work (abstract operations) and
  allocation bounds per function as formulas in the inputs, and proves bounds
  a signature declares:

  ```
  fromInt : Int -> Ordering
    | work fromInt <= 6 | alloc fromInt <= 16 .
  ```

  ```
  count     work  <= 11·len xs + 12·(len xs + 1) + 11
  fromInt@…: declared work <= 6   derived 5   PROVEN
  ```

- **Codecs.** The compiler mints a codec for any type (`@Msg`, `@Model.field`);
  `std/json` encodes and decodes through it, and a constructor or field the
  codec does not know is refused by name.
- **Effects.** Purity is inferred and IO is an effect
  ([Q3](2026-12-03-Q3-PURITY-AND-EFFECTS.md)): a read endpoint can be required
  to be pure over a snapshot of the model.
- **Serving.** std/live's `serveRouted` already takes `handlers`: routes under a
  path prefix, given the connection, next to the pages on one port (how `/o/`
  and `/v/` are served). std/http has `Request`/`Response`.
- **Keys.** std/ed25519 and std/signkey: the site's accounts are Ed25519 keys
  already, so a request can be signed with the key an account has.

## The plan

An API is a VALUE in FP-RISC: a list of endpoints, each a typed function and a
little text. Everything else is generated from it, so the documentation cannot
drift from the code.

A sketch (names illustrative, not settled):

```
Api = use "std/api".

Order = Type (New | Top | Comments | Likes).
Page = Type (n : Int | n >= 1).
Listing = Record { videos : List Summary, total : Int, page : Int }.

# the list, 12 a page
listVideos : Order -> Page -> Site -> Listing
  | work listVideos <= ... .           # proved by the cost pass, published

search : (q : String | len q >= 1) -> Site -> List Found .

api = Api.v1 "video" [
  Api.get "/videos" "The list of videos, 12 a page."
    (Api.query2 ("sort", @Order, New) ("page", @Page, 1)) @Listing listVideos,
  Api.get "/videos/{id}" "One video: its pointer, likes and comment count."
    (Api.path1 ("id", @VideoId)) @Video videoOf,
  Api.get "/search" "Titles, tags, uploaders, descriptions, transcripts and comments."
    (Api.query1 ("q", @Query, "")) @Results search ]
```

From that one value:

1. **Serving.** `Api.handlers api snapshot` is a std/live route handler list:
   it decodes the path and query through the codecs, checks the refinements
   (a failure is `400` with `{"error": "page: n >= 1", "got": "0"}`), calls the
   function on a read-only snapshot of the model, and encodes the answer.
2. **The reference.** A page per API (served at `/api/v1/`) listing each
   endpoint: method, path, parameters with their types AND refinements, the
   answer's type, the text, and the proved properties (terminates; work bound
   as a formula; pure).
3. **A machine-readable scheme.** Our own (D1): the types as written, with
   refinements as predicates and properties as formulas, hashed (a module's
   identity is already its hash, so the scheme's version is a hash too).
4. **OpenAPI 3.1 / JSON Schema export**, for other tools: refinements JSON Schema
   can say (`minimum`, `maxLength`, `enum`, `pattern`) become constraints; the
   rest (relations between fields, `len xs == len ys`) go in an `x-fpr-refine`
   extension and the description, and are still checked by the server.
5. **Typed clients.** An FP-RISC/Sol client module generated from the scheme
   (a Sol script calls `Video.listVideos Top 2`), and optionally a TypeScript
   one from the OpenAPI.

### What it needs that is not there

- **std/api** itself: endpoints, the decoders over codecs, the reference
  page, the scheme and the export.
- **Refinements in codecs.** A minted codec decodes the base type; decoding a
  refined alias must also run its predicate. Today the predicate is checked
  where a value is passed, not where it is decoded.
- **The model in a route handler.** std/live's `handlers` get the connection,
  not the model: `/o/` reads files. An API reads the videos and comments, so
  std/live must hand a handler a snapshot (or a projection) of the model.
- **Costs as data.** The cost pass prints its bounds; std/api needs them as
  values at build time (a compiler-emitted table keyed by function, like the
  codecs), and a declared bound to be required, not only checked, for an
  endpoint that promises one.
- **Writes** (D2): a signed-request check, idempotency keys, and the brakes the
  page already has (sign-ups an hour, uploads a day) applied per key.

## Properties, and what "WCET" can honestly mean here

Three kinds, in order of how far they hold:

- **Proved now:** terminates; pure (reads only the snapshot); the answer has its
  declared type; every refinement on the inputs is checked before the body
  runs and every one inside it is proved or checked.
- **Proved bound, in operations:** `work <= f(inputs)` and `alloc <= g(inputs)`.
  These are counts, not time. Every input of a request is bounded by something
  fundamental (std/http reads at most 64 KiB of head, so `len q` is bounded),
  so each endpoint's bound is finite; the reference states it as the formula and
  its value at that limit.
- **Time.** Turning a work bound into seconds needs a cost model of the target:
  the cycles each abstract operation costs at worst, and nothing outside the
  program taking the processor. On macOS behind nginx there is no such bound
  (the scheduler, the allocator, page faults, the network). On a fixed target
  (SimpleRisc/Spectre under QOS, in-order, a known cache) it is a real WCET
  analysis: a cycle table per operation plus the cache, then the formula.
  Until then the reference publishes MEASURED latency (p50, p99 per endpoint)
  beside the proved bound, labelled as measured.

## The open decisions

**D1. The scheme's format.**
- (a) Our own scheme, in FP-RISC, as the source of truth; OpenAPI 3.1 generated
  from it for other tools (refinements it cannot say in `x-fpr-refine`).
  **Recommended:** nothing is lost, and outside tools still work.
- (b) OpenAPI written by hand, the FP-RISC types checked against it.
  Two sources to keep in step; refinements and costs only as extensions.
- (c) Our own scheme only. The most precise, but no Swagger UI, no generated
  clients in other languages.

**D2. Reads only, or writes too, in the first version.**
- (a) Reads first: the list, a video, its comments, search, an account's
  videos. **Recommended:** no authentication to design, nothing to abuse, and
  it proves std/api on real endpoints.
- (b) Reads and writes (comment, like, upload, edit, retire) together.

**D3. Transport and encoding.**
- (a) JSON over HTTP (`GET` for reads, `POST` for writes), served by std/live's
  route handlers on the same port as the pages. **Recommended.**
- (b) As (a), plus std/wire's binary encoding when the client asks for it.
- (c) Over the WebSocket, as the page talks. Not usable from curl or most tools.

**D4. How a client proves who it is (needed for writes).**
- (a) Signed requests with the account's own Ed25519 key: the signature covers
  the method, path, a hash of the body, a time and a nonce; the server checks it
  with std/ed25519 and refuses a reused nonce. **Recommended:** the accounts are
  keys already; no secret is stored on the server.
- (b) API tokens an account makes on the site (a random token, its hash kept).
  Simpler for scripts; a token that leaks works until it is revoked.
- (c) Both: signatures, and tokens limited to reads or to named endpoints.

**D5. Where std/api lives.**
- (a) In fprisc's std, so every std/live app can publish an API.
  **Recommended:** most of the work (codecs with refinements, costs as data,
  the model in handlers) is std and compiler work anyway.
- (b) Inside the video platform first, moved to std once it has settled.
  Faster to start; the compiler parts still need a release.

**D6. Cost properties in the first version.**
- (a) Work and allocation bounds proved and published per endpoint, with
  measured latency beside them. **Recommended.**
- (b) As (a), plus a declared bound REQUIRED on every endpoint (the build fails
  without one).
- (c) No costs yet: types and refinements only.
- Real time WCET is a later target in every option, for QOS on a fixed core.

**D7. Versioning.**
- (a) A path prefix (`/api/v1/`) for breaking changes, and the scheme's hash
  served with every answer (`fpr-api: v1 b3:…`), so a client knows the exact
  scheme it talked to. **Recommended.**
- (b) The prefix only.
- (c) A header or media-type version, with no prefix.

**D8. Refinements the export cannot say.**
- (a) Allowed: kept in our scheme, in `x-fpr-refine` and the text, checked by
  the server. **Recommended.**
- (b) API types restricted to refinements JSON Schema can say, so the OpenAPI
  is complete.

## The first endpoints (with D2 (a))

| endpoint | answer |
|---|---|
| `GET /api/v1/videos?sort=new\|top\|comments\|likes&page=N` | a page of summaries: id, title, uploader, duration, plays, likes, comments, thumbnail object |
| `GET /api/v1/videos/{id}` | the pointer's facts plus likes and the comment count |
| `GET /api/v1/videos/{id}/comments?page=N` | comments, newest first: key, author, text, time |
| `GET /api/v1/search?q=` | hits: video, field, snippet, time in the transcript, comment author |
| `GET /api/v1/accounts/{handle}/videos` | an account's videos |
| `GET /api/v1/` | the reference; `/api/v1/scheme.json`, `/api/v1/openapi.json` |

Writes, later: comment, like, upload. Uploads matter beyond the API: the page
sends a file as ONE WebSocket message, which std/live caps at 16 MiB (about
12 MB of video), and a phone's video is larger; a chunked HTTP upload endpoint
would serve both the page and API clients.

## Order of work

1. std/live: a route handler gets a read-only snapshot of the model.
2. Codecs check a refined alias's predicate when decoding.
3. std/api: endpoints, decoding, encoding, the reference page, the scheme.
4. The video platform's read endpoints, with tests over the snapshot.
5. Costs as data; the reference shows bounds; measured latencies.
6. The OpenAPI export; the generated FP-RISC/Sol client.
7. Writes (D4) with the brakes.

Steps 1, 2 and 5 are fprisc changes and need a release before the video
platform can pin them.
