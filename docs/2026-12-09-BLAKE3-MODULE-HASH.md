# The module hash is BLAKE3 (9 December 2026)

Decided (Jack, 9 Dec 2026): before 1.0 the module hash moves from FNV-1a-64
to **128 bits of BLAKE3**, written **`b3:` and 32 hex digits**, as a hard cut:
the old 16-digit form is refused, and the refusal prints the command that
re-pins a tree. The build cache's FNV keys (`sol-vm/Build.hs`) are not module
identities and stay. `fpr.lock` (qos) and the store blob names change format
in the same move.

**12 December:** "positions removed" was not true until
[the position-free fix](2026-12-12-POSITION-FREE-MODULE-HASH.md): a comment
could move the hash. The hashes of modules with the affected forms change
there, and `fpr repin` moves pins from this page's hash too.

## What a module hash is now

The input is unchanged: the compiler's printout of the module's syntax tree,
positions removed, each `use` replaced by `name#<hash it resolved to>`
(`Modules.printedAST`), so the hash is still a Merkle root over everything
the module imports, and comments and layout still do not change it. Sol's own
pins hash Sol's printout the same way (`Sol.Mod.hashAST`).

The function is BLAKE3 (`compiler/Blake3.hs`) over the printout's UTF-8
bytes, the first 16 bytes of its output, as 32 lower-case hex digits.

| where | form |
| --- | --- |
| a pin, `use "name#…"` | `#b3:` + 32 hex |
| `fpr commit`, `fpr versions`, "resolves to … (pin it)" notes | `#b3:` + 32 hex |
| `.fpr/versions.db` | `name version b3:<32 hex>` |
| `fpr.toml` `[dependencies]` | `"vX.Y#b3:<32 hex>"` |
| the store blob | `.fpr/store/b3-<32 hex>.fpr` (a file name carries no colon) |
| inside the compiler: `name@hash` program names, the module table, a module alias used as a value, the hash input of a dependent | the 32 hex digits, untagged |

A pin of 16 hex digits is refused:

    use: A = use "lib/a#…16 hex…" (under DIR) pins #…, a pre-1.0 module hash: module hashes are BLAKE3 since 1.0 (`#b3:` and 32 hex digits); the 16-digit FNV-1a form is refused. Re-pin the tree (every pin, .fpr/store, .fpr/versions.db) from the directory that holds .fpr:
      fpr repin

So is a `versions.db` line in the old form (by `fpr commit`, `pin`,
`versions`, `push`, `pull`), and a `fpr.toml` dependency. Anything else after
`#` that is not `b3:` and 32 lower-case hex digits "is not a module hash".

## The implementation

- `compiler/cbits/blake3/`: the official BLAKE3 C sources, **unmodified**,
  from BLAKE3 1.8.9 (commit 3d2992d4); provenance in `VENDORED.md`, licences
  beside them (CC0 / Apache-2.0). Only the portable code is built: the unity
  file `compiler/cbits/fpr_blake3.c` turns the SIMD paths off and exposes one
  function, `fpr_blake3(in, len, out, out_len)`. Vendored the way
  `sol_digest.c` is, with no cabal dependency; the hash input is a few
  kilobytes, so the portable code costs nothing measurable.
- `compiler/Blake3.hs`: `blake3`, `moduleHashHex`, `showModuleHash`,
  `readModuleHash`, `storeBlobName`, and `pinForm` (b3 / legacy / bad).
- `Modules`, `Commit`, `Publish`, `Project`, `Safety`, `Sol.Mod`,
  `Sol.Main.Imports`, `Sol.VM`: the forms above; the editor's store lookup
  (`lsp/server`) reads `b3-<hex>.fpr`.

Checked against the official test vectors: `tests/blake3-vectors.json` is
BLAKE3's `test_vectors.json`; `make unit-tests UNIT=Blake3` checks all 35
inputs (extended output, the 32-byte hash and the 16-byte prefix) and the
written forms.

## `fpr repin`

`fpr repin [PATH ...]` (default `.`), run where `.fpr` is, moves a tree over
in one step (`compiler/Repin.hs`):

1. Each old pin is mapped to the module it named, the way the old loader
   found it: the scratch file the spec names when its **recomputed FNV hash**
   (`Modules.legacyHashAST`, the pre-1.0 function over the same printout)
   matches, else the store blob `.fpr/store/<16 hex>.fpr` (this tree's, then
   the toolchain home's). A pin is therefore only ever mapped to the code it
   named.
2. A committed blob is re-pinned first (its own uses, recursively), loaded,
   and stored as `b3-<new>.fpr`; a working file is re-pinned in place. The new
   hash is the one `fpr` computes when it loads the re-pinned module, so
   `fpr commit` of the same code is a no-op afterwards.
3. Every `use "name#<16 hex>"` in the `.fpr`, `.sol` and `.in` files under
   the paths is rewritten; every other byte is kept.
4. `.fpr/versions.db` is rewritten, and the migrated 16-hex blobs are removed.

A blob from before the closure rule may `use` a file beside its old self
unpinned, and so not load from the store at all (it did not load before
either). Such a blob, when nothing reaches it, is **retired**: its 16-hex
blob stays as a record, and its `versions.db` line moves to
`.fpr/versions.retired` (as does a line whose blob is missing). A retired
version keeps its number: the next `fpr commit` of that name is a major
version past it. A pin that cannot be mapped is an error, listed by file.

Tests: `tests/sol-checks/repin.sol` (refusals, repin of a pin, blob and
`versions.db`, retirement and numbering, agreement with `fpr commit`, a second
repin changes nothing). On a copy of qos at `a047e4f`, `fpr repin` re-pinned
107 hashes in 144 files and 97 blobs, retired 3 unloadable blobs and 122
blob-less versions, and every qos target then typechecked.

## Release signing

The signed release indexes (`docs/release-indexes/README.md`) sign each
archive's SHA-256 and size, not module hashes, so nothing is re-signed.
