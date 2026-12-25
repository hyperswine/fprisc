# What a cost verdict says

Implemented 24 December 2026: phase 0 (0a to 0e) of the
[WCET intent](2026-12-12-WCET-TARGET-MANIFEST-INTENT.md), which closes the gaps G1 to G4,
G6 and G7 of the [WCET review](2026-12-10-WCET-REVIEW.md) as far as abstract operations go.
Its recommendations were followed: D1 (b), D3 (b), D4, D5, D6 (warn) and D7 (a side record).
Region placement and the generated code read none of this and did not change.

## The verdicts

```
fact : (n : Int | measure n) -> Int -> Int | work fact <= 6 * max 0 n + 6 .
fact n acc = if n <= 0 then acc else fact (n - 1) (acc * n).
```

**Before,** this printed `PROVEN`, although the product soon needs a big Int, whose
multiplication takes time and memory with its length. **Now** it prints

```
fact: declared work <= 6·max(0, n) + 6   derived 6·(max(0, n) + 1)
      CONDITIONAL (holds while every Int stays small; unbounded Int: fact *, fact -)
```

| Verdict | Means | `fpr build` | `fpr commit` |
| --- | --- | --- | --- |
| `PROVEN` | holds for every argument the function accepts | accepts | accepts |
| `CONDITIONAL` | holds while the named operations stay on small Ints | accepts | refuses, for the module's own bounds |
| `OVER`, `UNPROVED` | exceeded, or not derivable | refuses | refuses |
| `ESTIMATE` | a time from a manifest's `ns_per_op`, one price for every operation | accepts within the budget | |

A small Int fits the tagged word: 63 bits on a 64-bit target, 31 on a 32-bit one. An
operation is proved small from constants, stated ranges, tests on the way to it, lengths
(nothing is longer than the address space) and measures, which bound how far a counter can
move. To turn a `CONDITIONAL` bound into a proved one, state a range, as in
`(n : Int | n >= 0 and n <= 1000)`, or use `I32` or `I64`. A constructor field declared with
such a range counts as well. 17 bounds of `std/math`, `std/std` and `std/order` stay
conditional, because those functions take Ints of any size.

## Runs that stop themselves

A bound is for a run that returns. The report names, under each function, the places where
one can stop: an unproved precondition, an integer division by what may be zero, an index
that may miss, and `error`.

```
quot a b = a / b.
stop n = if n > 3 then error "too big" else quot n (n - 1).
```

```
  stop      work  <= 6
            alloc <= 0 bytes
            while every Int stays small (unbounded Int in work: quot /, stop -; alloc: quot /, stop -)
            not for a run that stops itself (quot (/), stop error)
```

A function with a time budget may not reach a check nobody proved
([v1.0 semantics](2026-11-26-V1-SEMANTICS.md) §7, rule 3). It is refused at that check:

```
in quot: (/) requires (divisor != 0), which is not proved here (stop has a time budget:
guard the divisor, or state it as a precondition of quot)
```

## Prices

Every vector operation, bit operation and comparison was one step and no memory, or unknown.
The report now prices what each does. `n` is a length, `c` the columns that hold a row
(1 for an Int, one a field for a tuple or a record), `f` a function's own cost.

| Operation | Work | Bytes |
| --- | --- | --- |
| arithmetic on `I64` | 1 | 24: an `I64` is a cell on a 64-bit target |
| arithmetic on `I32`, `F32`, `F64` | 1 | 0 on a 64-bit target; 16, 16 and 24 on a 32-bit one |
| `==`, `!=` on scalars and rows of them | 1 a part | 0 |
| `==` on Strings, `strCompare` | the shorter length + 1 | 0 |
| `xs ! i` | `len xs + 1`, or `k + 2` for a literal `k` | 0 |
| `String.sub s i n` | `min(len s, max(0, n)) + 1` | the same + 16 |
| `Vector.len`, `get` | 1 | 0 |
| `Vector.set` | n + 1 | 8n + 8 |
| `Vector.push` | n + 2 | 8n + 16 |
| `Vector.fromList`, `map` | 2n + 1, n(1 + f) + 1 | 8n + 8, and f's |
| `Vector.toList` | n + 1 | 24n |
| `Vector.Lin.get` | 1, or 1 + c for a row | 24, and the row's cell |
| `Vector.Lin.set` | 1, or 1 + c | 0 |
| `Vector.Lin.push` | as `set`, + c·n | what a full column needs to grow |

- **Bytes are what is requested.** The allocator adds an 8-byte prefix to a cell and rounds
  it up to 16. `cost_prices.fpr` runs each operation and compares it with that rule: none takes
  more, and eighteen take exactly that.
- **Sizes reach a caller.** A length is kept through `let`, through a field of a parameter
  (`len b.#0`, or by its name for a record: `len m.notes`) and through a recursion that hands it on, so a loop of `Vector.set` shows its
  quadratic cost and `Bytes.crc32 b` is `107·(len b.#0 + 1) + 9`. Of the functions in the
  122 programs of `tests/std`, `tests/base` and `examples`, 383 have a bound with no unknown
  in it; it was 368.
- **`min(a, b)`** appears where two bounds hold at once. A declared bound may still use
  only `max`.
- **Still unknown (`ω`):** `==` on lists and other values whose type does not fix their
  size, `print`, `str`, `strJoin`, `^`, the hash and comparison functions a `Map` carries,
  the experimental vector kernels, `Sys.loop`, and the size of a result nobody declared.

## Commits

A bound is proved against a cost model, and the model can change. `Cost.costModel` numbers
it (now 2), and `fpr commit` appends `b3:HASH cost-model N` to `.fpr/attested.db` for a
version that declares bounds. Module hashes do not contain it, so a new model moves no pin.

A commit whose own bounds may rest on a pinned version checks that version again when its
record is older or missing. If the bounds still hold, the new record is written; if not:

```
commit refused: f.v1.0 was committed before cost models were recorded, and its bounds do not
hold under cost model 2 (above); nothing was written
  fix: commit a version of f whose bounds hold, then: fpr pin g.fpr --update=f
```

Committing the same content again checks it under the present model too. Keep
`.fpr/attested.db` in version control beside `versions.db`; without it nothing breaks, and
the versions are checked once more.

## Sol, manifests and the editor

- **Sol** does not check bounds. It now says so, naming them; `fpr check` on a `.sol` file
  counts it as a warning.
- **Manifests.** A report says that `ns_per_op` is a placeholder. `machine/tangnano20k/fprisc-48.fprt`
  is an unqualified manifest for that preset. Cycle bounds come from
  [`fpr wcet`](2026-12-12-FPR-WCET.md).
- **A program** reads a function's proved cost as text with
  [`@f.cost`](2026-12-24-TYPED-WRITE-APIS.md): what the report says, or why there is none.
- **The editor's report** is version 2: the status `conditional`, the list `assumes`, and a
  `min` operator ([its page](2026-11-09-RESOURCE-EDITOR-IMPLEMENTATION.md)). The language
  server reads versions 1 and 2.

## Tests

- `cost-verdicts`: which bounds are proved, which assume small Ints, where a run can stop,
  budgets over unproved checks, estimates, Sol's warning.
- `cost-prices`: 25 lines of the report, and 62 measurements of the heap.
- `commit-costs`: a conditional bound is refused, the record, versions checked again.
- `cost`, `std-contracts`, `pagination`, `ideal`, `result-sizes`: as before, with the new
  verdicts. `std-contracts` names the functions that may be conditional.
- `TypedProgram` (unit): each inequality the prover accepts with a `min` in it, against
  brute force over signed values; what an operation's label says it works on.
