# Unrun test files removed (1 December 2026)

The cut-over to Sol-only scripts on 13 November removed the Python runners (`tests/check_base.py` and
about 280 others) but left the programs and harnesses they drove. Nothing ran them afterwards. 195 files,
about 8,400 lines, are removed here:

- 114 of the 154 files in `tests/base/` (the Base profile suite: programs, C probes and three
  `.expected` files);
- about 60 programs and C or assembly harnesses at the top of `tests/`, and 16 small Sol sketches
  (`git*.sol`, `proc*.sol`, `txn*.sol`, `sketch-*.sol`);
- `tests/Frontend.hs`, `FrameEmitters.hs` and `Emit{A64,RV,X64}Frames.hs`, which no cabal suite built.

The rule: a file went when no tracked file outside `docs/` and `bench/` names it (whole file stem), apart
from files of the same stem. Kept: every file a check, script, fixture list or source comment names, and
the ten `.cjs` browser checks, which are run by hand.

This gives up coverage that was not running. To port any of it to a Sol check, the programs are in the
parent of this commit and their expected results are in the runners at the tag
`legacy-scripts-final-2026-11-13`.

Checked on the trimmed tree: `make fpr`, all 51 unit suites, the 44 Sol checks (only the known
`compile-budget` fails), the script policy check, the Sol smoke and the POSIX embed check.
