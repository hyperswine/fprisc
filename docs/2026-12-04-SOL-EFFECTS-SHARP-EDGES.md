# Sol Effects & Coeffects — Sharp Edges From Real Porting (`qrepo` Suite)

Notes gathered while porting ~1,500 lines of integration tests (`tests/harness.sol`,
`tests/bench.sol`, `tests/textsync.sol`, `tests/workspace_api.sol`, `tests/soak.sol`,
`tests/notes_sim.sol`, `editor/test_sync.sol`) to Sol `0.18.0`.

## 1. Missing immediate binary I/O (`readBytesNow` / `writeBytesNow`)

- Text I/O has both transactional (`read`, `write`) and immediate (`readNow`, `writeNow`)
  forms.
- Binary I/O only has transactional `readBytes` / `writeBytes`.
- **Impact**:
  - Calling `writeBytes` followed by `Proc.runNow` in the same statement fails because
    the write is still queued in the transaction buffer (`Running now would act on the
    world BEFORE those land`).
  - Calling `readBytes` on a file mutated by an external process (`qr pull`) across loop
    iterations returns the transaction's cached read-set snapshot from the first read
    rather than the updated bytes on disk.
- **Workaround today**: Shell out (`printf` / `perl`) for immediate binary writes and
  use `readNow` for UTF-8 files.
- **Suggested fix**: Add `readBytesNow` and `writeBytesNow` (classified `observe` and
  `irreversible`, matching `readNow` / `writeNow`).

## 2. `stage` inside shared `with managed` scopes

- `Effects.stageErrors` enforces at most one `stage` per top-level statement (or native
  definition), because a stage commits with its enclosing `>` / `>!` statement and its
  journal entry is keyed by statement index.
- **Impact**: A test suite that acquires one managed resource (`with managed (H.qrServer ...)
  as H.Server in { ... }`) and runs multiple logical phases inside it cannot wrap each
  phase in `stage "..." { ... }` without dropping `stage` or tearing down and restarting
  the server between statements.
- **Note**: The rule itself is sound for `--resume` journaling; it just means `stage` is
  strictly a top-level workflow checkpoint, not a lightweight sub-phase label inside a
  managed scope.

## 3. Prelude name collision when `--check`-ing library modules directly

- `Sol.Main` rejects any top-level binding whose name exists in the Sol prelude
  (`shadowedPrelude`: *"is defined by the Sol prelude; a definition of the same name
  joins the prelude's instead of replacing it"*).
- **Impact**: A shared library like `tests/harness.sol` defining `tempDir` works fine
  when imported qualified (`H = use "harness".` -> `H.tempDir`), because imports are
  alias-prefixed. However, running `fpr sol --check tests/harness.sol` directly fails
  with a prelude collision.
- **Suggested fix**: Either support a `--check-module` / library mode (or detect files
  with no `>` / `main` entry) or namespace prelude helpers cleanly.

## 4. `HttpRequest` constructor argument order is stringly-typed

- `Sol/Preamble.hs` declares:
  `HttpRequest = Type (HttpRequest String String (List (String, String)) Bytes).`
- `Sol/Hal.hs` unpacks `[VStr method, VStr url, headers, VBytes body]`, whereas
  `Sol/Http.hs` defines its internal Haskell type as `data Request = Request url method ...`.
- **Impact**: Passing `(url, method, ...)` type-checks cleanly and only fails at runtime
  with `HTTP URL must use explicit http:// or https://`.
- **Suggested fix**: Make `HttpRequest` a record `{ method, url, headers, body }` or give
  `HttpMethod` a distinct ADT (`Get | Post | Put | ...`).

## 5. Minor stdlib ergonomics noticed during porting

- `Str.split` takes an `Int` char code (`10`, `47`) rather than a `String` delimiter, and
  `List.reverse` is absent (requiring a 1-line `List.fold` helper).
- `F64.toInt` returns `Option Int` (good for NaN/overflow safety, just worth documenting
  clearly alongside `F64.ofInt`).
- Local multi-statement arms inside `case` / `if` expressions require outer parentheses
  `(...)` when sequenced with `;`; the parser error points to the end of the enclosing
  expression rather than the unparenthesized arm.
