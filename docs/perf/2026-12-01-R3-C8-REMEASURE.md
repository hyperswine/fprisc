# R3 and C8 measured again on arm64 macOS (1 December 2026)

Kind: measurement notes. No compiler or runtime change.

[Overhead round 2](2026-11-17-OVERHEAD-ROUND2.md) measured two changes on x86-64 Linux and did not ship
them. Both were tried again on main b9a7d5f1, on an Apple M4, before their branches were deleted. Neither
is worth landing here either. The patches are kept in `2026-12-01-r3-c8/`.

## R3: channel sender keys on a read-mostly line

`ari/chan-sender-line` (b030ae7d) still applies cleanly to `runtime/actors.c`. Benches from
`2026-11-17-overhead-round2/bench/`, 41 runs of each build, interleaved, median wall time:

| program | base | R3 | change |
|---|---:|---:|---:|
| pingpong | 106 ms | 106 ms | +0.1% |
| xpingpong | 200 ms | 209 ms | +4.3% |
| fanin | 73 ms | 74 ms | +1.6% |
| mhsend1 | 385 ms | 386 ms | +0.2% |

CPU time moved the same way (xpingpong +5.1%). pingpong is bimodal on this machine (about 105 ms or
about 175 ms a run, in both builds), so an 11-run set showed a 25% difference that 41 runs did not. The
x86-64 result was 8-11% slower on pingpong and xpingpong; here it is no gain, and slower across harts.

## C8: strCompare answered inline

`ari/inline-strcompare` (99d326a2) conflicts only in the `codegenRev` line and beside the `intMin`
case of `Lower.hs`; with both sides kept it builds and the five programs print what they did. 21 runs
of each build, interleaved, median user time, from `tests/bench/apps`:

| program | base | inline | change | fastest base | fastest inline |
|---|---:|---:|---:|---:|---:|
| csv | 207 ms | 209 ms | +0.6% | 203 | 204 |
| wordfreq | 119 ms | 116 ms | -2.7% | 116 | 115 |
| wordfreq_mutmap | 95 ms | 93 ms | -1.9% | 92 | 92 |
| treemap | 306 ms | 301 ms | -1.5% | 294 | 295 |
| csv_hashmap | 202 ms | 210 ms | +3.9% | 197 | 207 |

The fastest runs are level except csv_hashmap, which is slower. Instruction counts were not taken
(no callgrind here); on x86-64 they rose 5.1% and 7.4%. About 125 lines of code generation for no
measured gain.
