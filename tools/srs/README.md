# Checking Sol rewriting systems with Spot

The [SRS guide](../../docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md)
describes the language, command line and limits. Simulation and replay work
with `make fpr` alone. The optional `make srs` target creates an alias.

## Build and run

Use a C++20 compiler, `pkg-config` and a Spot installation providing
`libspot.pc` and `libbddx.pc`. The adapter was tested with Spot 2.17.3.
On macOS, `brew install spot pkgconf` supplies these dependencies.
For a custom prefix, add its `lib/pkgconfig` to `PKG_CONFIG_PATH`.

```sh
make fpr srs-spot
./fpr srs check examples/srs/shop.srs
./fpr srs check examples/srs/retry.srs
```

The first check verifies both properties. The second exits with status 1
and shows a repeating retry. Different accepting runs can prove the same
violation. To run all backend tests with an installed Maude interpreter
and its `model-checker.maude` library, use

```sh
SRS_SPOT="$PWD/srs-spot" SRS_MAUDE=maude cabal test test:SRS test:SRSVerify --test-show-details=direct
```

`test:SRSVerify` always checks the model graphs against independent
specifications. It reports a skip for each unset backend variable.
CI runs Spot on macOS and Maude in the Debian native suite.

## Packaging boundary

Keep `srs-spot` out of the default FP-RISC archive. Install the optional
executable next to `fpr` or on `PATH`. A trusted executable selected by
`SRS_SPOT` takes priority. The name is a path or command name, with no
shell arguments. A missing or failing checker gives an inconclusive result.
A positive verdict relies on the selected checker. SRS independently
replays every claimed violation.

Spot's headers declare GPL-3.0-or-later. Only the helper links Spot and
BuDDyX. Review licenses, source distribution, notices and runtime library
paths before distributing any linked helper. The normal compiler has no
link dependency on either library. Maude is a test dependency only.

## Protocol v1

The parent sends one graph and one property per process on standard input.
Each record ends in a newline. IDs are dense, zero-based and start at state 0.

1. `srs-spot-v1 N E P` gives state, edge and proposition counts.
2. `N` bit strings give truth values in proposition order. Use `-` when `P` is zero.
3. `E` pairs `from to` give real directed edges, including parallel edges.
4. A single fully parenthesized LTL expression uses `p0` through `p(P-1)`,
   `1`, `0`, `!`, `X`, `&`, `|` and `U`. The helper negates it exactly once.

For example, the following graph must eventually reach a terminal state
where `p0` holds.

```text
srs-spot-v1 2 1 1
0
1
0 1
(1 U p0)
```

A successful process returns `verified` or `violated M K` followed by
`M` prefix state IDs and `K` cycle state IDs. The last state returns to
the first cycle state. The cycle is nonempty. The helper adds self-loops
only for terminal states. SRS recovers actual labels and source locations
and checks the complete path and property before displaying a violation.

The protocol supports up to 1,000,000 states, 10,000,000 real edges,
4,096 propositions and 1,000,000 witness positions. Model exploration
has tighter defaults. These limits and the command deadline bound work,
but do not impose a process memory quota.
