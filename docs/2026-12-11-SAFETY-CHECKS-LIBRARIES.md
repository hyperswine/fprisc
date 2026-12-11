# The safety checker now analyses the prelude and std (11 December)

Record of work.

## The hole

Rule 1 (recursion must be measured or marked `unsafe`) skipped every
"blessed" name: the prelude (`core/prelude.fpr`, `core/builtin.fpr`), the
allow-listed std and `sol/lib` modules, and the platform's
`core/trusted-modules.txt`. `compiler/Safety.hs` built its list of required
marks as `S.filter (not . blessed) recursive`, so a planted
`loopyX n = loopyX n` in the prelude or in `std/option.fpr` passed
`fpr check`, even when called. The CI audit `std-hidden-unsafe.sol` runs under
`FPR_SAFETY_NO_TRUST` but still trusts the prelude, and never looked at
Sol's own prelude (`sol-vm/Sol/Preamble.hs`).

The allow-list was meant to stop *taint* at the library boundary (rule 2: a
program calling `List.foldl` need not be marked unsafe because `foldl`
recurses). It was never meant to excuse the library from declaring its own
recursion.

## The fix

`required` in `compiler/Safety.hs` now keeps every recursive name: rule 1 has
no library exemption. Rule 2 is unchanged, so blessed names still stop taint,
and "declared unsafe but analysis finds it safe" is still not reported for
library names (over-marking in a library breaks no program).

What the new rule found, all now marked:

- `core/prelude.fpr`: `parListChunks`, `parListJoin`, `parVectorJoin` (the
  parallel-map drivers; their time is the workers').
- Sol's prelude: `Int.powGo`, `Int.foldRange`, `Int.times`, eight `Str`
  helpers (`findFrom`, `indexFrom`, `wordsGo`, `wordsRun`, `trimL`, `trimR`,
  `mapGo`, `repeat`) and nine `List` ones (`append`, `each`, `take`, `drop`,
  `zip`, `range`, `genGo`, `genS`, `gbIns`). Struct fields take no
  signature, so each body moved to a marked top-level helper
  (`solIntPowGo`, `solListAppend`, ...) and the field calls it. The
  signatures are the inferred ones, polymorphic where the field was.

Every std module (each imported alone, ExtBase ones under
`profile extbase.`) checks clean under the new rule; so do the qos programs
tried (`programs/system.fpr`, `tests/timerroute.fpr`).

## Tests

- `tests/Diagnostics.hs`: recursion in a trusted name is still reported; a
  trusted marked function still does not taint its caller.
- Planted loops in `core/prelude.fpr`, `core/builtin.fpr` and
  `std/option.fpr` are refused.

## Unneeded marks in core and std

Audited with a scratch build that trusts no name, so a library function
needs a mark only if it recurses unproved or calls a marked function (the
rule user code gets), iterated to a fixed point over hello, every std module
and Sol's prelude. Of 105 marks in `core/` and 14 in `std/` (all in
`std/live.fpr`), the audit flagged four, and its cascade one more:

- Removed: `logEchoAt` (prints, no loop) and then `logEcho`, its only
  marked callee gone.
- Kept: `ask`, `logAnswer`, `serveTurn`. Each blocks on `receive` until a
  peer answers; the checker does not count `receive`, but a wait on another
  actor is an open-ended worst-case time, the reason the redundancy message
  allows a mark to stay.

The same audit lists 68 library functions that call a marked function but
carry no mark themselves (hidden unsafety, e.g. `parseInt`, `strTake`,
`Int.pow`); the allow-list stops their taint at the library boundary, so
programs are unaffected. The next section deals with them.

## Hidden unsafety: proofs first, then marks

Marking the 68 as they stood cascades to about 300 functions, because most
of the marks they inherit sit on loops that stop for an obvious reason. So
the roots came first: each marked loop got a measure wherever one can be
proved, and only what stayed unproved was marked, with its callers.

Proved. Behaviour is unchanged except where noted: tests of every rewritten
function, edge cases included, print the same on main's `fpr`.

- `core/builtin.fpr`: 39 loops proved; its marks went from 46 to 1. Most
  needed only the measure written (`listAppend`, `strCmpGo`, the `bytes*`
  and `wire*` walks). Others needed a small rewrite so a measure could be
  stated:
  - A loop bounded by `strlen s` takes the length as a parameter, since a
    measure's bound must be a named parameter (`wireDigits`, `parseSpaces`,
    `parseDigits`, `parseRest`, `strSufEq`).
  - Helper pairs that called each other with no descent in between are
    folded into one function, because every call in a recursive group must
    decrease. `strSufEqAt`, `parseDigit`, `listTakeGo`, `listDropGo`,
    `listPrefEqAt` and `listPrefEqCmp` are gone.
  - `utf8BadAt` and `utf8ReplaceGo` step by the width `utf8SeqAt` answers
    (0 to 4). A step bound from a call is outside the prover's linear
    fragment, so each width has its own arm (`i + 1` to `i + 4`).
  - `strIndexGo` has an unreachable `i >= ls` clause: it is the floor its
    measure needs.
- `core/prelude.fpr`: 12 loops proved (`modResolveFrom`, `logTrim`,
  `irqOwner`, ...). The module-compatibility walk behind `Mod.compatAt` was
  three functions calling round; it is one proved loop now
  (`modCompatRows`), with `modCompatRow` judging one row. No test reaches
  `Mod.compatAt`, so the old and new walks were compared on a table model:
  200,000 random module pairs, all seven answers seen, no difference. The 5
  marks the audit had found unneeded are gone (`logKeepLine`, `logLinesOf`,
  `logSeqOf`, `logSetKeep`, `logStaged`).
- Sol's prelude: 23 helpers proved, and the two trims are index walks (no
  substring per character). `wordsGo` and `wordsRun` share one walk,
  `solStrWordsAt`. The wire helpers carry the same measures as the native
  ones. Its marks went from 25 to 1. One behaviour change: `List.genS` with
  a negative count now answers `(s, [])`, as `List.gen` does. It used to
  wait for `n == 0`, which never came, so it looped forever.

Marked (unproved, or waiting on another actor):

- `core/prelude.fpr`: `parMapList` (its drivers wait on the workers);
  `log`, `logWarn`, `logErr` and `logPut` (they ask the logger actor);
  `sysIrqBind`, `sysIrqUnbind`, `sysLogSeq`, `sysLogSnap`, `sysLogKeep`.
- `std/live.fpr`: the serving chain above its marked actor loops:
  `serve`, `serveCached`, `serveConfigured`, `serveProjected`,
  `serveProjectedBody`, `serveProjectedNotify`, `serveRouted`,
  `serveRoutedStatus`, `routedWith`, `connection`, `dispatch`, `session`.
  Their record arguments are written as rows (`{ store : String | a }`).
  A signature hole would be monomorphic, and a closed record would refuse
  other apps. `std-hidden-unsafe:live:session` and
  `std-hidden-unsafe:live:serveConfigured` are off the known-failures list.

Kept, and why:

- `intPow` and Sol's `solIntPowGo` halve the exponent. Division is outside
  the prover's linear fragment.
- The actor loops and waits (`ask`, `logAnswer`, `serveTurn`, the irq and
  log routers, `std/live`'s `turnGo` and `reading`): their time is another
  actor's.

Limits:

- Struct fields take no signature, so a field that calls a marked function
  cannot carry the mark. In Sol's prelude these are `Int.pow` and
  `Int.powGo`. In the native prelude they are `Sys.irqBind`,
  `Sys.irqUnbind`, `Sys.logAt`, `Sys.logKeep`, `Sys.logSeq` and
  `Sys.logSnap`. Besides the four std functions in the next point, these
  eight fields are all that an audit trusting no name still lists. Before
  this pass it listed 68 functions and 31 fields.
- For std, taint stops at the prelude, as it does for programs:
  `FPR_SAFETY_NO_TRUST` still trusts the prelude, and `std-hidden-unsafe`
  checks std against that. So `List.parMap`, `List.parMapReduce` and the
  `std/vector` pair stay unmarked even though `parMapList` and the vector
  drivers are marked. Marking them makes that check call the marks stale.
