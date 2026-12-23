# Agent notes

## Low-context programming

When writing or editing a module, add or refresh a short `Intent:` comment
where it helps a reader start cold. Name the entry point and the guarantee
callers rely on. Keep the reason for a surprising rule beside the decision
it explains. For tests, say which regression the example catches.

See [the low-context proposal](docs/2026-12-09-LOW-CONTEXT-PROGRAMMING-PROPOSAL.md)
and the examples in `compiler/Compile.hs` and `compiler/Frontend/OwnedMapFold.hs`.

## Which machine

Follow "Which machine to use" in `~/AGENTS.md` (the Mac mini M1 holds images and runs heavy tests; this Mac is for development).

- Run the full suites, benchmarks and Linux archive builds (`tools/linux-archive.sol`) on the mini when this Mac is busy. Keep built board images and flashing output there.
