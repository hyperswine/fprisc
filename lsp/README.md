# FP-RISC for VS Code

Language support for `.fpr`, `.sol` and `.srs`, maintained with the compiler in
[`fprisc/lsp`](https://github.com/hyperswine/fprisc/tree/main/lsp).
The Marketplace identity is **hyperswine.fpr-lang**. Requires VS Code 1.82+.

If you installed an older `jasen.fpr-lang` VSIX, disable or uninstall it before
installing this extension. The publisher ID changed because `jasen` is unavailable
to this publisher account; existing installations do not automatically migrate.

## Sol Rewriting System (.srs)

Open a model in VS Code and select **Sol Rewriting System** if another
extension owns the file association. The FP-RISC server highlights rules,
equations, properties and labels. Try this model or open
[the SRS examples](https://github.com/hyperswine/fprisc/tree/main/examples/srs).

```srs
red light --> green light. [go]
green light --> red light. [stop]
init = red light.
red light isRed = true.
green light isRed = false.
check always eventually isRed. [returns]
```

* Use F12 on `isRed` to see its equations. Hover over `eventually` for
  its meaning, or use Ctrl+Space in a property to see observation names.
* Use the outline to jump to `go`, `stop` or `returns`. Workspace symbol
  search includes unopened models. Find References follows symbols in the
  open model and its imports. Uppercase variables belong to one rule.
* Relative imports include unsaved edits. `import Nat.` supplies built-in
  subtraction equations. Import cycles, duplicate labels, unbound variables,
  non-ground initial states and malformed terms and formulas are checked
  while editing. An equation library can omit `init`.

The editor performs structural checks in JavaScript and uses the final
top-level symbol in a pattern as its navigation target. These checks run
without the compiler or Spot. To explore a saved model and verify temporal
properties, run `fpr srs check model.srs` with the Spot helper installed.

## File icons

The extension supplies a nested frame for FP-RISC and a two-star orbit for Sol.
Your current file-icon theme stays in control: these are fallback icons for
themes that use language icons and do not already map the file. In particular,
VS Code's default Seti theme has its own icon for the `.sol` extension.

To see both marks, open **Preferences: File Icon Theme** in the Command Palette
and select **FP-RISC and Sol (Monochrome)**. It uses generic icons for other
files.

**Solidity users:** While this optional theme is active, every `.sol` file
shows the Sol orbit instead of the Solidity icon, even when VS Code recognises
the file as Solidity. This is an icon-only change: language associations and
syntax highlighting stay the same. Switch file-icon themes to restore your
previous icons.

## Version 0.9.8: compiler-selected definitions and actor signatures

The native and Sol editor reports now include each import's source, spec,
selected file and hash (a refused import has a null file), plus builtin
signatures from the active compiler. After checking, navigation follows
those decisions. An edit to a discarded working copy keeps diagnostics
for a saved app using a committed snapshot. Saving the working copy still
triggers a check, since its hash may now match.

With older editor reports, the extension recognises direct pins whose
snapshot appears in the compiler inputs and checks the types of `myself`,
`send`, `spawn` and `receive` with a cached, compile-only probe when used.
While a check is pending, actor signatures may be unavailable. Without
compiler checks, navigation and builtin help are best effort.

## Version 0.9.7: installed packages

Go to Definition, hover and completions follow package imports such as
`use "hdl"` and `use "hdl/components/alu"` without setting `fpr.modulePaths`.
After checking beside the importer and in the SDK, the server uses the
nearest `.fpr/deps` and the installed package's `.fpr-entry` before extra
search paths. Install locked dependencies with `fpr pkg install` if missing.
Changes to package sources, entry markers and the lockfile refresh checks.

## Version 0.9.5: workspace sweep

Every FP-RISC and Sol repository on one machine was opened as a workspace
(about 2,000 files in 19 runs, compiler check on) and each complaint traced to
the server, the project's settings or the code.

- The compiler's two output streams are read separately. They used to share
  one buffer, so the JSON report on stderr could land in the middle of a
  stdout line: the report was then not found and a line of raw JSON was shown
  as a safety error on line 1.
- Foreign declarations named by a `--foreign=FILE` entry in `fpr.checkArgs`
  resolve, as those from `FPR_FOREIGN` already did, and a qualified foreign
  name (`Sys.shutdownBegin`) no longer raises an unresolved-name hint.
- `Cmd.None`, a builtin type's constructor reached through the type's name,
  colours as a constructor and hovers as the type.
- A dotted name that an imported module declares by signature alone
  (`Sys.pidOf : Int -> Int .`) is a global: it resolves in every module that
  imports the declaring one, at any depth.
- The scope scan follows a definition past a column-0 `else`, lets a lambda
  binding call itself (`loop = (fn k -> ... loop (k - 1))`), and accepts
  `profile` and `stage` as ordinary names. A nested effect operation
  (`Elf.Host.tool`) is not read as the builtin space `Host`.
- A line longer than 20,000 characters is left out of the name scan. A 2 MB
  line used to keep the server busy for minutes.
- The optional unsafe-call hints (`fpr.unsafeCalls`) use the scope scanner:
  a local bound by a pattern shadows an unsafe global, and a string nested in
  an interpolation no longer hides or invents calls. `server/case-bindings.js`
  is removed.

Settings found wrong in the sweep, for reference: a compiler checkout needs
`fpr.home` set to itself (else the installed release checks the checkout's
std); a QOS checkout needs `fpr.home`, `fpr.compilerPath`, `fpr.modulePaths`
and `fpr.checkArgs` with its target, prelude and `--foreign=`; programs that
import siblings staged from another directory need that directory in
`fpr.modulePaths`. A module that is only ever imported is still checked as a
program, so a top-level `read` or `write`, or an approved library's unsafe
helpers, report errors the importing program does not have.

## Version 0.9.4: local scopes

An audit ran the server over 265 compiling files (std, examples, conformance
cases, Sol tools) and counted identifiers with no semantic token and
unresolved-name hints, each of which is a false alarm on code that compiles.
Before: 82.3% of identifiers highlighted and 438 false hints. After: 100.0% and
one, which is real (an undefined type in a Sol example). The hints also found a
broken call: `tools/linked-stack.sol` called `RV.require`, renamed to `insist`.

- Local bindings come from a scanner that follows the block grammar
  (`server/scopes.js`) in place of per-line patterns. Statements that bind
  through a pattern now colour, hover and jump to their binder:
  `ProcessResult status out err = run x;`, `(a, b) = p;`, `x :: rest = xs;`,
  `{ name, size } = r;`, `whole as (a, b) = p;`, lambda patterns `fn (k, v) -> ...`,
  case arms with `when` guards and or-patterns, guarded local functions, handler
  arms, `with ... as c in`.
- Hover on a local says what it is (parameter, local binding, local function)
  and where it was bound. A local no longer borrows the hover of a global or
  builtin of the same name.
- Record labels and field selections are properties; type variables in
  signatures are type parameters; `len`, `max`, `min` in a bound, and the clause
  parameters a bound names (`| work get <= len k + len m`), resolve.
- Constructors through a module alias (`S.Circle`) colour, hover and jump to the
  module; `O.Some`, `O.None`, `O.Option` resolve to the Core type.
- Builtin namespaces (`Vec.`, `F64.`, `Str.`) colour as namespaces.
- The Sol host primitives (`Utf8.decode`, `Hex.encode`, `Sha256.hex`,
  `Http.downloadWith`, `Fs.renameWith`, ...) have hovers: 57 entries read from
  the `api` tables in `sol-vm/Sol/*.hs`. `F32`, `F64`, `Option`, `IO` and
  `require` are documented for the profiles that have them.
- The hint scan reads strings the way the compiler does, so a string inside an
  interpolation (`"{f "x"}"`) no longer hides or invents names.
- Several definitions on one line (`keyE = 18.  keyR = 19.`,
  `a = K.a.  b = K.b.`) are all declared; names ending in `'` are whole names;
  a function called `valueOf` or `constructor` is an ordinary name; a local
  function may be called `get`.

## Version 0.9.3: effect syntax

Highlighting, outline, hovers, go-to-definition and the unresolved-name hints
know the effects syntax (fprisc 0.19.0-dev):

- `Process = Effect { run : Spec -> Int | txn, ... }.` and `Config = Coeffect T.`,
  plus the older `effect N { }.` and `coeffect N : T.` forms. Effects appear in the
  outline with their operations and mutation classes; coeffects with their type.
- `perform`, `forward`, `exit`, `handle ... in { }`, `with [managed] ... as C in { }`,
  `get C` and `stage "label" { }`. Handler-arm parameters count as bindings.
  In a `.fpr` file these words are keywords only under `profile base, effects.`;
  without it they are ordinary names. Sol files always have them.
- Signature clauses `| effect E`, `| coeffect C`, `| pure`, `| trusted pure`.
- `Process.run` and `H.Process.run` (an effect from an imported module) hover
  and jump to the operation.
- Sol `>!` immediate statements, with their `stage` blocks as outline children.

## Version 0.9.2: current compiler compatibility

The installed 0.9.1 package only accepted editor report format 1. Current FP-RISC
and Sol compilers emit format 2, which that package rejected as unsupported. This
update ships the existing format-2 reader under a new extension version, retaining
format-1 compatibility. Packaging now tests the actual VSIX reader against success
and error reports from both profiles, without executing Sol scripts.

## Version 0.9.1

- The unresolved-name scan now reads constructor patterns. A `Type` names its
  fields by position, so `An kind s fz fc tz tc t done = m.anim` binds all
  eight names instead of painting them as unknown; qualified constructors
  (`Md.An ...`) and tuple, list and record patterns that open on a clause's
  own line bind the same way.
- Names declared in the project's foreign file (`FPR_FOREIGN`: `sndMusic`,
  `sndPlay`, `glInit`, ...) are known to the scan, so a module that calls one
  no longer shows an informational squiggle. Both changes are covered by
  `test/current-api.js`.

## Version 0.9.0: managed toolchains and QOS SDKs

Published on the [Visual Studio Marketplace](https://marketplace.visualstudio.com/items?itemName=hyperswine.fpr-lang), 2 November 2026.

Install the managers with `brew install hyperswine/tap/fprmeta hyperswine/tap/qosmeta`
and install the versions your projects need. Manager 0.2.0 or later is required.
Leave `fpr.home` and `fpr.compilerPath` empty for automatic discovery.

- Compiler checks, imported-module navigation, hovers and remarks use the
  release selected for **each file's project** by `fprmeta which --json` or
  `qosmeta which --json`. Opening projects on different versions no longer
  gives them one shared library home.
- A native file under `qos.toml` uses its SDK's private compiler, QOS modules,
  foreign declarations, compiler prelude and native target. `.sol` scripts
  use FP-RISC's own manager. No source checkout, GHC or Cabal is needed.
- Saved changes to either manifest reset selection. Changes to installed
  versions or manager defaults outside the workspace are detected within
  about one second. Pins, defaults, selected metadata and compiler identity
  participate in check invalidation; stale results are discarded.
- **FP-RISC: Show Active Toolchain** reports the selected release, selection
  source, compiler and module paths. Missing versions show the manager's
  install hint; the editor never installs or downloads automatically.

An explicit `fpr.home`, inherited `FPR_HOME`, or explicit real compiler path
remains a developer override. Use Show Active Toolchain to diagnose an old
checkout setting. A nonempty `fpr.checkArgs` overrides automatic target flags;
its default is now empty. Explicit module paths remain additional roots.
Discovery is cached and bounded; ordinary hover requests do not spawn a manager
for every lookup. Manager homes set through environment variables should be
absolute paths. Selection uses saved manifests, not unsaved TOML buffers.

Only macOS ARM64 installed-package acceptance was executed. Workspace-wide
resource-specific VS Code settings and automatic notifications for arbitrary
external library edits remain separate work.

## Version 0.8.1

- Qualified signatures such as `MyMod.x : I64.` are declarations of external
  symbols, not value definitions. Hover, navigation, completion, outline and
  highlighting preserve the complete name and declared type.
- Multiline signatures retain their full type and function/value classification.
  Explicit signatures take precedence over builtin completion details.
- Native imports preserve global foreign names: a signature `MyMod.x` in an
  imported file remains `MyMod.x`. Sol splices that signature under the import
  alias, for example `M.MyMod.x`. Lookup follows reachable imports, including
  unsaved changes, and does not borrow names from unrelated workspace files.
- Unknown qualified names no longer navigate or hover as an unrelated bare name.

## Version 0.8.0

- Moved from `hyperswine/fpr-vscode-2` commit `1dd7939` into this compiler
  repository. The original repository is retained; this directory is the
  maintained source for subsequent releases.
- Compiler checks are coalesced for 120 ms and limited to two processes.
  Successful checks are reused only while their source/input fingerprints,
  compiler identity and configuration match. Failed checks are retried.
- Saving a dependency checks affected open importers, including transitive
  imports, instead of every open importer. Workspace file creation, deletion
  and changes also update diagnostics. Missing resolution candidates, pinned
  store blobs, the prelude and explicit foreign declarations participate.
- Unsaved relevant buffers suppress disk-based checks. Edits cancel work and
  clear old reports; results are checked again before publication. Duplicate
  imported diagnostics are merged, and closed files have their diagnostics
  cleared. Shutdown terminates and reaps compiler children.
- Checks have a two-minute timeout and 8 MiB report limit. Cancellation escalates
  after one second if a compiler ignores termination.
- Compiler character columns convert to UTF-16 editor positions. Pinned-module
  navigation preserves whitespace inside strings rather than incorrectly
  treating changed literal values as the committed program.
- Corrected the VS Code minimum to 1.82, matching `vscode-languageclient` 9.
  The server reports the extension's actual version.

Native saved-file hovers now also show source-model work and requested allocation
bounds, including symbolic callback costs, unknown dependencies and declared
contracts. These are abstract operations/bytes, not hardware time. Dirty roots or
dependencies clear the resource information alongside inferred types. Sol hovers
do not display native costs. Optional inference has a 1000 ms budget; exceeding
it leaves type checking intact and marks bounds unavailable. See the
[resource editor implementation](../docs/2026-11-09-RESOURCE-EDITOR-IMPLEMENTATION.md)
for schema versions, measurements and scope.

The new compiler's `--editor-json` check reports versioned diagnostics, actual
source dependencies and inferred top-level types for native FP-RISC and Sol.
Hover shows inferred types after a successful saved-file check; editing a root
or dependency clears those types until it is checked again. Local-variable type
hovers are not yet supported. Older compilers fall back to their text reports.

The dependency scan still includes missing source/store candidates so creating a
higher-priority module invalidates a cached check. Compiler-reported inputs are
also fingerprinted and tracked. Unknown flags or ambiguous import syntax disable
reuse. External libraries are revalidated on the next check; automatic file
notifications remain workspace-scoped.

Workspace symbols use an event-updated index across all workspace folders,
including unsaved buffers. Repeated queries do not rescan the directories. The
index skips generated/hidden directories and symlinks, limits discovery to 5,000
files of at most 1 MiB each, and returns at most 500 matches. A file-limit warning
appears in the language-server log.

The scanner now retains complete dotted definitions for outline, hover,
completion, navigation and highlighting. **The compiler currently rejects a
literal direct definition such as `mymod.x = 1.`** This editor change does not
add that language syntax or hide its parse error. Use the existing module/record
forms until direct namespaced definitions have defined compiler semantics.

## Version 0.6.4

- Hover and completion know the newer Sol surface: deferred values
  (`Proc.later`, `Deferred.out/trim/line/field`), `logTo`, the deferred and
  immediate Git natives (`NativeGit.headLater/tagAt/pushLater/commitNow`),
  `Proc.queryReplayable`, and the file, HTTP, pipeline and byte types
  (882 entries, up from 766). The `check` and `builtins` tests pass again.

## Version 0.6.3

- Finds an installed toolchain. VS Code started from the Dock or Finder does
  not get a login shell's PATH, so the Homebrew `fpr`
  (`brew install hyperswine/tap/fprisc`) was not found there. When `fpr` is not
  on PATH, the extension now tries `/opt/homebrew/bin/fpr`, `/usr/local/bin/fpr`,
  `/home/linuxbrew/.linuxbrew/bin/fpr` and `~/.local/bin/fpr`. The module home
  follows that executable to its SDK, so the editor reads the installed `std`.
- A project made by `fpr new` is a project root: the compiler check runs in the
  nearest directory holding `fpr.toml` or a `.fpr` store. That is where
  `fpr check` runs, so pinned imports resolve the same way in both.
- `test/discovery.js` covers both.

## Version 0.6.2

- Refreshes the compiler/prelude reference from 506 to 765 documented names,
  including I32/I64, typed vectors, death-aware receives, actor heap grants,
  state loops, interrupt/logging helpers and prelude constructors.
- Fixes truncated vector signatures and leaked Haskell names such as `tI32`.
  Shared names show the signature and contract for the active language, including
  Sol's unenforced actor heap grants and compatibility statistics.
- Adds hover lookup for qualified operators (`I32.+`, `Int.(==)`), list indexing,
  directives and scalar type names. Strings/comments and shadowed namespaces do
  not receive unrelated builtin hovers.
- Every generated entry has behavioral documentation or its source definition.
  Existing prose/definitions take precedence over historical design paragraphs;
  primitive summaries live in `tools/builtin-docs.js`. Signatures and name/profile
  inventories remain sourced from the compiler and preludes.
- `test/builtins.js` exercises 906 real LSP hovers across both languages, checks
  every public compiler table entry, and verifies generation fails on missing
  docs or unknown type syntax. Existing diagnostics, imports, semantic tokens
  and string/case-scope tests still run against the current compiler.

## Version 0.6.1

- Pinned imports resolve. `use "path#hash"` used to be looked up as a file
  literally named `path#hash`, so hover, go-to-definition and completion
  found nothing through any pinned import. The part before `#` is the path.
- A pinned import follows the compiler to the committed version: when the
  working file is missing, or its code is no longer the pinned version, the
  editor opens the copy in the project's `.fpr/store` (then the home's). A
  working file that differs only in comments or layout is still opened.
- The compiler check runs from the project root (the nearest directory with
  a `.fpr` store, else the workspace root). The compiler finds `.fpr/store`
  relative to where it runs, so a file in a subdirectory whose pinned import
  resolves only from the store used to show a false "hash mismatch".
- With neither `fpr.home` nor `FPR_HOME` set, the module home is the
  compiler's own (the directory its executable really lives in), as the
  compiler computes it, instead of the workspace root. The editor and the
  compiler now read the same std.
- `test/modules.js` checks this against a module committed with the real
  `fpr commit`.

## Version 0.6.0

- Compiler diagnostics. On open and on save the real compiler checks the
  file and its errors appear in the editor and the Problems panel: type,
  exhaustiveness, parse, safety (unsafe recursion), linearity, precondition,
  typed holes (as warnings) and unresolved imports. `.fpr` files run
  `fpr compile --check-only` with `fpr.checkArgs` (default
  `["--system=posix"]`; use `["--system=qos-portable"]` for QOS apps); `.sol`
  files compile to bytecode without running. Errors the compiler places in
  another file (an imported module, the prelude) are reported there.
- Placement follows the compiler: a column when it gives one, else the clause
  name from `in NAME:` on the reported line, else the definition the message
  names. A failed check whose output is not recognized is still reported, as
  one file-level error in the compiler's own words.
- The compiler is `fpr.compilerPath`, else `fpr` in the module home
  (`fpr.home` / `FPR_HOME`), else `fpr` on PATH. If it cannot be run the
  extension says so once. Turn the check off with `"fpr.check": false`.
- Checks read the saved file, so the diagnostics describe the last save.
  Saving a module re-checks the open files that import. A newer save
  supersedes a check still running. The scanner hints (unresolved names,
  unsafe calls) still update while you type.
- With the current FP-RISC compiler, `--check-only` accepts source modules
  without `main`: their definitions and imports receive the same checks and
  source locations as executable files. Executable builds still require
  `main`. This behavior lives in the compiler, so updating/rebuilding `fpr`
  fixes the false missing-main diagnostic without changing extension settings.
- `test/compiler-check.js` covers the report parser and runs the server
  against the real compiler.

## Version 0.5.5

- Opt in with `"fpr.unsafeCalls": true` to underline the function name at
  statically resolved unsafe calls, including imports, simple aliases, unsafe
  prelude signatures and blanket unsafe modules. Off by default; independent
  of unresolved-name diagnostics. Uses informational squiggles (theme-colored).
  Dynamic higher-order calls and inferred unsafe behavior are not analyzed.
- Strings that hold code that holds strings. `"{pad 6 " " "{n}"}"` is an
  interpolation with a string argument and a nested interpolated string; the
  grammars' interpolation rule knew neither a nested string nor a nested
  brace, so the inner `}` closed the outer interpolation and the rest of the
  file was highlighted as one string. Interpolations now nest to any depth in
  both grammars, and hold the expression rules (keywords, constructors,
  operators, path literals). The server's line scan follows the same rule and
  keeps its state across lines: names inside an interpolation are uses
  (definition and hover work there), text between interpolations is never
  scanned as code, and a `#` on a line inside a multi-line string is text, not
  a comment. `test/strings.js` is the regression.

## Version 0.5.4

- Adds informational diagnostics for unresolved expression names (normally blue
  squiggles; the theme controls the color). Disable with `fpr.unresolvedNames`.
  This is a best-effort scan: dynamic record fields, symbolic operators, and
  type-variable positions remain the compiler's responsibility. Names from
  external foreign declarations may need explicit declarations in the source.

## Version 0.5.3

- Highlights case-pattern variables and their uses within each arm, including
  tuple, list, record, and nested constructor patterns. Constructors keep their
  existing coloring; branch bindings do not leak into sibling arms.

## Version 0.5.2

- Highlights simple local `name = expression;` bindings and their subsequent
  references within the enclosing clause, including names that shadow builtins.

## Version 0.5.1

- Fixes semantic highlighting: builtin type names keep type coloring, and
  parameterless value definitions use variable coloring. Function clauses and
  explicit lambdas retain function coloring. Exact colors come from your theme.

## Version 0.5.0

- Highlights profile declarations, `if`/`then`/`else`, `and`/`or`, `Layout`,
  parameterized and linear types, qualified foreign signatures, float literals,
  typed holes, and `@Msg` / `@Model.field` literals.
- Adds completion for builtins, local declarations, and imported module members.
- Updates the generated reference from the compiler's type tables and both
  preludes. Includes machine primitives and AOT prelude record members; removes
  QOS device APIs that are now declared by QOS itself.
- Recognizes record type aliases, parameterized sums, layouts, and foreign
  signatures in outlines, hovers, and navigation.
- Resolves module imports from the importing file, then the configured home,
  then additional module roots. Open, unsaved imports take precedence over disk.
- Filters builtin hovers, completions, and semantic tokens between FPR and Sol.

## Module setup

When editing programs outside the compiler checkout, set **FP-RISC: Home**
(`fpr.home`) to your `fprisc` directory. Alternatively inherit `FPR_HOME`.
Set **FP-RISC: Module Paths** (`fpr.modulePaths`) for additional library roots;
`FPR_PATH` entries are also searched. Settings changes apply without restarting.
With neither home setting nor environment variable, the compiler's own home
is used (the directory its executable lives in), else the workspace root.
A pinned `use "path#hash"` opens the committed copy from `.fpr/store` when the
working file is missing or no longer holds the pinned code.
The compiler used for diagnostics is `fpr.compilerPath`, else `fpr` in the home, else `fpr` on PATH, else an installed toolchain's `fpr` (`/opt/homebrew/bin`, `/usr/local/bin`, Linuxbrew, `~/.local/bin`).

Imports try the current file's extension first, then the other supported
extension. Imported standard-library modules, including `std/live`, `std/term`,
`std/clock`, and `std/os`, are read directly from your configured source tree.
Their APIs are not advertised as globally available builtins.

## Capture a language server freeze

Enable `"fpr.traceFreeze": true` in your VS Code user settings and run
**Developer: Reload Window**. The server writes a local `lsp-freeze-*.jsonl`
file in the extension logs directory. Use **Developer: Open Logs Folder**
and search the current session's window and extension host logs for the file.

Each incoming request or notification has a `begin` record with the full LSP
message and an `end` record with the same sequence number once synchronous
dispatch returns. If the server freezes during dispatch, look for the last
`begin` without a matching `end`. To reconstruct the buffer, find the latest
`textDocument/didOpen` or `textDocument/didChange` for that URI. Both carry full
text, including unsaved edits. An `end` only marks dispatch returning.
Compiler checks and other background work can continue afterward.

Trace files include source text and local paths and grow until the server
stops. Review them before sharing. Disable the setting and reload the window
when you finish capturing the issue.

## Refresh and test

```sh
npm run builtins
npm test
```

The default compiler location is the parent directory (`..`). Build `fpr`
there before running the full suite. For another checkout:

```sh
node tools/mkbuiltins.js /path/to/fprisc server/builtins.json
node test/check.js /path/to/fprisc
node test/current-api.js /path/to/fprisc
```

The generator reads `compiler/Infer/Builtins.hs`, `sol-vm/Sol/Infer.hs`,
`sol-vm/Sol/Preamble.hs`, and `core/prelude.fpr`. Types come from the tables;
prelude record members without explicit signatures show their call forms.
Generation refuses unknown type expressions and missing documentation; add a
source comment or a reviewed primitive summary when introducing a new name.
Tests check generated-reference freshness, public AOT/Sol table coverage, grammar
patterns, and actual LSP requests against both fixtures and compiler modules.
A missing compiler checkout fails the checks rather than silently skipping them.

## Package, install and publish

Use Node.js 22 or newer. From anywhere, the repository helper installs the
locked dependencies, runs the complete suite against the compiler checkout,
and packages the extension:

```sh
cd /path/to/fprisc/lsp && npm run package
code --install-extension /path/to/fprisc/lsp/artifacts/fpr-lang-0.9.2.vsix
```

For iteration after `npm ci`, run `npm run package` inside `lsp/`. The VSIX
contains the client, server, grammars and production dependencies; it does not
bundle the compiler, tests, release tools or the rest of the compiler repository.
The CI job builds the matching compiler, tests the extension and retains its VSIX.

Publishing is explicit and uses the existing Marketplace publisher `hyperswine`.
An Azure DevOps organization supplies the publishing identity/credential; it is
separate from the Marketplace publisher and does not require moving or deleting
the listing. The publisher is managed at
[Manage Publishers & Extensions](https://marketplace.visualstudio.com/manage/publishers/hyperswine).

For local publishing, put `AZURE_DEVOPS_PAT` (or `VSCE_PAT`) in `lsp/.env`, and
restrict that file to your user (`chmod 600 lsp/.env`). The file is excluded from
Git and the VSIX. Only authenticated `vsce` commands load it; tests, packaging
and publish dry runs do not receive its contents. An explicit process `VSCE_PAT`,
then `AZURE_DEVOPS_PAT`, overrides the local file. The helper does not save the
credential in `vsce`'s credential store. Missing or empty publishing credentials
fail rather than silently using an old saved credential.

Verify publisher access without uploading anything:

```sh
npm run verify:marketplace
# Or, after npm ci inside lsp/: npm run verify:marketplace
```

The local PAT was verified for `hyperswine` on 3 November 2026. The signed-in
Marketplace account already owns that publisher, so no publisher migration or
removal was needed. This verification did not publish an extension version.

Then package or publish explicitly:

```sh
npm run publish:marketplace -- --dry-run
npm run publish:marketplace
```

The dry run performs testing and packaging without uploading. Publishing runs
the same checks and uploads that exact VSIX with `vsce publish --packagePath`.
It does not change versions, create commits/tags or install into VS Code.
Before each release, update the version and lock with
`npm version <version> --no-git-tag-version`, update these notes, and review the
package. Keep this new publisher identity stable for subsequent updates. No Marketplace publication is implied by a successful local package.

See Microsoft's [publishing guide](https://code.visualstudio.com/api/working-with-extensions/publishing-extension).
Its current guidance retires global Azure DevOps PATs on 1 December 2026;
GitHub Trusted Publishing or an Entra-backed Azure Pipeline should replace
local PAT publishing before then. That is a separate publishing-workflow change.

Between saves the language server is a lightweight source scanner; type
errors come from the compiler check on save. The scanner does not typecheck, infer generated codec members, enforce
Builtin/Base/ExtBase restrictions, or automatically load `--foreign` files.
The `.fpr` / `.sol` extension selects builtin availability. Compiler checks remain
the authority for language and target-system validity. Workspace symbol search
is limited to 5,000 files (1 MiB each) and 500 results, with unsaved-buffer overlays.

### Optimization remarks

Run **FP-RISC: Show Optimization Remarks** from the Command Palette for a
saved native `.fpr` file. It supports modules without `main`, compiles to
scratch assembly without linking or executing the program, and shows source
summaries in the **FP-RISC Optimization Remarks** output panel. Located
summaries also appear as Information diagnostics in open files.

This is an explicit command: it adds no emission run on open, save or typing.
The progress notification can cancel it; a new request supersedes the old
one. Source/configuration changes clear results. Dirty files or dependencies
and mismatched source fingerprints are rejected, so old positions are not
presented as current. The command needs an updated compiler with
`--remarks=json` and `remarkInputsVersion: 1`; it uses `fpr.compilerPath`,
`fpr.home`, module paths and compatible native `fpr.checkArgs` settings.

Inliner and callback messages describe pass attempts. A later pass can resolve
an earlier refusal, and a planned clone can be rolled back. These are advisory
performance explanations, not final-code guarantees. Definition-level locations
are intentional. Bytecode/Sol, ARC/raw, cost-manifest checks, automatic refresh,
inlays and expectation actions are outside this initial command.
