# Native desugaring fallback census

6 December 2026. First measurement for [consolidation Step 1](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md). FP-RISC checkout based on `d45ab229`, QOS `8f4cfe3`, Apple Silicon host. The measurement counts source definitions reported by the native compiler as taking compatibility desugaring. Later fallbacks from typed to erased **backend lowering** have separate counters.

| Workload | Native compiles | Changed-owner clauses | Compatibility-only structure expansion | Other planning declines |
|---|---:|---:|---:|---:|
| P0 corpus, every entry in `tests/pipeline/corpus.json` | 23 | 0 | 0 | 0 |
| Standard library, one reflective hosted program per tracked `std/**/*.fpr` | 86 | 0 | 0 | 0 |
| QOS Native RV64 kernel, `programs/system.fpr` and imports | 1 | 0 | 0 | 0 |

The library probes read the image's module table. This forces emission of imported definitions, including exports with no static callers. A wrapper that only imports the module and returns zero let the compiler omit most of those definitions. The first sweep also exposed a stale declaration in the deprecated `std/checkdemo.fpr` example. Its `main` computes an integer, and its inclusive range recursion decreases `hi - lo`. Both copies now record that measure and return type, and supply identity bodies for the two postcondition declarations that the native linker resolves. Both pass `--stdcheck`; the standalone program returns 120 (5 factorial).

## What the measurement allowed us to retire

A `CheckedUnit` can only be constructed by projecting the source of its own inference run. Imported units can therefore select their plans by owner, and structure specialization can build templates directly from those plans. Both previously serialized and compared source clauses to establish an identity already guaranteed by construction. The API that accepts caller-supplied clauses still compares their actual bodies. The changed-body regression checks that a replacement returning 7 cannot inherit the original body's typed annotations.

The native driver now imports constructor, record and field layout calculations from `Compiler.DataLayout`. The legacy module re-exports the same functions for existing clients.

## Counterexample from the initial census

In the initial census, `entry n = ignored = ignored; fn x -> x + n.` reached legacy desugaring and the strict native backend subsequently rejected the unresolved self-reference. The original remark incorrectly attributed this to structure expansion. That counterexample led to the source-level check below.

## Recursive locals and native fallback retirement

Native compilation now closes and erases only checked definitions. A parameterized recursive local or a binding initialized directly by a lambda uses typed Core's existing recursive-function representation. A computed initializer may evaluate a selector, match a pattern or execute a block prefix before returning its function. The compiler gives each selected recursive lambda a private self binding with the captures in scope there. Selection runs once, including side effects. Subsequent calls re-enter the selected closure.

For example, `loop = if forward then (fn x -> if x == 0 then 0 else 1 + loop (x - 1)) else (fn x -> x)` selects a function when the binding is evaluated. If a previous `x` is in scope, a strict rebinding such as `x = x + 1` reads that previous value. With no previous binding, the same expression is an eager cycle and fails during checking. Self-references in unsupported computed forms also receive an initializer diagnostic; the compiler does not defer their execution or invent a default value.

The ordinary compiler no longer passes declined definitions to legacy desugaring. A missing checked plan is reported with its owner. At this checkpoint the explicit migration API for caller-supplied replacement clauses retained the legacy desugarer. In the integrated pipeline, selection rejects replacement clauses that differ from their checked owner. This change addresses surface-to-Core desugaring; the later erased-Core optimizer and backend lowering have their own retirement gates.

### Verification after retirement

- All 53 compiler unit suites passed. The standard-library golden run passed all 64 cases, including strict rebinding of a linear map and replacement of a supervised actor handle.
- A hosted executable selected between two capturing recursive lambdas. Two initializations printed two selector messages; four calls returned `((13, 11), (13, 9))`. A separate eager self-read was refused by `fpr check` with the binding name.
- With QOS synchronized to `da2b0c1`, the module and desktop checks passed, all 18 release module commits were reproducible, and eight QEMU kernel fixtures passed. Portable SDK staging built a counter plugin and a process image. The host ran the bundled hello program. The RV32 and RV64 process-image suites each passed image execution, refusal and width checks.

## Reproduction

From the FP-RISC root with `make fpr` complete, these commands collect per-workload remarks in fresh directories. Set `q` to the QOS checkout.

```sh
set -eu
root=$PWD
q=$(cd ../qos && pwd)
work=$(mktemp -d)
export FPR_HOME="$root" FPR_PATH="$root"
compile() {
  case_dir=$1
  shift
  mkdir -p "$case_dir"
  "$root/fpr" compile --remarks=json "$@" "$case_dir/out.s" >"$case_dir/log" 2>"$case_dir/remarks"
  grep -q '^{"remarkInputsVersion":' "$case_dir/remarks"
}
jq -r '.entries[].source' tests/pipeline/corpus.json >"$work/p0"
while IFS= read -r src; do
  compile "$work/p0-cases/$src" --system=posix "$src"
done <"$work/p0"
git ls-files 'std/*.fpr' >"$work/library"
while IFS= read -r src; do
  dir="$work/library-cases/$src"
  mkdir -p "$dir"
  printf 'Module = use "%s".\nmain = Mod.rows (0 - 1).\n' "${src%.fpr}" >"$dir/probe.fpr"
  compile "$dir" --system=posix "$dir/probe.fpr"
  grep -q "module table is read by name" "$dir/log"
done <"$work/library"
FPR_HOME="$q" FPR_FOREIGN="$q/core/foreign.fpr" compile "$work/qos" \
  --system=qos-native "--prelude=$root/core/prelude.fpr" "$q/programs/system.fpr"
find "$work" -name remarks -exec jq -Rr \
  'select(startswith("{\"remarkVersion\"")) | fromjson | select(.reason.tag == "CompatibilityLowering") | [.file,.owner,.reason.detail] | @tsv' {} +
```

Root and imported-unit assembly matched byte for byte across all 23 P0 workloads, the 85 unchanged library probes and the QOS kernel. The repaired example was verified separately. Compiler-build fingerprints in unit filenames were excluded from filename matching.

The linked QOS kernel was built through `tools/build-native.sol`. Before and after the change, its loadable binary image had SHA-256 `2bfeac9056ebc4dc1e04200a601584fbe51b2f6d957a99d693dd7b4f90772f6f`. The focused compiler suites were `TypedProgram`, `TypedUnits`, `TypedStructs`, `TypedLayouts`, and `RegionInterfaces`.

The final compiler push-tier run completed all 50 checks with zero unexpected outcomes.
