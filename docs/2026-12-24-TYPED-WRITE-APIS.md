# Typed HTTP APIs: writes, a client, and what a call costs

Implemented 24 December 2026: steps 5 to 7 of [the plan](2026-12-12-TYPED-HTTP-APIS-PLAN.md),
with the option it recommends for each of its decisions D1 to D8. It adds to
[typed read APIs](2026-12-14-TYPED-READ-APIS.md); a program that only reads needs no change.

`examples/notes.fpr` is a page and an API over one list of notes:

```bash
fpr run examples/notes.fpr 8080 notes.kvlog ada=d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a
```

| Path | Answers |
| --- | --- |
| `/` | the page |
| `/api/v1/` | the reference, for people |
| `/api/v1/scheme.json` | the same as data, with every type as written |
| `/api/v1/openapi.json` | OpenAPI 3.1 |
| `/api/v1/client.fpr` | a client: a module with one typed function for each endpoint |

## An endpoint

```
Text = Refine (t : String | len t >= 1 and len t <= 200).

add asked by m = case asked of (text, colour) ->
  Api.Done [Add by.who text colour] (fn after -> …the new note…).

Api.costs @add.cost (Api.limit 5 600 (Api.write "notes" "Add a note."
  (Api.pair (Api.body "text" "what it says" O.None @Text.codec)
            (Api.body "colour" "how it looks" (O.Some Plain) @Colour.codec)) @Note.codec add))
```

- An argument comes from the query, the path or the body (`query`, `capture`, `body`).
  One its type refuses is a 400 that says why: `page: Page needs n >= 1`.
- A write's function is pure. It answers `Done messages answer`, and the app's `update`
  applies those messages, or `Refuse status why`. `update` sees them as session 0. Pages
  are numbered from 1, so `Live.Msg 0 …` can only come from the API.
- `limit times seconds` is for each key.
- `Live.WithWrites Api.ledger (Api.serving site routes)` puts the API beside the page.

**`@T.codec`** is the codec `@T` with a description of `T`, which is what the reference,
the scheme, OpenAPI and the client are made of. It takes `Int`, `String`, `Bool`, lists and
tuples of them, declared records and sum types without type parameters, and refined
aliases. For anything else, `Option` and recursive types included, the compiler says which
part it cannot describe.

## Who may write

A write is signed with the caller's Ed25519 key, the one a page makes and saves with
`std/signkey`. The server stores public keys only.

| Header | Holds |
| --- | --- |
| `fpr-key` | the public key, 64 hex digits |
| `fpr-time` | when it was signed, in seconds since 1970 |
| `fpr-nonce` | 16 to 128 letters, digits, `-` or `_`, new for this key |
| `idempotency-key` | optional: 1 to 128 visible characters |
| `fpr-signature` | the signature, 128 hex digits, of the text below |

The text is these eight lines, each ended by a newline: `fpr-signkey/v1`, `fpr-api/v1`, the
audience, the method and the target (path and query) with a space between, the SHA-256 of
the body in hex, the time, the nonce, and the idempotency key or nothing.

The **audience** is the address people know the API by, given to `Api.site`. It is not
where the program listens, and a request signed for one API is worth nothing at another.

The checks come in this order, and the first that fails answers: 400 a malformed header,
401 the wrong time, signature or key, 400 an argument, 422 an idempotency key used for
another request, 409 a nonce used before, 429 the limit.

## What is promised

- **One decision at a time.** The whole decision is made in one turn of the model's owner,
  so two requests cannot both pass a check on the same old model.
- **The change and the note of its request are one record in the store.** After a crash
  there are both or neither.
- **Once for each idempotency key.** For a day, the same request with the same key gets the
  first answer again and changes nothing.
- **503** means the change may stand but is not saved. The server tries again every second.
  The same request with the same key is answered once it is saved.

The store gets one note for each write that reached its function, applied or refused, and
keeps them until it is compacted. `KV.compact` must be told to keep them:
`KV.compact [Live.notes, …] db`. Without that the server forgets nonces, limits and
idempotency keys, and a request caught in the last five minutes could be sent again.

## The client

```bash
curl -s https://notes.example/api/v1/client.fpr > notes.fpr
```

```
A = use "std/apihttp".
C = use "std/apiclient".
Notes = use "notes".
… case A.client "https://notes.example" "key.json" of
    Ok me -> Notes.postNotes (C.once "monday" me) "buy milk" Notes.Red
```

The same program runs compiled and in Sol. A failure says whether the change can have
happened: `Refused` (no, except 503), `NoAnswer` (perhaps), `Unreadable`, `Unsigned`.

Every answer has `fpr-api: v1 sha256:…`, a hash of the scheme without its costs. A client
that cannot read an answer says when that hash is no longer the one it was made for. The
client is made from the scheme alone, and a name or type in it that is not one is refused, so
a scheme from elsewhere cannot put code in a client.

There is no TypeScript client. The OpenAPI document has every type, so the usual generators
make one; signing has to be added by hand, because OpenAPI cannot describe it.

## What a call costs

`@f.cost` is what the compiler proves of a function `f`, as text:

```
{ function = "one", work = "11·(len m.notes + 1) + 4", alloc = "16·(len m.notes + 1) + 48",
  status = "conditional", assumes = "while every Int stays small (unbounded Int in work: one ==)" }
```

- They are the bounds `fpr compile --cost` reports, and the
  [same verdicts](2026-12-24-COST-VERDICTS.md): `proved`, `conditional`, or `unknown` with
  the bound left empty and the reason in `assumes`.
- `@M.f.cost` is a module's function, and `@f.cost.work` one field.
- It is the cost of that function alone. Reading the request, `update` and writing the
  answer are not in it, and the reference says whose cost it is. Beside it the reference
  shows what each endpoint has really taken: half of the requests, and 99 in 100.
- A program with such a literal is compiled twice, because its costs are known only when it
  is checked and lowered. A function whose cost depends on its own text has none, and is refused.
- `fpr check` and Sol derive no costs: there the status is `not analysed`.

Cost reports now name a record's fields: `len m.notes`, where they said `len m.#2`.

## Speed

On a Mac mini M4, checking a signature takes 4 ms where it took 88, and signing 5 ms where it
took 118 (45 ms in Sol). Every app that checks page keys with `std/ed25519` gains the same.

## Not done

- Uploads: a body is at most 64 KiB, unless the site's `longest` says otherwise.
- `Option` in a type that crosses the wire.
- A bound's value at the largest request the server takes, which the plan mentions. Most
  bounds here depend on the size of the model, which has no limit.
- The [video platform's endpoints](2026-12-12-TYPED-HTTP-APIS-PLAN.md#the-first-endpoints-with-d2-a)
  are in its own repository, and need a compiler release with this in it.

## Tests

- `api`: the example, called by the client it makes for itself, compiled and in Sol: the
  same answers over a crash, eight programs at once, and a store that is away for a while.
- `tests/std/api.fpr`: every check and its order, limits, nonces and idempotency keys at
  chosen times, and that the ledger read back from the store is the one that was kept.
- `type-literals`: `@f.cost` against the `--cost` report, and what both literals refuse.
- `std-shared`: `describe` and `apischeme`, one source compiled and in Sol.
- `tests/std/ed25519.fpr`: the vectors of RFC 8032. `tests/std/kvtogether.fpr`: records
  written together, cut at every byte.
