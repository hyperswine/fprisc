# The module hash no longer moves with a comment (12 December 2026)

Kind: record of work and of a decision. Applies to 0.24. The owner agreed to
option A below on 12 December 2026; no pin outside this repository has been
changed yet.

## The defect

A module hash is documented as taken over a position-free syntax tree
([BLAKE3 module hash](2026-12-09-BLAKE3-MODULE-HASH.md)). It was not. Restoring
comments in QOS (`bcb214f`) changed the hashes of `std/blockio`, `std/fs`,
`programs/mods/epclient` and `programs/mods/files`, and forced eight new module
versions with no change of code.

Two kinds of position were left in the hashed printout:

| source form | what leaked |
| --- | --- |
| `fn _ -> …` | the parameter is named `_$OFFSET` by the parser |
| `fn (a, b) -> …`, `fn {x, y} -> …` | the parameter is named `$lpOFFSET` |
| `case` with a `when` guard or an `as` pattern | the scrutinee is named `$case_scOFFSET` |
| `if` or `case` inside a signature's contract, or a `Refine` predicate | the parser's source marks (`SMark OFFSET`): `stripPosTops` erased them from definitions only |

OFFSET is the character offset in the file, so a comment anywhere above the
form moved the hash, and the hash of every module that imports it. The other
names the parser makes (`f#fall0`, `$as_v`, `_$result`) count or are fixed, and
hold no position. `Sol.Mod.hashAST` used the same parser and the same
`stripPosTops`, and had the same defect in every form.

The contract marks leaked into two more places, fixed by the same change: the
signature `fpr commit` compares (a comment could turn a patch into a major
version), and the contracts in a plugin's interface stamp.

## The fix

`Frontend.Traverse.identityTops` is now what both hashes are taken over. It
erases the marks everywhere, then renames each offset name to its prefix and
the number of its binder in the top-level item (`_$0`, `$lp1`). This happens
only for the hash: the tree that is compiled keeps its names, so generated code
does not change. (A cached unit is keyed by its Core as well as by its module
hash, so two layouts that now share a hash do not share a stale unit.)

A module with none of those forms, importing none, keeps its hash.

Test: `tests/sol-checks/module-hash-positions.sol`, eleven forms, each hashed
with and without comment lines, by `fpr` and by Sol; and six modules that must
stay different. On 0.23.0 all 22 hashes move; now none does.
The whole push tier of `tests/run.sol` passes on the branch (macOS arm64).

## What it does to existing pins

A pin to an affected module no longer matches, whether the module is a working
file or a blob in `.fpr/store`. Both the old and the new hash are written
`b3:` and 32 digits, so the loader cannot tell an old pin from a wrong one. It
refuses either, and the message now mentions `fpr repin`.

`fpr repin` recognises the 0.19 to 0.23 hash by recomputing it
(`Modules.positionalHashAST`, frozen, the way `legacyHashAST` is for the FNV
hash), and so maps a pin only to the code it named. It moves pins, store
blobs, `versions.db` and, newly, `fpr.toml` dependencies. A `b3:` pin that is
current is left, and one that names nothing in the tree is left and listed.

Measured on a clone of qos at `d479563`, not on the checkout:

- 40 hashes moved, 147 files rewritten, 40 of 129 blobs renamed; a second run
  changes nothing.
- One blob was left: `b3-1876667a…`, which a pin cannot load on 0.23.0 either.
- `fpr check` of the 76 files in `programs/` and `programs/mods/`: the verdicts
  and messages are those of 0.23.0 before the move. 40 pass. 36 fail in both,
  mostly because `check` was run on single files without qos's own build set
  up, so for those the trial shows nothing. Without `repin`, 14 of the 40 stop
  loading. qos was not built or booted, and its submodule `external/qos-guishell`,
  which holds pins of its own, was not in the clone.

A second trial, in review, on a clone of qos at `190b351` with qos-guishell
(`0ba78bc`) checked out inside it: 48 hashes moved, the submodule's four pins
among them, and nothing but pins changed in the 148 files. Every pin found its
blob. With the branch's compiler the module versions, the host, a packed
bundle, the native fixtures and the rv64 and rv32 process images all built and
ran, as they did with 0.23.0 before the move. 303 files gave the same
type-check verdicts in both (259 pass). The review also put a comment line
above every line of each of the 82 std modules: no hash moved, where 12 did on
0.23.0.

`fpr.lock` in qos is generated (`sol tools/fpr-lock.sol write`) and has to be
written again after a repin.

## Nominal types

A type is `T@hash`, so a module's types take its new hash. Within one build
that is invisible: everything is compiled from source under one compiler.
It matters where two separately built artifacts meet: a plugin or a process
image built by 0.23 against an affected module does not match a host built
after the change, and has to be rebuilt with it. A hash kept outside a source
tree (in stored data, or a module alias used as a string) is not found by
`repin`.

## Options for migration

| | what existing pins see | cost |
| --- | --- | --- |
| **A. Same `b3:` form, refuse, `fpr repin`** (this branch) | affected pins are refused until the tree is re-pinned; the rest keep working | one command per repository, in the commit that moves it to the new compiler; an old pin looks like a wrong one |
| B. New form (`b3p:`), refuse `b3:`, `fpr repin` | every pin is refused, affected or not | clearer refusal; every pin, blob, `versions.db` line, `fpr.toml` and tool that reads `b3:` changes, for modules whose hash is the same |
| C. Accept either hash for a pin | nothing breaks | the old printout becomes part of the loader for good; each module is hashed twice; the store and the identity table need both names; a comment can still break an old pin |
| D. Fix nothing, document it | nothing | comments keep forcing versions; contradicts the 1.0 semantics page |

**Decided: A, in the next minor release (0.24), before 1.0.** It is the
smallest change that ends the problem, it follows the precedent of 9 December
(a hard cut with a command), and only qos (with its guishell submodule) holds pins in number: 634 in
its `.fpr` and `.in` files, against 7 in this repository. C buys a soft landing that one command makes
unnecessary.

Steps:

1. Merge, and release 0.24.
2. In each pinning repository, in the commit that moves its compiler pin: run
   `fpr repin` from the directory holding `.fpr`, write `fpr.lock` again, and
   rebuild plugins and images together. qos-guishell pins modules that qos's
   store holds, so it is re-pinned from qos's root with the submodule checked
   out, and committed in its own repository first. The commit must carry both, since 0.23
   refuses the new pins and 0.24 the old ones.
3. Do not run `repin` with a compiler the repository is not moving to.

Open for the owner: the semantics page still has "what is frozen about the hash
input?" as undecided ([section 9](2026-11-26-V1-SEMANTICS.md)). This is the
second change to the hash in four days; freezing the printout itself, rather
than the compiler's `Show`, would make it the last.

## Also changed here

- `std/layer-identities.tsv`: 28 rows added, the 0.19.0-dev modules whose hash
  moved, under their present hash, so a re-pinned std blob keeps its layer. No
  row was edited. The table has no rows for std as released in 0.20 to 0.23, so
  blobs from those were unclassified before this change and still are.
- `tests/layer-gate/store`: its one std pin, moved with `fpr repin`.
- `tests/sol-checks.tsv`: `repin` is now listed. The check existed but was in
  no tier, so CI never ran it.
