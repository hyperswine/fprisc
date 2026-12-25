# Which compiler a package or script is written for

Kind: intent, 25 December 2026, read against `8dddc21`. Nothing here is built.
"Decided" marks what the owner chose on 25 December. "Provisional" marks what
the owner chose for now and may change before it is built. The rest is proposed.

## Problem

Two versions are easy to confuse:

- **The code's own version.** `fpr commit` derives it from the interface, and
  `[project] version` names a project's. This works and does not change.
- **The compiler the code is written for.** A project says it in `fpr.toml`
  (`[toolchain] fpr`). Elsewhere it is missing or weaker:

| Code | Today |
|---|---|
| A project | `[toolchain] fpr = "0.24.0"`: 0.24.0 or a later 0.24.x |
| A file named on the command line | The launcher uses the manifest above the *current directory*, not above the file. The compiler does not check the pin (`projectMode`, `sol-vm/Project.hs`) |
| A published package | `min_fpr` is only a lower bound (`meetsMinFpr`, `sol-vm/Pkg.hs`): a package made for 0.18 installs under 0.24 |
| A committed module, a loose script | Not recorded |

0.24 shows the cost. It swapped the step of the native `List.fold`
([one argument order](2026-12-23-LIST-ARGUMENT-ORDER.md)), so
`fn x acc -> acc - x` on Ints compiles under 0.23 and 0.24 with different
answers. The source is the same, so a module hash alone does not fix what a
module means.

## The rule

**1. A package has one compiler version (decided).** `[toolchain] fpr` applies
to every `.fpr` file in the package, as if each file's profile line carried
it. There are no exceptions: a `.fpr` file in a package that writes a version
is an error, even if it is the same version.

```
src/legacy.fpr:1: this file takes its compiler version from fpr.toml:12 (0.24.0)
  remove it here, or move the file to a package of its own
```

**2. Code that needs another version is another package (decided).** Put it in
a directory with its own `fpr.toml`. The nearest manifest above a file already
decides its profile default, and it decides this too.

**3. `.sol` files are outside the rule unless the package includes them
(decided).** One key opts in:

```toml
[toolchain]
fpr = "0.24.0"
include_sol = true    # default false: .sol files choose for themselves
```

With it, rule 1 covers `.sol` files too, again with no exceptions. Two details
are **provisional**:

- **A `kind = "sol"` project counts as having the key.** Its entry is a `.sol`
  file, so a pin that did not cover it would do nothing, and `sol main.sol`
  could run on the wrong compiler without a message. `include_sol = false`
  turns this off.
- **The key also decides whether `[project] profile` reaches `.sol` files.** A
  `.sol` file is then wholly in the package or wholly outside it. An included
  file may still write a profile line without a version to choose its own
  features, as a `.fpr` file may.

**4. A file that no package covers can say it on its profile line.** This is
for a `.sol` file that is not included, and for a loose `.fpr` file:

```
profile sol 0.24, effects.
```

`profile` already names what a file is written against. A separate
`version 1.0` line would read as the script's own version. The line is
optional; without it a file runs on the default toolchain, as a loose file
does now.

**5. One meaning of compatible.** The profile line and packages use the rule
of `compatible` in `sol-vm/Project.hs`: `0.24` is any 0.24.x; `1.3` is 1.3 or
later, below 2.0. `=0.24.1` stays a manifest form.

## What follows

**Choosing the compiler.** The launcher takes the first of: `+VERSION`;
`FPR_TOOLCHAIN`; the version that governs the named file (its package's, or its
profile line); with no file named, the pin above the current directory; the
default. This includes the lookup from the operand already accepted in
[1.0-rel use and toolchain paths](2026-12-06-RELEASE-USE-AND-TOOLCHAIN-PATHS-INTENT.md).
The launcher runs before any compiler, so it must find the profile line with a
small scan: only comments and blank lines may come before a line with a
version. The compiler checks again, for runs without the launcher.

**Imports.** One compiler builds the whole program, so it must satisfy every
module's version. The error names the module and what it asks for. A nested
package of another series can live in the same repository, but the outer
package cannot import it. Mixing series would need a compiler that keeps old
meanings, which this does not propose.

**Module hashes.** The *series* (`0.24`, later `1`) becomes part of a module's
identity, whether it came from the manifest or the line. The exact minimum does
not: 0.24.0 to 0.24.1 changes no meaning and should not force a re-pin. Adding
the series re-mints every hash once, so it should land with another
hash-changing release and use `fpr repin`.

**`fpr commit`.** A stored blob is read outside its package, so it has to carry
its version. The stored copy gets the line written in, as `storedCopy` already
writes pins into files from outside the project, and must hash the same as the
package file. Moving to another series is a major version even with the same
interface: users on the old series can no longer build it.

**`fpr pkg pack`.** The release's version comes from the package's `fpr.toml`,
not from whichever compiler ran `pack`. `add` and `install` then apply rule 5
instead of a lower bound. Releases already in the index state only `min_fpr`;
reading that by rule 5 would refuse old packages that still work.

**"Also works on 0.25".** Test results are not part of the source. Record them
in an append-only file beside `.fpr/versions.db`. Do not add a column there:
`readDb` accepts lines of exactly three words and skips the rest without a
message.

**Upgrading.** Moving a package is one edit in `fpr.toml`. Knowing the old
series lets the compiler name changes that type checking cannot find, such as
the fold order above.

## Changes to expect

- A `.sol` script run inside a project now gets that project's pin through the
  launcher. Under rule 3 it gets the default toolchain unless the project sets
  `include_sol` or the script has a line. Repositories that rely on the pin for
  `tools/*.sol` need the key first.
- `[project] profile` reaches every `.sol` file today (`projectFeatures`,
  `compiler/Frontend/ProjectProfile.hs`). Under rule 3 it stops where the key
  is off. A script that uses effect syntax and relies on that default no longer
  compiles until the project sets the key or the script starts with
  `profile sol, effects.`
- A compiler that predates `include_sol` refuses the manifest as an unknown
  key. That is the intended failure.
- During 0.x, a published module or package needs a new version for almost
  every series. After 1.0-rel the series is `1` and this stops.

## Order of work

1. Parse the version on the profile line and `include_sol`; add the refusals;
   make the profile default follow the key.
2. Launcher: start from the named file, then read the profile line.
3. Packages: version from `fpr.toml`, rule 5 on `add` and `install`.
4. Commit: stored line, series in the hash, major version on a series change.
5. Upgrade messages, starting with `List.fold` from 0.23.

Tests that must fail without the work: a versioned `.fpr` file in a package is
refused; a `.sol` file with a version is accepted without the key and refused
with it; a `.sol` file gets the project's features only with the key; a
`kind = "sol"` project behaves as if it had the key; the same
file run from two directories picks the same compiler; an import from another
series is refused by name; a package file and its stored copy hash the same;
a patch-level pin change keeps the hash.

## Open decisions

1. **Committing a loose file with no version.** Suggested: refuse and print the
   line to add, as commit does for unpinned uses.
2. **Old index entries.** Suggested: keep `min_fpr` as a lower bound for them,
   with a warning when the series differs, and add a new field for rule 5.

The two provisional details of rule 3 should be confirmed or changed before
step 1 is built.
