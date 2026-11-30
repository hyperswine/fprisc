# Sol: Num.div answers an F64 (1 December 2026)

`Num.div` divides without rounding (`Num.div 7 2` is `3.5`), but it kept its type from before Sol
had floats, `Int -> Int -> Int`, through
[step 2](2026-11-27-SOL-F64-STEP-2.md) of the F64 work. A fraction could pass for an `Int`.

It is now `Int -> Int -> F64`, and so is `Numeric.div`; `Numeric.inexact` is `Int -> F64`. The
result is the same number, so no value changes. A script that used it as an `Int` is refused as a
type error. `F64 -> F64 -> F64` was the other candidate: it breaks more scripts and repeats what
`/` does on `F64`.

Migrated here: `mandel`, `interactive_script` and `csvmatrix`. The first two print exactly what they did;
`csvmatrix` was already refused by the safety check, through `sol/lib/matrix.sol`. No qos script is
affected. One coscad script that type-checked stops (`scripts/shelf-bracket-workflow.sol`, which
puts the result in a `JNum`); 81 of coscad's 94 already failed on F64 step 2.

`Try.parseNum` had the same hole: typed `String -> Result Int String`, it answered `Ok 2.5` for
`"2.5"`. It keeps its type and now answers `Err` for a fraction or an exponent, as `Try.parseInt`
does; `Try.parseF64` reads those. qos `tools/lib/json.sol` reads JSON numbers with it into
`JNum Int`, so at the next pin move it refuses a JSON number with a fraction until it holds reals
apart, as `std/jsondoc` does.

Check: `tests/sol-checks/sol-num-div.sol`.

Also here: `tools/generate_sol_web.fpr` and `tests/check_sol_web.cjs` read `sol-vm/Sol/`, where the
files moved, and the generator again produces the checked-in `sol/lib/webstyles.sol`, which had been
edited by hand.
