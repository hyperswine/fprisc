# SEMANTICS -- what FP-RISC and QOS promise

> **26 November 2026:** this page is the alpha 2 contract. "2.0" was never released and is superseded by 1.0-rel; "v1.1.0" is alpha 1. See [Version names](2026-11-26-VERSION-NAMES.md). The text below is kept as written.

> **30 December 2026: retired. Do not read this page for what the language does today.** The living pages are the [v1.0 core spec](2026-11-19-V1-CORE-SPEC.md) and the [v1.0 semantics](2026-11-26-V1-SEMANTICS.md); profiles and systems are in [PROFILES](2026-09-19-PROFILES.md). This page is kept as the record of alpha 2 and is not corrected. Statements below that are known to be false today ([inconsistency audit](2026-12-30-INCONSISTENCY-AUDIT.md), item 19):
>
> - `Int` "wraps silently" on overflow: `Int` is exact at any size since 0.15.0.
> - String indexing "one-based": it is zero-based byte offsets, as the page itself says further down.
> - The `&&` and `||` operators: the words are `and` and `or`.
> - Equality "gives up at depth 64": it compares to any depth.
> - `QOS_ABI_VERSION 12` and `codegenRev 8`: both have moved on many times; read `compiler/Codegen.hs`.
> - Every `[test: tests/check_*.py]` slot: the Python suites were ported to Sol and removed; the checks are in `tests/sol-checks/` and `tests/conformance/`, run by `tests/run.sol`.
> - The `esp-idf` host and `--arc`: both removed.

The contract for 2.0.  Skeleton for now: dot points, plain words, a
`[test: ...]` slot on every clause.  A clause with a test is a rule.  A
clause without one is a proposal.  Where today's behaviour is known it
is written as it IS, marked (today); where a decision is open it is
marked (decide).  See docs/2026-09-12-V2.md for the plan around this file.

Conventions: `.fpr` is the AOT surface (bare-metal, qos-native,
qos-portable), `.sol` the hosted-bytecode surface.  ONE grammar, two
file suffixes; a clause applies to both unless it says which.

---

## Part I -- the language

### 1. Programs and evaluation

- A file declares its PROFILE in its first lines: `profile builtin.`,
  `profile base.`, `profile extbase.`, `profile sol.` -- or `unsafe
  base.` (and the others) for the blanket-unsafe marker and the profile
  in one line.  A `.sol` file is sol; a file that says nothing is base.
  The command line's `--profile=` may serve a silent file, never
  contradict a declaring one.  The SYSTEM a program is built for is the
  compiler's `--system=` flag, not the file's.  (decided)
  `[test: tests/check_profiles.py]`

- A program is a list of top-level definitions ended by `.`; `main` is
  the entry.  A `.sol` file (or `--sol`) also accepts `>` top-level
  effects, run in file order.  (today)  `[test: tests/hello.fpr, sol/examples/stddemo.sol]`
- Strict evaluation, left to right. Arguments before the call. Native call
  groups are fixed before optimization: a known source entry saturates at its
  physical parameter count before arguments are applied to its result; an
  unknown callable group snapshots its head/arguments before native `applyN`.
  Logical foreign signatures do not establish runtime arity. Sol retains its
  existing curried bytecode application behavior. See
  [native call staging](archive/2026-10-25-TYPED-CALL-STAGING.md). (today)
  `[test: tests/check_typed_staging.py, tests/TypedStaging.hs]`
- Blocks: `x = e; body` binds then continues.  Every statement in a
  block BINDS -- a bare effect before `;` is a parse error; discard
  with `_ = e;`.  (today)  `[test: ]`
- A top-level `x = (a = e; body).` is a parse error: blocks live in
  function bodies.  (today -- decide: keep as a rule, or allow)  `[test: ]`
- Clause groups: `f pat1 = ...` / `f pat2 = ...` are one function even
  when another definition sits between them.  First match wins.
  Guards `| cond` on clauses, `when cond` on `case` arms.  (today)  `[test: tests/split.fpr, tests/conformance/case-guards.fpr]`
- Lambdas `fn x y -> e` take variables, not tuple patterns.  (today --
  decide)  `[test: ]`

- A `case` inside a NON-FINAL arm of another `case` must be
  parenthesised: unparenthesised, the arms after it attach to the inner
  case.  The grammar stays as it is; the shape is REFUSED at compile
  time by case coverage, whatever the types involved: the outer case is
  left non-exhaustive, or the inner one gains an arm it can never
  reach.  (decided)  `[test: tests/check_cases.py]`
- Case coverage: every `case` must be exhaustive (constructor sets from
  the type; `Int`/`String` literals need a catch-all arm), and an arm
  with a refutable head (constructor, literal, tuple) that the arms
  before it already cover is an error.  A trailing `_` is never an
  error: an actor's `receive` is typed unsafely, and the catch-all is
  how a loop queues the messages the type does not name.  (decided)
  `[test: tests/check_cases.py]`

### 2. Names, reserved words, operators

- Reserved: `fn case of Type Sig Struct use unsafe measure`.  Defining
  a function named `use` or `keep` silently collides with a builtin
  today -- 2.0 refuses by name.  (decide)  `[test: ]`
- Operators: `+ - * / % ^` on numbers; `+ -` on strings and lists; `+
  - *` on Vec/Matrix; `==` `!=` (NOT `/=`); `< <= > >=`; `&& ||`;
  `::` cons; `|>` pipe; `|>?` Ok/Err pipe; `$` low-precedence apply;
  `>>` sequence; `!` zero-based list index (sol); String indexing is one-based.
  (today) `[test: tests/opsugar.fpr, tests/base/zerobased.fpr, sol/examples/algebra.sol]`
- `+` on a tuple is not defined and is refused by name.  User types
  get operators through a struct.  (today)  `[test: sol/examples/operators.sol]`
- Precedence table: (write it down).  `[test: ]`
- `if condition then yes else no` is an expression; both branches accept
  bindings followed by a result. Parentheses are optional around an `if`
  used as a case-arm body, a record field, a binding RHS, the final function
  argument, or an operator's right operand. For example:
  ```fpr
  main = case result of
      Err why -> fail why
    | Ok replay ->
        if replay then check store
        else cfg = setup store; serve cfg.
  ```
  An `else` belongs to the nearest unmatched `if`. The else branch extends
  through subsequent application and operators: `if c then x else y |> f`
  pipes only `y`. Use `(if c then x else y) |> f` to pipe the selected result,
  and `f (if c then x else y) z` when another argument follows. Indentation
  does not terminate an expression. A comma, enclosing delimiter, case-arm
  separator, or clause-ending dot ends it; a semicolon ends a binding RHS
  but also separates bindings inside a branch block. (today)
  `[test: tests/if-precedence-check.hs]`


### 3. Values and types

- Int is a tagged machine word: 63 bits on 64-bit targets, 31 on 32-bit
  ones.  Overflow wraps silently today (decide -- wrap / trap / refuse
  where `measure` can derive it).  `I64` is the exact 64-bit
  two's-complement type, wrapping by contract, boxed
  (docs/2026-10-05-I64.md).  (today)  `[test: tests/i64.fpr]`
- Floats: `F64`, `F32`, literal suffixes `1.5`, `1.5d`, `2f`, `1e3`.
  Floats inside structures cannot be printed via the tid-directed
  render and the compiler REFUSES at compile time rather than printing
  garbage.  (today)  `[test: tests/float.fpr, check-all "Literal suffixes"]`
- Strings use zero-based byte offsets in FP-RISC and Sol (String.at).  Interpolation `"{expr}"`.  Escapes: (list).  `[test: ]`
- Bool, Unit, tuples up to 8, lists, records `{a = 1, b = "x"}` with
  update `{r | b = 2}` and nested `{n | p.q = 42}`, sum types `T = Type
  (A Int | B String Int)`.  (today)  `[test: ]`
- Type inference: Hindley-Milner-shaped over the builtin table
  (`Infer.hs builtinEnv`, `Sol/Infer.hs solBuiltins`).  A 2-tuple
  compared to a 3-tuple is a type error, not a runtime False.  (today)  `[test: tests/eq.fpr]`
- Typed holes: `?name` refuses at compile time and prints the type;
  `??` runs the prefix then traps.  (today)  `[test: tests/holes_named.fpr, tests/holes.sol]`

### 4. Equality

- `==` is DEEP: ints by value, strings by content, tuples/lists/records/
  constructors by structure and content, variant AND payload.  `!=` is
  its negation everywhere.  Identity-only types (Vector, actor
  handles, PAPs, devices, registers, bit fields) compare by identity.
  Stored function aliases and callbacks returned from specialized calls retain
  the same object. Private specialization keeps shared nested code identities.
  (today, since v1.1.0 -- it was header-only before)
  `[test: tests/eq.fpr, tests/check_typed_callbacks.py]`
- Depth: today gives up at 64 and answers "equal".  2.0: cycle
  detection, no depth number.  (decide)  `[test: ]`

### 5. Linearity

- A type declared with `1` (`Handle = Type 1 ...`, `Vector`) is linear:
  consumed exactly once per path.  Threading is explicit -- `readAll h`
  returns `(String, Handle)` and you use the NEW handle.  Both `case`
  arms consume the same linears.  Leaking or double-using is a compile
  error, by name.  (today)  `[test: tests/linpap.fpr, sol/examples/*]`
- Linearity is marked at the use site: `T 1 args` names T's linear form,
  `T args` its persistent form.  One name may declare both
  (`Map k v = Type ...` and `Map k v = Type 1 ...`): two distinct types,
  converted only by functions.  Where a name declares one form, plain `T`
  means that form and `T 1` is allowed only if it is linear (for a
  linear-only `Tok`, `Tok 1` is `Tok`); `T 1` on a persistent-only or
  builtin type is refused.
  A linear form may be an alias (`Map 1 = MapLin.`, the prelude's
  `Vector 1 = VectorLin.`); with no persistent form beside it, plain `T`
  is the alias too.  The prelude declares both vectors: `Vector a`, an
  immutable contiguous array whose writes (`Vector.set`, `Vector.push`)
  copy and whose ops do not thread it back, and `Vector 1 a`, written in
  place by `Vector.Lin.*`; `Vector.Lin.freeze` turns one into the other.
  (today)  `[test: tests/LinearForms.hs, tests/std/maplin.fpr, tests/std/pvector.fpr]`
- Partial applications and lambdas may capture linears; the closure
  becomes linear.  (today)  `[test: tests/linpap.fpr]`
- Discarding a linear with `_` is refused.  (today)  `[test: check-all "linear PAPs"]`
- A record holding an owner is updated in place of destructuring:
  `{s | n = s.n + 1}` consumes `s` once, and reads of `s`'s own fields in
  the new values belong to that consumption.  An unrestricted field read
  is a copy.  An owned field read (`{s | tok = f s.tok}`) takes it out
  of `s`, so the same update must replace that field or a record holding
  it; reading it twice, leaving it unreplaced, or using the whole `s`
  again in a new value is refused.  A projection outside an update still
  consumes the record, so `s.n` alone refuses the owners it leaves.
  (today)  `[test: tests/check_structural_ownership.py record-update-*]`

### 6. `unsafe` and `measure`

- A function that recurses without a decreasing measure needs `unsafe`
  in its signature (`f : unsafe Int -> Int .`) or the file needs
  `unsafe program.` / `unsafe module.`.  (today)  `[test: tests/measure.fpr]`
- `measure n` on a parameter declares what decreases; the compiler
  verifies non-decrease and the floor (`>= 0`) or refuses with the
  reason.  (today)  `[test: tests/measure.fpr]`
- Packaging rule: blanket `unsafe module.` is core-only; a `std/`
  module must mark unsafe per function.  (today)  `[test: ]`
- 2.0 goal: `unsafe` in std only on genuinely unbounded loops (a
  server's receive loop), each with a comment.  (plan)

### 7. Modules, `use`, pins, the store

- `A = use "path"` resolves relative to the importing file; an
  extensionless spec tries the importer's own suffix first, the
  sibling second.  A miss then tries the toolchain home (`$FPR_HOME`,
  else beside the `fpr` binary): `use "std/mvu"` works from any
  project.  (today)  `[test: qos/tests-host/install-check.sh]`
- `use "name#hash"` pins the module's AST hash (a Merkle root over its
  deps).  Drift = refusal with both hashes.  A pinned module missing on
  disk resolves from `.fpr/store/` (the project's, then home's).
  (today)  `[test: check-all "versions"]`
- `fpr commit` mints an immutable version; `fpr.lock` is the tree's
  pin set.  (today)  `[test: check-all "versions"]`
- Module cycles are refused.  (today)  `[test: ]`

- Builtin profile only: `Addr.symbol "name"` is the address of a linker
  symbol, the argument a literal; `--raw` units are allocation-free by
  check and uninstrumented; `--lib`/`--export` make C entries with a
  declared signature over Int/Word/Addr/Bool/Unit/F64/F32.  (today)
  `[test: tests/check_export.py]`

### 8. Records, paths, schemas

- `@Model.field` is a first-class typed path; compose, get, set;
  `Model` must declare the field or the compiler refuses.  (today)  `[test: tests/paths.fpr]`
- String paths (`"ui.fg"`) resolve at runtime against a schema and
  `Err` on a bad leaf.  (today)  `[test: tests/paths.fpr]`

### 9. Effects, IO, transactions

- The Base environment, on every profile whose HAL grants it (today: the
  Base profile, `machine/posix`): `Sys.args`, `Sys.env`, `Sys.exit`,
  `Sys.readLine`, `Sys.stderr`, `Sys.timeUs`, `fileRead`, `fileWrite`,
  `fileAppend`, `fileExists`, with the types and results in docs/2026-09-18-BASE.md.
  A profile that does not grant one fails at link time on its `fpr_g_`
  name, never silently.  (today)  `[test: tests/check_base.py]`

- `.fpr`: effects are calls into the HAL through `Sys.*` and services
  (Part II).  `print` is immediate.  (today)
- `.sol`: a run owns ONE file transaction; buffered writes land at commit.
  A pre-commit panic discards buffered work. `print` and explicit immediate
  I/O are outside rollback. Guarded retry is the default: a conflict after
  immediate external work fails without replay. Explicit legacy mode or a
  thread-scoped Script.replayable assertion accepts repetition. Later deferred failure
  does not undo applied files. (today) `[test: tests/txnabort.sol, tools/sol-effects-check.py]`
- `.sol` observations resolve the pending view first (the transaction's
  own writes and mkdirs answer, with no dependency recorded), then a
  content read (whole bytes join the read set; exact-byte validation at
  commit), then metadata (stat(2), never an open).  Directory listings
  join a name-set read set.  (today)  `[test: tools/sol-fs-check.py]`
- `.sol` metadata queries promise fields, not content: `exists` and
  `isDir` promise presence (isDir also its directory/file answer),
  `stat` promises the size and mtime it returned.  Commit rechecks
  exactly the promised fields under the transaction locks; a
  same-metadata content rewrite is NOT detected by a metadata promise
  (size/mtime are never claimed as content equality), and writers that
  ignore the locks are outside any Sol guarantee between recheck and
  replay.  A script wanting content validation reads the file.
  (today)  `[test: tools/sol-fs-check.py]`
- `.sol` followed and no-follow metadata promises are separate: `Try.lstat`
  answers the leaf kind (including dangling links), `Try.statKind` follows;
  neither reads contents. `isDir` validates its boolean predicate, and
  contradictory repeated observations force retry. Metadata validates under
  each path lock before descendant lock artifacts can change directory
  metadata; directory stat aliases retain their referent dependency too.
  (today)  `[test: tools/sol-fs-check.py]`
- `.sol` fallible filesystem tier: `Try.ls`, `Try.stat`, `Try.exists`
  answer `Result` whose `Err` is one structured `FsError (op, path,
  reason, os message)`; the reason is distinguishable (`FsMissing`,
  `FsDenied`, `FsWrongKind`, `FsLoop`, `FsEncoding`, `FsLimit`, `FsOther`,
  `FsExists`, `FsCrossDevice`) and pattern-matched,
  never parsed out of a message.  `exists` answers plain absence as
  `Ok False`; `Try.stat` carries absence as `Err` (its `Ok` is the
  size/mtime pair); an observation the OS cannot make (denied, symlink
  loop, path component not a directory) is an `Err` on every spelling.
  The panicking spellings are retained and fail with classified
  messages.  (today)  `[test: tools/sol-fs-check.py]`
- `.sol` `Try.walk root depth entries follow` emits sorted preorder
  `WalkEntry path kind depth` values, excluding root. Children start at depth
  1; the depth selects traversal scope, entry overflow/invalid budgets return
  `FsLimit`, and exact budgets succeed. No-follow refuses a link root and
  does not descend links; explicit follow cuts ancestor cycles. Unsupported
  raw filename encodings return `FsEncoding`, not replacement names. Listings
  and kinds are transaction dependencies, subject to the documented non-Sol
  race limits; results/listings are materialized, not bounded-memory streams.
  (today)  `[test: tools/sol-fs-check.py]`
- `.sol` `Try.tempDir`/`Try.tempFile` allocate private scratch owned by the
  current attempt, cleaned on success, retry, failure and Ctrl-C. Durable
  recovery fences retain scratch and report its paths. Hard crashes may leave
  scratch for manual cleanup; temporary paths are not durable output.
  (today)  `[test: tools/sol-fs-check.py]`
- `sh` runs immediately and insists: exit 0 answers stdout, any other exit
  (127 = command not found) panics with ``sh: `cmd` exited N: stderr``.
  `Try.sh` is its Result twin, `Err (ShError cmd code stdout stderr)`, and
  `shStatus` keeps the never-failing `(code, stdout ++ stderr)` form.
  `[test: tools/sol-sh-check.py]`
- `shq` runs at commit with an honest receipt. Arbitrary
  Proc.query commands mark external work; Proc.queryReplayable asserts safe
  repetition without validating output. (today) `[test: tools/sol-retry-policy-check.py]`
- `.sol` Proc.pipeline/start connect raw byte stages with explicit capture caps,
  per-stage statuses and PipeLast/PipeFail aggregation. Linear job owners support
  wait/poll/cancel; attempts sweep jobs before commit and on exit. Timeout,
  overflow and cancellation kill owned groups, reap direct children and join
  I/O workers. Detached groups remain outside cleanup. Staged file publication
  is immediate and requires aggregate success; pending effects fence starts.
  Text process APIs cap each channel at 1 MiB; durable receipts have aggregate
  admission and retain the at-least-once crash window. See
  [Phase 3](archive/2026-10-29-SOL-PROCESS-PHASE3.md). (today)
  `[test: tools/sol-pipeline-check.py, tools/sol-effects-check.py]`
- `.sol` immutable Bytes are exact octets, distinct from String/BStr. Indexes
  and slices are zero-based and checked. UTF-8 encode/decode is explicit;
  strict decoding rejects malformed/non-scalar input and replacement decoding
  has separate names. Incremental decoding carries at most three incomplete
  bytes and strict finalization rejects a truncated sequence.
  (today) `[test: tools/sol-io-check.py]`
- `.sol` linear ByteReader/ByteWriter capabilities are attempt-owned, checked
  against runtime identity and closed on explicit close/attempt exit/retry/
  cancellation. Streams are immediate, not transaction snapshots; chunk/line
  limits are explicit, EOF differs from blank lines, and line framing preserves
  LF/unterminated final bytes. Exact stdout/stderr APIs add no newline. The
  callback's retained state remains its own memory responsibility.
  (today) `[test: tools/sol-io-check.py]`
- `.sol` Script.exit 0..255 stops foreground evaluation, commits and returns
  that status only after tracked effects succeed; commit/deferred failure wins
  with status 1. Script.abort 1..255 discards buffered work. Attempt-scoped Env
  overrides restore before retry/exit. Relative data paths use invocation cwd;
  imports keep importer-relative lookup. (today) `[test: tools/sol-io-check.py]`
- `.sol` Fs.copyNow is a bounded exclusive direct copy; Fs.copyPublishNow
  stages beside its target before complete-file publication. Fs.renameNow
  is an explicit atomic same-filesystem rename, with native no-clobber support
  and no cross-device copy/delete fallback. These operations are immediate,
  outside redo/rollback; neither publication durability nor exactly-once
  execution is implied. moveText and deprecated mv retain buffered text-only
  read/write/delete behavior. (today) `[test: tools/sol-io-check.py]`
- `.sol` Hex/Base64 encode exact Bytes; canonical padded base64 rejects
  malformed padding/unused bits. Opaque linear Sha256 contexts provide
  incremental hashing, and Sha256.stream consumes a bounded reader's remaining
  bytes while retaining its owner for close. No external digest tool is used.
  (today) `[test: tools/sol-digest-check.py]`
- `.sol` JSON parseWith admits source UTF-8, depth/container items and decoded
  field sizes before constructing the tree. CSV parseWith/readCsv/foldCsv share
  one bounded parser with explicit record/field budgets; quoted CR/LF survives.
  Stream folds mark the actual read as external work even if opening the reader
  was inside a replay assertion. CLI/config modules preserve raw tokens, use
  explicit environment overrides and typed schema errors. See
  [Phase 4](archive/2026-10-29-SOL-LIBRARIES-PHASE4.md). (today)
  `[test: tools/sol-format-check.py, tools/sol-cli-config-check.py, tools/sol-retry-policy-check.py]`
- `.sol` HTTP uses linked libcurl in an owned isolated worker; no curl executable
  is needed. Requests have explicit deadlines, header/body budgets, validated
  TLS/hostname checks and redirect policy. Bounded capture preserves non-2xx
  responses; streamed file downloads publish only a fully received 2xx body.
  Immediate external-effect policy applies, including guarded conflict refusal
  and cancellation cleanup. See [HTTP](archive/2026-10-29-SOL-HTTP.md). (today)
  `[test: tools/sol-http-check.py]`

### 10. Actors and messages

- `spawn f` makes an actor; `send a v` returns `Result Unit String`
  (never spins); `receive` blocks; mailboxes are `Static n` (refuses
  when full, says so) or `Dynamic n` (grows, in order).  (today)  `[test: tests/mailbox.fpr]`
- Messages are copied or ARC-shared by the runtime; the ARC table
  grows.  (today)  `[test: tests/mailbox.fpr]`
- Actor identity, death, and a send to a dead actor: answered, not
  hung.  (today)  `[test: tests/mailbox.fpr]`
- Scheduling: per-hart run queues with stealing; what is promised
  about fairness and latency: (decide; docs/SCHEDULER.txt is the
  account).  `[test: tests/pingpong.fpr, tests/fanin.fpr, tests/mvulat.fpr]`

### 11. Vec, Matrix, columns

- `Vector` is linear; `Vec.*` thread it; `Vec.free` or a consuming op
  ends it.  Record vectors are SoA with up to `VMAXCOLS 8` columns
  (decide: grow).  Fusion of adjacent maps is a guarantee of the AOT
  tier, not the interpreter.  (today)  `[test: tests/vecedge.fpr, tests/fuse.fpr]`

### 12. Sigs, structs, generics (sol)

- `Sig` names a row; `Struct` conforms to sigs; a generic function over
  a sig is monomorphised when the struct is a literal name, else
  first-class.  Conformance is checked at struct definition AND at
  call sites.  (today)  `[test: sol/examples/*]`

---

## Part II -- the OS

### 13. What a service is (decide first)

- Today there are three idioms: path strings (`/services/storage`),
  named devices (`device "blk"`, `reg32 clint 49144`), and `Sys.*`
  builtins.  2.0 has ONE: a capability-typed handle obtained once,
  with a typed protocol.  The three become ways to OBTAIN a handle.
  (decide)  `[test: ]`
- A handle is linear where the resource has phases (`std/uart` is the
  model: open -> configured -> in use -> closed, each a type).  (decide)
- Capabilities: an app names what it needs in its manifest
  (`QA_MAX_PERMS 32` today); the host grants or refuses at load; a
  call outside the grant is refused with the capability named.
  (today, partly)  `[test: check-all "/services/uart"]`

### 14. What a driver is

- A driver is an actor that owns a device and exposes the service
  protocol for it.  It is written in FP-RISC (`std/uart`, `mods/timer`
  are the existing ones).  (today, partly)
- IRQs: bound to an actor (`Sys.timerBind`, the aux-hart bridge);
  delivered as a message; `IRQ_MAX 64` today (decide).  `[test: tests/timer.fpr, tests/uartsvc.fpr]`
- DMA / device memory: granted as a typed region, never a raw address
  in app code.  (decide)
- Registers: `reg32 dev off` today; 2.0 -- only inside drivers.
  (decide)

### 15. What a process is

- A `.qa` image with a manifest; loaded at a slot; owns an arena;
  memory comes home when it exits.  (today)  `[test: tests/apps.fpr, tests/memory.fpr]`
- Fixed slot base `0x4_0000_0000`, `QOS_SLOT_SIZE 16 MiB` per image,
  8 x 4 MiB plugin sub-slots: 2.0 sizes images and plugin regions from
  the manifest.  (decide)  `[test: ]`
- Plugins: a library image attached to a running shell, linked against
  the shell's symbols; the gate refuses drift.  (today)  `[test: tests/livereload.fpr, tests/sysdisk.fpr]`
- The disk IS the system: `sys/live` records replay the live set on
  boot; no compiler needed at boot.  (today)  `[test: tests/sysdisk.fpr]`

### 16. Memory

- One memory actor owns the buddy; the runtime requests blocks by
  message; an app owns its arena; blocks come home.  (today)  `[test: tests/memory.fpr, tests/bigfree.fpr]`
- Sizes: `FPR_SLAB_SZ 256 K`, `FPR_MSG_SLAB_SZ 64 K`, `FPR_STACK_SZ
  256 K` -- machine defaults; 2.0: per app from the manifest, the
  machine's total from the DTB / host.  (decide)
- What is promised when memory runs out: refuse the grant, the
  requester gets `Err`, never a silent wrap or a hidden kill.  (decide)  `[test: ]`

### 17. Storage

- QLOG: an append-only page log; `apps/<id>.qa` records; a kv per app
  (`qos-store/<id>.kv` on qosp).  (today)  `[test: tests/qdisk2.fpr]`
- Disk size: today from the image; 2.0 from the device.  (decide)

### 18. Time and scheduling

- `mtime` at 10 MHz is the clock; `Sys.sleepUs`; `STick` pacing in
  MVU.  (today)  `[test: tests/timer.fpr]`
- Hart count: `FPR_NHARTS` compile-time today; 2.0: discovered.
  (decide)  `[test: ]`

### 19. The ABI

- `QOS_ABI_VERSION 12`, `codegenRev 8`: a `.qa` carries both; a
  mismatch refuses to load with both numbers printed.  (today)  `[test: check-all "QAR2 process load"]`
- 2.0: bump to v13 once, then frozen.  A change = a new version + a
  compat note + a migration.  (plan)

### 20. Hosts and targets

- Systems: `--system=bare-metal | qos-native | qos-portable | posix`.
  The matrix: profile builtin runs on bare-metal only; sol on posix only
  (the VM); base and extbase on every system whose HAL grants what they
  use.  The 1.x spellings of a system as a profile
  (`--profile=bare-metal|qos-native|qos-portable|bare-metal-builtin`) were
  removed on 25 Dec 2026 (pre-1.0 audit N3): each is refused with its
  replacement named.  `--profile=base` is a profile and stays.  (decided)
  `[test: tests/check_profiles.py]`
- The posix system (`--system=posix`, `fpr build`): an ordinary executable
  for the machine the compiler runs on, the core runtime linked with a
  libc HAL; harts are pthreads (`FPR_HARTS`).  Exit status = main's Int
  result, else 0; a panic is 1.  Nothing is echoed at exit.  (today)
  `[test: tests/check_base.py]`

- qosp (Linux x86-64, macOS arm64, Linux a64 cross) hosts one `.qa`;
  virt (QEMU) boots the native kernel; a board target is the 2.0
  addition (docs/2026-09-12-V2.md workstream 4).  What each host promises of the
  HAL table (`qos_abi.h`, 26 entries): (write it down per host).  `[test: ]`

---

## Part III -- the tools

- `fpr compile | sol | stdcheck | commit | versions | push | pull`,
  `qos.py build | run | new | pack | dev | serve | native | disk |
  commit | lock | release | test | install | clean`: the names and
  flags are part of the contract from 2.0.  (plan)
- The workspace: nothing a run does writes into the tree; `.qos/`
  under the invoking directory.  (today)  `[test: qos/tests-host/install-check.sh]`
- The `#:` directives a program may carry: `name`, `expect`, `plugins`,
  `host`, `music`, `disk-mb`, `fprd`, `version`.  (today)  `[test: ]`

### Sol installed runner and recovery state (2026-10-29)

The versioned Sol launcher resolves libraries beside its real runner, independent
of cwd. Importer-relative modules precede the home and explicit FPR_PATH roots.
Sol AST pins are per-file BLAKE3 (`#b3:`) drift checks, distinct from the native store's
transitive package identities. New journals live in a private writable state
root rather than beside source; dead-owner target locks retain absolute recovery
paths across scripts/cwd. `sol state` inspects retained state; `sol recover`
replays dead-owner journals, leaves live owners alone, and retains fences on
replay I/O failure. See the [installation contract](archive/2026-10-29-SOL-INSTALLATION.md)
for paths, legacy recovery, at-least-once external work, maintenance and migration.
`[test: tools/sol-install-check.py, tools/sol-effects-check.py]`
