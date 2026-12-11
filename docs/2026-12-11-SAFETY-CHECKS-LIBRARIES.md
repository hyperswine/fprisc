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
programs are unaffected. Not changed here.
