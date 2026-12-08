# Standard-library API review and layer enforcement

Date: 9 December 2026. Kind: review and proposal, not implemented. Reviewed main at `3745efa`.

## Verdict

Keep the four layers. The day-to-day API is mostly coherent, and std already checks its own import direction. The missing piece is a compiler contract: a user who deliberately picks Builtin should be able to tell why an import is refused, rather than taking an OS dependency by accident or discovering it at link time. Enforce that boundary before moving files or renaming modules.

## What the current tree guarantees

The [v1.0 core spec](2026-11-19-V1-CORE-SPEC.md) describes the intended split. For the current module inventory use [`std/layers.tsv`](../std/layers.tsv), not the spec's older module map.

| Layer | Current count | Intended boundary and examples |
|---|---:|---|
| Core | 3 | Language-level data and small helpers: `option`, `result`, `order`. The count is for std modules, not everything the language provides. |
| Builtin | 31 | Collections, text and data transforms, and bare-metal facilities: `list`, `map`, `jsondoc`, GPIO and board drivers. No dependency on OS services. Bare-metal access is not necessarily safe or available on every board. |
| Base | 28 | OS services and hosted execution: files, clocks, processes, actors, persistence and network protocols. HTTP and TLS belong here under the decided split. |
| ExtBase | 13 | App frameworks and tooling: MVU, UI, browser, live reload and games. |

[The hosted check on this revision](https://github.com/hyperswine/fprisc/actions/runs/48055798540/job/147440849507) reports 75 modules, 75 rows and zero findings. [The check](../tests/sol-checks/std-layers.sol) inventories std source and checks recognised `use` edges with a line scanner. It does not evaluate imports from applications, validate the assigned layers against primitive requirements, or apply the compiler's full resolution rules. [Q7's first PR](https://github.com/hyperswine/fprisc/pull/156) explicitly deferred compiler admission. [The deprecated app copies have since left std](https://github.com/hyperswine/fprisc/pull/176); do not schedule that move again.

## API: what to keep and what to improve

- **Keep the everyday vocabulary.** Data-last APIs compose with pipelines; `Option` expresses ordinary absence, and `Result` carries failures. `Map`, `SortedMap` and `FixedMap` deserve distinct names because hash traversal, key order and fixed capacity are different contracts. [`Map.Lin`](https://github.com/hyperswine/fprisc/pull/172) and [`Vector.Lin`](https://github.com/hyperswine/fprisc/pull/175) make ownership visible without needing a second vocabulary for every operation.
- **Split by what callers need.** [`std/digest`](../std/digest.fpr) makes the pure incremental digest inaccessible to a properly gated Builtin client because the same file also opens files. Expose the pure calculation at Builtin; keep the streaming file wrapper in Base. [`std/term`](../std/term.fpr) is another candidate: put terminal mechanisms in Base and consider moving the app loop to ExtBase. Check dependents before splitting either, and preserve existing pins.
- **Make failure and cost apparent.** `List.get` returns `Option`; persistent `Vector.get` traps and `set` and `push` copy. Add an obvious optional lookup, document the trap and copying costs in API help, and retain the fast operations with explicit contracts. Do not silently change a trap into absence. [`File.readBytes`](../std/file.fpr) still returns `String` at this revision. Migrate binary surfaces after native `Bytes` ([#181, open at review](https://github.com/hyperswine/fprisc/pull/181)) and the relevant native/Sol conformance tests, not as part of the layer gate.

## Proposed compiler contract

**Layers order dependencies. Profiles cap the dependency graph. Targets decide what can run.** A high-profile program may use a lower-layer module, but a Builtin declaration is not a portability, allocation or safety certificate. Keep the existing target and unsafe checks. For example, a Builtin GPIO driver may still need a specific board, and a Builtin collection API that exposes parallel work must either have a documented sequential implementation on Builtin targets or put that operation behind the higher-layer requirement. A passing import scan cannot decide either question.

1. **One catalogue.** Package the validated std layer table with each toolchain. The compiler and CI should consume the same data. Retain the current inventory check while replacing its edge scanner with actual parser/resolver results. An absent or unclassified module from the bundled std root is a toolchain error, not implicit Core. A user file named `std/file.fpr` is not bundled std solely because of its name.
2. **Gate the resolved graph before pruning.** In the native driver, [`Compile`](../compiler/Compile.hs) determines the effective root profile and [`Modules.loadDeps`](../compiler/Modules.hs) handles local, installed and pinned resolution. Retain each edge's source location and the resolved module's identity. Check std-to-std edges against their declared layers and check every reachable std module against the root profile ceiling: Builtin → Builtin, Base → Base, ExtBase → ExtBase, Hosted Sol → ExtBase for the *layer* check only. Sol's separate [import path](../sol-vm/Sol/Main/Imports.hs) should call the same policy; admitting a layer does not promise Sol implements each native primitive. A local helper or a dependency's own profile line cannot widen the root ceiling. Check unused imports too; do not let code elimination decide which source imports are legal.
3. **Preserve pins without bypasses.** Resolve identity first, including canonical paths and hash-pinned store entries. For bundled std pins, use a release-owned identity-to-layer map; do not reclassify an old pin by today's basename or accept it merely because it lives in a hash store. In an initial report-only rollout, enumerate historical std identities that cannot yet be classified. Supply the missing metadata before making those imports errors. Local and third-party modules need not be assigned a std layer for the first slice; their resolved imports are still walked. Recheck admission on a warm cache or include the profile and catalogue revision in its key.
4. **Make refusal actionable.** Report the importing line, required layer, active profile and shortest offending chain, with deterministic ordering. Keep it distinct from missing-file, unsupported-target and unsafe-call diagnostics. Suggest a lower-layer API when one genuinely exists; do not automatically widen the profile or rewrite a pin.

Illustrative diagnostic:

```text
src/main.fpr:3: profile builtin cannot import Base module std/file
  src/main.fpr:3 -> src/helper.fpr:2 -> std/file
  This profile allows Core and Builtin.
```

## Rollout and acceptance

| Gate | Evidence required |
|---|---|
| 1. Report-only, no layout changes | Run the resolver-backed audit on std, bare-metal board examples and QOS at its intended compiler pin. Record real violations, legacy identity gaps and intentional target restrictions separately; fix classification or split mixed APIs rather than adding an allowlist of upward imports. |
| 2. Enforce import admission | Builtin importing `std/list` and Base importing `std/file` pass the gate; Builtin importing `std/file` and Base importing `std/mvu` are refused. Exercise both direct and unused/transitive imports, identity via a pin, a lookalike local path, and the same graph under two root profiles on a warm cache. An injected upward std edge must fail independently of the app's profile. |
| 3. Check real entry points | Test project `fpr check`, native build, and the installed archive, not just the source tree. Confirm Sol uses the same rule while still reporting unsupported primitives separately. Test that a board-specific Builtin module passes the layer gate but is rejected on an unsupported target. |
| 4. Close mixed APIs one at a time | Start with pure digest vs file I/O. Require matching digest fixtures, a successful lower-profile import and a working Base file wrapper. Split the filesystem layout only after the gate and packaging tests pass; preserve public `use "std/…"` names and verified version pins. |

The first useful release test is a cleanly installed toolchain that accepts a Builtin parser, then refuses the same program after a helper acquires a Base file import, with no link attempt and no need to inspect std source. The review used source and hosted logs; the layer-enforcement fixtures above were not run.

### Keep a clean-store upgrade fixture

[#184](https://github.com/hyperswine/fprisc/pull/184) shows why hash parity is not enough. Two modules committed with 0.18.0 used `Point = { x : Int }.` and `Pos = Type (n : Int | n > 0).` With only the original blob and its pinned consumer present, `fpr check` passed on 0.18.0 and failed on a macOS build of the #184 merge. It reported a missing module even though the blob existed: parsing failed before the hash check. Both consumers passed when given equivalent `Shape` and `Refine` blobs at the **same** hashes. The same result held through a helper with the blob only in the toolchain home. An ordinary `fpr commit` of an updated module also failed when it tried to recheck the original blob.

Keep the original bytes in the installed-toolchain upgrade fixture. Test with no live module, both for a direct pin and through a helper. Verify that the store reader can load and hash-check the blob before asking the layer gate to classify it. I would keep legacy parsing scoped to committed blobs, not newly authored modules. If an older store format is explicitly unsupported, name the blob and its compatibility problem rather than reporting it as missing.

### Test the BLAKE3 migration through a real project

[#187](https://github.com/hyperswine/fprisc/pull/187) deliberately replaces 16-digit FNV pins with tagged BLAKE3 IDs. Treat that as an explicit upgrade. The layer catalogue must not infer that an old and a new ID name the same module without a verified mapping.

Reproduced on macOS with installed 0.18.0 and a build of the #187 merge (`8b80dd7`). The fixtures used committed blobs and removed their working copies. The new build was selected separately from the hash migration.

- **Manifest-only dependency.** A project that checked on 0.18.0 was refused by the new build, which recommended `fpr repin`. Repin exited 0, moved the blob and version row to BLAKE3, and reported zero rewritten files. `fpr.toml` was unchanged and the same project check still failed. Updating just the manifest hash using the exact old-to-new mapping restored the check.
- **Historical declaration.** In a project with two source pins, repin rewrote the valid pin before failing on a blob with an old `Point = { x : Int }.` declaration. The old blobs and version database stayed in place. When the same old blob was referenced only by the manifest, repin exited 0 and moved its row to the retired ledger even though the dependency was still active.
- **Mismatched store contents.** In a control with a deliberately altered legacy blob, the old compiler refused the pinned import. Repin accepted the altered contents and rewrote the pin; the migrated program printed 43 instead of the original 42. The [blob path](https://github.com/hyperswine/fprisc/blob/8b80dd7876ee9aa215c3af92fb6cfec8bc91b013/compiler/Repin.hs#L199-L213) computes the old hash but doesn't require it to match the stored ID.

Until those checks exist, run the migration on a disposable copy **including `.fpr`**. If only a manifest value was missed and the mapping is verified, replace that exact hash, preserve the version, and rerun the project check. Don't choose a new hash by name alone.

Add an upgrade fixture that starts with an actual old release's committed store and a project that passes `fpr check`. After migration, the normal project check should pass with no working copy of the dependency. Assert that the correct BLAKE3 blob, version database row, and manifest entry agree and that unrelated TOML text is unchanged. Keep an equivalent source-only pin as a control.

Prefer a preflight that reads both source pins and `[dependencies]` using the same manifest grammar, with legacy values allowed only for migration. Verify the old hash against the old module before recording a mapping. Report a mismatched, missing or unparseable active dependency with its file, line and old ID; a manifest-only dependency counts as active. On a known validation failure, leave the source, manifest and old store intact. Only after validation should the tool install new blobs, rewrite references and retire unreferenced history. Keep recovery from interrupted writes a separate test.
