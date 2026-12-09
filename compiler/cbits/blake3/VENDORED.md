# Vendored BLAKE3 (portable C)

From the official repository https://github.com/BLAKE3-team/BLAKE3, `c/` at
commit `3d2992d47ca48a023da9f20dd458d1dadc3ab895` (2026-12-01, version 1.8.9),
unmodified: `blake3.h`, `blake3_impl.h`, `blake3.c`, `blake3_dispatch.c`,
`blake3_portable.c`. Licence: CC0 1.0 or Apache 2.0 (`LICENSE_CC0`,
`LICENSE_A2`), at the user's option.

Only the portable implementation is built: `../fpr_blake3.c` includes the three
`.c` files with every SIMD back end disabled, so there are no assembly files
and no CPU dispatch, and the same code runs on every host. It is used for
module identity (`Modules.hashAST`, `Sol.Mod.hashAST`), which hashes a few
kilobytes per module, so speed does not matter here.

`tests/blake3-vectors.json` is the official `test_vectors/test_vectors.json`
from the same commit; `tests/Blake3.hs` checks every case.
