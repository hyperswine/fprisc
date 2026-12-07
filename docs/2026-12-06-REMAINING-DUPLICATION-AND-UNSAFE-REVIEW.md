# Remaining duplication and unsafe declaration review

Status: review, not an implementation mandate. Baselines: FP-RISC `4baad99` and QOS `7b139a1`; checker probes below were on local checkouts with `fpr 0.19.0-dev`, before those heads. Recheck the selected candidate at its project’s release pin.

## Consolidate where there is one contract

- **Native optimizer and lowerer.** The [consolidation roadmap](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md) already orders the work. The ordinary surface-to-Core compatibility fallback is [retired](2026-12-06-NATIVE-DESUGARING-CENSUS.md); do not reopen it, and do not confuse the explicit replacement-clause API with the ordinary path. What remains is typed and erased optimization, normalization, eligibility comparison, representation/worker planning and backend fallback. Start with string-chain folding, remaining erased-only inlines and the duplicated let-normalization outside constructor reuse. Report fresh per-path counts and allocations on Logbook and the P0 corpus before and after. Keep full compiler conformance, including strict rebinding, eager-cycle rejection and once-only closure selection. Pair every ABI-changing slice with QOS; keep the Sol VM a distinct execution target.
- **Descriptor wait.** [Poller](../std/poller.fpr) and [Readiness](../std/readiness.fpr) duplicate watcher creation, wakeup/retirement and fallback machinery. Share lifecycle before replacing a public API. Poller supports multiple waiters on a descriptor; Readiness adds directional waits, deadlines and acknowledged cancellation. Test simultaneous readers, ready-versus-cancel race, descriptor reuse after cancellation, owner shutdown and failure to open the watcher. Check users such as HTTP/TCP/Live and Transport through their own entry points.
- **Ordering and JSON.** Keep the ordered-document and map-backed JSON models separate. The QOS copy of ordered JSON is a compatibility migration, not a reason to fold those two data models together. Prefer a measured standard algorithm to another unproved merge sort.

## What the unsafe scan means

A lexical census on tracked files (excluding dependency snapshots and generated/output trees) found 438/772 FP-RISC source files and 101/270 scripts with a marker or signature in the sampled FP-RISC checkout; 282 had blanket markers. In the sampled QOS checkout the counts were 258/329 and 55/91, with 202 blankets. These counts include fixtures and intentional uses; they are not the number of fixes or a security audit.

The scratch pass found 60+ files that still passed the static checker with only the blanket removed; most were fixtures. Other scratch probes: HDL’s verification script accepted structural measures for three list walks; QOS’s SDK sort accepted a wrapper around the standard sort; FP-RISC’s [sortuniq](../sol/scripts/text/sortuniq.sol) accepted the standard sort plus tail-recursive deduplication on an actual list subterm. The last variant matched original stdout and success status for sort/uniq/uniqc across four fixtures (empty, repeated keys, mixed case/UTF-8 and no trailing newline). These were not merged or qualified against every release. QOS’s trust-list review is tracked separately in [QOS #66](https://github.com/hyperswine/qos/pull/66).

## Acceptance for the open work

1. Re-run the unmodified program at its actual project pin and target. Account for baseline failures rather than counting them as failed removals.
2. Remove a blanket without changing behavior where possible. Preserve explicit unsafe negative controls. When removal exposes a pure traversal, prefer an actual subterm or measurable scalar countdown over moving the unchecked function into a trusted module. For QRepo, start with straight list walks in the text module before mutual descent across JSON objects; do not treat its whole merge suite as a one-line fix. Do not reland already-proved Terra II walks.
3. Check the intended import closure and observable behavior, not just an isolated helper. For scripts, distinguish `sol --check` from execution; never run flash, deployment or other external stages merely to audit declarations. A checked script may still perform effects.
4. Keep narrowly scoped unsafe at genuine unchecked FFI, hardware, or externally asserted undo boundaries. Do not claim that accepting the program proves it cannot trap, violates no resource ceiling, or is a sandbox.
