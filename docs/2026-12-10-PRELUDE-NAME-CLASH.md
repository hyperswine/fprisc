# A program's definition with a prelude function's name

10 December 2026. Kind: implemented (compiler diagnostic), on branch `prelude-names`.

## Cause

The loader (`compiler/Modules.hs`, `loadProgram`) qualifies every imported
module's names by its hash, but the root program's names stay unqualified,
and the prelude is spliced in front of them as one flat list. All clauses and
signatures of one name are one function, so a program that defines, say,

```
serve : Int -> String -> Int .
serve port name = port.
```

was typed together with the prelude's `serve` (`core/prelude.fpr`). The user
saw four unification errors (`declared type of serve: cannot unify ...`,
`vector definition of serve: cannot unify ...`) and nothing said that the
name belongs to the prelude. The Sol VM's own pipeline already refused this
case against its prelude (`sol-vm/Sol/Main.hs`, `prelude-name`); the native
pipeline did not.

## Change

`compiler/Compile.hs`, right after the program is loaded: a root top-level
definition (`TBind`) whose name the prelude defines (`core/builtin.fpr` and
`core/prelude.fpr` after `mergePreludeParts`) is refused with one error per
name, before inference, for example

```
error: prelude_name.fpr:3: serve is defined in the prelude (core/prelude.fpr:490); a program cannot define it again: choose another name
```

What is not refused:

- a name in an imported module: it is qualified by the module's hash, so
  `std/http`'s `serve` or `std/math`'s `log` keep working when used;
- a `--lib` build, whose file is compiled as a module;
- a name the prelude or a `--foreign` file only declares with a bare
  signature (a foreign primitive): there is no prelude definition to join,
  as in the Sol rule;
- a bare signature in the program for a prelude name: it defines nothing.

Opening a std module that reuses a prelude name directly as the root
(`fpr compile --check-only std/http.fpr`, as an editor does) was already
refused with the unification errors; it now gets the one clear error. Making
such a check treat a `main`-less root as a module is left open.

`examples/printer-dashboard/printcheck.fpr` defined `ask` (a prelude
function) and so did not compile; its function is now `askCamera`.

## Checks

- conformance case `tests/conformance/prelude-name-clash.fpr` with
  `.refused`;
- `make unit-tests`, and the Sol checks: `conformance`, `std-golden`,
  `stdcheck` and the whole `tests/run.sol` suite (results in the commit's
  report).
