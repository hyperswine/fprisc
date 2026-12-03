# Porting real scripts to effects and coeffects: four samples (report)

3 December 2026. Kind: **report**. After Q3 was settled at the contract
level ([Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md) §7), four Sol scripts
were drawn at random (seeded shuffle of the 263 `.sol` files, tests,
examples and `sol/lib` left out) and ported where the features help. The
question: do effects and coeffects make ordinary scripts more flexible or
more expressive, and what does it cost to write them today?

## 1. Results

| Script | Port | What it bought | Cost |
|---|---|---|---|
| `tools/riscv-compressed.sol` (79 lines, RV64 C decoder used by `linked-rv64.sol`) | `expand : Int -> Int \| pure .` | A checked promise that the decoder and every helper it reaches (`quadrant0..2`, `arithmetic`, `i`, `r`, `store`, `branch`, `jump`) do no I/O, so the link proofs rely on a function of its argument. A planted `print` in `jump` is refused "via 'quadrant1'". | One line. |
| `machine/builtin/esp32p4/baremetal/build.sol` (89 lines, the P4 bare-metal build) | `effect Cmd { run : String -> List String -> Unit }`; `coeffect Conf : Config`; the entry picks the handler | **A dry run for free**: `--dry-run` prints the 19 commands (23 with `P4_FLASH_CHECK=1`) without a RISC-V toolchain or esptool, and creates nothing. The build logic did not change; only the entry knows what "run" means. The settings record is provided once with `with c as Conf` instead of threaded into every `compile`. | Two signatures (`compile`, `build`), `List.map` to `E.each` twice, and `build` must list `IO` because it reads the environment and tests directories. |
| `tools/toolchain-elf.sol` (99 lines, Linux bundle checks, `use`d by three packaging scripts) | `effect Host { tool, isFile, isDir, canonical, files }` for the checks; `needed`, `verify`, `glibcFloor` keep their signatures and handle `Host` with the real tools | **The checks run on any machine.** They need `readelf`, `objdump` and `ldd`, which macOS lacks, so they had never run outside the Linux archive build. A fixture tree now drives them: a self-contained tree passes, an outside runpath and two missing libraries are named, the glibc floor is the newest version needed. Callers are unchanged. | Seven signatures, `List.filter`/`List.any`/`List.map` to `E.filter`/`E.any`/`E.traverse` five times, and the real handler written out three times (§2.1). |
| `tools/toolchain-release.sol` (32 lines, packs a release) | none | Nothing worth having. The script is a straight line: tar, digest, three files. Sol already commits the writes atomically, and a dry run cannot produce the archive digest the files are derived from. | n/a |

All of it is checked by `tests/sol-checks/effects-scripts.sol` (push tier):
the decoder's `--requirements` line, both dry runs, and three fixture cases
for `toolchain-elf`. `bare-metal` still passes with the annotated decoder.

So, of four random scripts: one gained a checked guarantee for a line, two
gained a capability they did not have (a dry run, tests without the host
tools), one gained nothing. The pattern that pays is **a script whose
outside-world calls are few and uniform** (commands, host queries): one
effect captures them, and the handler becomes the place to choose real, dry
or fixture.

## 2. What got in the way

1. **A handler cannot be abstracted into a function.** The natural
   `onHost : (Unit -> a | effect Host) -> a` (run a computation with the
   real tools) is refused: a concrete effect on a callback parameter is
   passed to the caller, not discharged by the function that handles it,
   and a lambda's body counts against the function it appears in. So the
   five-arm real handler is written out in each of the three public
   functions of `toolchain-elf`, and the fixture handler twice in the test.
   This is the largest expressiveness gap found. Fix: let a signature say a
   callback's effect is handled (`(Unit -> a | effect Host) -> a | handles
   Host`, or infer it when the body is `handle ... in { k ... }`), and
   attribute a lambda's requirements to the place it is called.
2. **Every effectful helper needs a contract** (nine signatures over two
   scripts). Proposal A of the [scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md)
   (infer contracts for functions without one) would remove all but the
   library's exported ones.
3. **`List.map` refuses an effectful callback** (seven rewrites to
   `std/effect`). Proposal B (effect-polymorphic `std/list`) would remove
   them.
4. **`IO` shows up where a script mixes routed and raw I/O**: `build` reads
   the environment and runs `test -d` directly, so its contract says
   `effect Cmd, IO`, which tells a reader less than `effect Cmd`. Routing
   those reads through the effect too would sharpen it; not done here.
5. Small: a top-level `run` in a check clashed with Sol's built-in `run`
   (module runner); the message ("cannot unify Module with String") does not
   say a built-in was shadowed.

## 3. Suggested order

1. Handler abstraction (§2.1): needed before effects suit libraries such as
   `toolchain-elf`, where the real handler belongs to the library.
2. Scripts amendment proposals A and B (§2.2-2.3): the per-port cost drops
   to the effect declaration, the `perform`s and the handler.
3. Then port the scripts that match the pattern: the other board build
   scripts (`machine/*/build.sol`, a dry run each), the toolchain packaging
   helpers (`toolchain-macho`, `toolchain-linkage`: fixtures instead of
   `otool`), `tools/linux-archive.sol`.

## 4. After the gaps closed (3 December, later)

§2.1 to §2.3 were implemented the same day; see the
[scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md) §8.

- `toolchain-elf` has one `onHost` handler function where it had three copies
  of the handler, and plain `List` traversals.
- The P4 build has no contracts at all: its requirements are inferred and met
  by the entry.
- The per-port cost is now what §3 predicted: the effect declaration, the
  `perform`s and the handler, plus contracts on library exports.

§2.4 (`IO` in a mixed contract) is gone for scripts that infer. An inferred
contract does not list `IO`.
