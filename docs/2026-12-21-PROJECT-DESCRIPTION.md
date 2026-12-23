# The resolved project description: `fpr describe`

21 December 2026. Reference for what commit `dd333974` added and the fixes that followed it. The design is in [ExtBase and fpr pkg](2026-12-19-EXTBASE-AND-FPRPKG.md); the code is `sol-vm/Project.hs` and `lsp/server/project-description.js`.

`fpr describe` prints what a project resolves to: its module roots, aliases, features, check flags, target and compiler. `fpr check`, `fpr build`, `fpr run` and `fpr test` work from the same description, and the editor reads it, so the three agree.

```
fpr describe                  a short summary
fpr describe --json           the description, schemaVersion 1
fpr describe --write          also writes .fpr/project-description.json
```

## Manifest sections

```toml
[paths]
roots = ["extra"]             # module roots, searched after the toolchain and the packages
generated = ["gen"]           # a root once it exists; a warning while it does not

[features]
preview = false

[feature_roots]
preview = ["features/preview"]   # roots added while the feature is on

[aliases]
ui = "vendor/ui"              # use "ui" is vendor/ui.fpr, use "ui/button" is vendor/ui/button.fpr
list = "std/list"             # or a module by its use name

[providers]
ui = "std/ui"

[metadata]
team = "desktop"
```

Every path is relative and stays inside the project.

- **Features.** `check`, `build`, `run`, `test` and `describe` take `--feature=NAME=true|false`. The name must be declared in `[features]`; an undeclared one ends the command with status 2.
- **Aliases.** An alias is one `use` segment. Its value is a file or folder of the project if one exists there, and otherwise a module name that is looked for in the toolchain, the packages and the `FPR_PATH` roots. A module beside the importer and the toolchain's own modules come first, so an alias cannot replace `std/...`, and `std`, `core`, `sol`, `runtime` and `machine` are refused as alias names. The project commands and the editor pass the resolved aliases to the compiler in `FPR_ALIASES` (`NAME=TARGET` entries in a path list); `fpr compile` on a single file reads no manifest.
- **Target.** A cross target adds its compiler target to the flags: `linux-riscv64` gives `["--system=posix", "--target=rv64"]`.
- **Providers and metadata** are reported in the description and have no effect on resolution. Provider selection is not designed yet.

`fpr run` sets the project's roots and aliases for the build only. The program starts in the environment `fpr run` was given. `fpr test` runs each test with `fpr run FILE`, so a test program does see them.

## The published file and the editor

The editor uses `.fpr/project-description.json` without starting a process when all of these hold. Otherwise it runs `fpr describe --json`.

- Its `project.root` is this project.
- It is newer than `fpr.toml`, `fpr.lock` and every input it lists.
- Its `toolchain.compiler` is the compiler the editor selected.

Of its `flags`, only `--system=`, `--target=` and `--host=` reach the compiler's command line; any other is dropped with a warning on the file. When the selected compiler has no `describe` command, the editor keeps using an out-of-date file and says so on every check.

## Tests

- `tests/sol-checks/project-describe.sol` (push tier): aliases, feature overrides, the cross-target flags, refused manifests and the run environment.
- `tests/ProjectWorkflow.hs`: the manifest sections and the `--feature` arguments.
- `lsp/test/project-description.js`: the editor's side. No CI job runs the LSP tests yet.

## Not done

- `fpr check` in a project still checks for the host, whatever `[target]` says; the editor checks for the target.
- The editor runs `fpr describe` synchronously (3 s limit) the first time it sees a manifest state.
- A Sol script run by `fpr run` in a Sol project still sees the project's `FPR_PATH`, since it runs inside the `fpr` process.
