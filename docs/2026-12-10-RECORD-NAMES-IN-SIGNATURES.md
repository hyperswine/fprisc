# Record names in signatures across modules (10 December 2026)

Kind: defect fix.

## The defect

A signature outside the module that declares a named record could not use
it. With `UI = use "std/ui".`, `s : UI.Stack .` failed with
`cannot unify Stack@<hash> with {gap : Int, pad : Int, ...}`, and a
projection `.gap` on a value typed `UI.Stack` failed the same way. Inside
std/ui the same signature was accepted.

## Cause

The module loader (`compiler/Modules.hs`, `renameTops`) qualified every
module-level type name with the module's hash except a named record
(`TShape`), which it left bare as "structural: never qualified". A
reference through an import alias is qualified all the same: `UI.Stack`
becomes `Stack@<hash>`. The checker's record-name table
(`Infer.inferTopsSession`, `aliases`) was keyed by the bare `Stack`, so the
qualified reference never unfolded to its fields and stayed an opaque type
constructor. Inside the declaring module both sides were bare, which is why
it worked there. A record field typed `Media.Player` only looked accepted
because nothing projected through it. The Sol loader (`sol-vm/Sol/Lang.hs`)
already qualified record names; the native loader was the odd one out.

## Change

- `renameTops` qualifies a `TShape` name like any other type name
  (`Stack@<hash>` in a module, bare in the root program).
- `unitDefinedNames` lists record names, so a module's own references to
  its record (`stack : Stack .` in std/ui) qualify to the same name.

The record stays structural: the name is an abbreviation that unfolds to
its fields, so records with the same fields from different modules (or the
root) are still the same type. As a side effect, two modules that both
declare a record of the same name no longer share one table entry (the
last one used to win for everyone).

The shared table also let a module name another module's record without
its alias. One std module did: `std/media.fpr` wrote
`renditionLabel : Txt -> ...` for std/ui's `Txt`. It now writes `UI.Txt`.
A scan of every tracked `.fpr` file's signatures and record and type
declarations found no other bare use of a record declared elsewhere.

## Checks

- `tests/conformance/record-name-across-modules.fpr`: signatures, a record
  literal, a record update, a projection and a local record with the same
  fields, all through `std/geom`'s `Point` and `Rect`. The compiler before
  the fix refuses it.
- The repro (`s : UI.Stack .`, `w = { UI.stack | gap = 2 }`) prints `0 2`.
- `make unit-tests`; Sol checks `conformance`, `std-golden`, `stdcheck`,
  `std-contracts`.
