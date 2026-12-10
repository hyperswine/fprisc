# 1.0-rel use and toolchain paths

Status: intent, **accepted 8 December 2026** as exit criterion 8 of
[What 1.0-rel requires](2026-12-03-V1-RELEASE-CRITERIA.md)
([v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.1). Complements the
[core contract](2026-11-19-V1-CORE-SPEC.md) and conformance suite; this is not
a new language spec or a readiness claim.

## The qualitative release gate

A developer can stop developing the stack and build something with it. On a clean host, give a fresh user only signed release artifacts and public docs. They install the tools, build a small CLI that reads a file and emits a report, then automate it with Sol. Repeat on one macOS and one Linux host in the declared support matrix. Return to the project later with a newer global release: the pin still gives the old meaning or an actionable refusal, not a silent version change.

Make one input malformed, exercise a named runtime guard, and interrupt the workflow at a declared stage boundary and during an external operation. The user should be able to tell what completed, what is uncertain, and whether retry is safe without asking the maintainer. Do not advertise automatic recovery for a command whose outcome cannot be established. Default code should be convenient; admitted hot-loop costs, unchecked boundaries and supported resource limits should be inspectable. Keep fuel (yield and resume) distinct from a recursion limit (if shipped, a named fault with explicit budget semantics). This gate tests the documented feature set, not proposed guarantees.

Record platform, release and artifact hashes, pin, install source, commands, output, diagnostics and every point where the observer needed help. A successful run from the developer checkout is not the gate. Link to QOS’s profile qualification when testing the complete stack; do not claim a wall-clock bound from a hosted smoke run.

## Path resolution intent

The command directory is for launchers. Release payloads are immutable and selected together with their metadata, compiler libraries and std modules. An SDK must not borrow the globally active compiler; ordinary FP-RISC command-line binaries remain host executables. Packages remain project-scoped through the committed `fpr-pkg.lock` and `.fpr/deps/`; share downloads by verified digest, not through a mutable global module path. Keep module-version pins distinct from package and toolchain pins.

Today [fprmeta](../tools/fprmeta/fprmeta.fpr) starts manifest search at the caller’s current directory. For commands with an unambiguous explicit project or source operand, resolve the nearest matching manifest starting at that operand, before choosing the version; when no target is supplied, use the working directory. Preserve precedence: explicit `+VERSION`, explicit version environment override, target project pin, then configured default. Do not infer operands from script arguments or post-`--` arguments. A missing or invalid target/pin must explain where resolution started and why it failed; do not accidentally select a sibling’s toolchain. Never fetch at launch.

First extend the existing `which --json` style diagnostic to explain the target, selection source, chosen binary and module roots. Test paths with spaces, relative and absolute operands, symlinks with a documented canonicalization policy, nested projects, explicit overrides and missing exact pins. Running against the same pinned target from two starting directories must select the same compiler; compare deterministic output or a format-aware equivalent where build paths are recorded.

Keep `~/.fpr` and `~/.qos` and their overrides supported for 1.0. Later a shared managed root with `toolchains/fpr/<version>` and `sdks/qos/<version>` can be opt-in. Separate configuration, durable state and disposable cache. Do not silently move or remove legacy installs, Sol journals or app data. Qualify relocation and rollback separately before changing defaults.
