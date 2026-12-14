# Capabilities as coeffects (amendment)

3 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md). When first
written, nothing here was decided and nothing changed code. A first slice
was later recorded in this page (4 December). It answers that proposal's
open question 28.4 ("how scoped capabilities interact with the existing
linearity system") and gives §6.3's "a capability object" a concrete meaning.

**Status (8 December 2026):** the [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§1.2 keeps the named effects / coeffects / capability surface **explicitly
experimental** through 1.0-rel, and requires Sol to opt in rather than
implying the feature. That is the second horn of §6.3 below (do not turn
the named surface on by default and then treat it as unstable).

## 0. In one paragraph

A **capability coeffect** is a named coeffect whose value is an unforgeable
permission token: the only way to open a serial port, reach a host or run a
process. Primitives that touch the outside world take the token as an
argument. The token can only be derived from one the program already has,
starting from a root that the runtime grants from the command line (Sol) or
the `.qa` manifest (QOS). A capability requirement is **never inferred**:
every function that reads it, or calls something that needs it, declares it,
or the function is refused. A capability value cannot leave the scope that
provides it. Effects stay what they are. A capability says what code may
touch; an effect says what happens and lets a handler decide. Dry-run and
fixture handlers need no capabilities, so they cannot touch real devices.
`profile sol` turns effects and capabilities on by default; the other
profiles opt in (§6).

## 1. Why

Coeffects today are config records. Of the ten declarations outside tests,
eight are a script's settings (`Conf`, `BuildEnv` ×3, `RunOpts`,
`ArchiveEnv`, `BundleEnv`, `InstallEnv`), one is `TargetBoard : String` in
the example, and one is `Ops.Workspace : String`. They save threading a
parameter, and `with managed` gives scoped cleanup, but a top-level binding
would do most of the same work.

Meanwhile nothing limits what a script may touch. The scripts amendment
(§8 there) settled that "an uncontracted function may always do raw I/O".
`Serial.open port 115200` (`check_power.sol`, `check_journal.sol`,
`check_endurance.sol`), `Http.request`, `Proc.runNow` (41 uses in
`sol/lib`, `tools` and `radio_ota.sol`) and the `Fs.*Now` writes are
available to every function in every script, and to every library it
`use`s. A library helper can open a port or call a host, and its signature
does not say so.

Coeffects already have most of what capabilities need. They are named and
typed (§5.1), statically required and checked (§5.2–5.4), provided in a
scope (`with`), released by `with managed` (§6.2), and listed by
`sol --requirements` (§7). What they lack is unforgeability, a rule that
raw access goes through them, and a guarantee that the value cannot escape.

## 2. Two things, kept apart

| | Capability token | Resource handle |
|---|---|---|
| Example | `Cap.Serial` for `/dev/ttyACM0` | the open port, Sol's existing linear `Serial` |
| Means | permission to open or reach | the open thing |
| Copying | freely copyable, read-only | linear: one owner |
| Lives in | a capability coeffect | an argument or a managed provider |

Review bug 9 decided that a coeffect is read-only context, never a linear
value ("a resource is owned by whoever uses it, not shared as context").
This amendment keeps that decision. The token is the coeffect. The handle it
opens is an ordinary owned value. That answers question 28.4: capabilities
do not interact with linearity, because the linear part is the handle.

## 3. Declaring a capability

```
Board   = Coeffect Cap.Serial.
Station = Coeffect Cap.Net.
Esptool = Coeffect Cap.Proc.
```

A coeffect is a capability coeffect when its type is a capability type (§4);
no extra keyword is needed. The declarations use the `Name = Coeffect T`
form from the [declaration syntax amendment](2026-12-04-EFFECT-DECLARATION-SYNTAX.md).
(An earlier draft of this page spelled it `capability coeffect Board : Cap.Serial.`.) Four
rules apply to it and to no other coeffect.

**3.1 Never inferred.** Proposal A of the scripts amendment infers the
contract of a function without one. For a capability coeffect it does not.
A function that does `get Board`, or calls a function whose contract needs
`Board`, must list `| coeffect Board` itself or provide `Board` with `with`:

```
flash : Image -> Result Unit FlashErr | coeffect Board.
flash img = case Serial.open (get Board) 921600 of
    Ok port -> writeImage port img
  | Err why -> Err (NoPort why).

helper img = flash img.
-- error: 'helper' needs capability 'Board' (via 'flash') but does not
--        declare it; add '| coeffect Board' or provide it with 'with'
```

Other coeffects and all effects keep inferring as decided. The reason for the
difference: a config record changing in a helper's contract is harmless,
while a helper quietly gaining the power to open a device is exactly what
capabilities exist to show. §9 lists a softer alternative.

**3.2 No escape.** A capability value cannot be:

- the result of the `with` body that provides it (through blocks, branches,
  tuples, records and lists, as the existing `managedEscapeErrors` rule
  already checks for managed providers);
- stored in a record, list or map that outlives the scope;
- captured by a closure that is returned or stored;
- sent to an actor, except through `Cap.delegate` (§5.3).

The existing managed-escape rule notes that "a value stored elsewhere and
called later is not caught". For capabilities that gap must be closed before
this ships. The simplest closure is a type-level one: capability types are
not storable (like `Vector` in `Sys.loop` state). They may appear only as a
`get` result, a function argument, or a `with` provider.

**3.3 Provided only from an existing capability.** `with v as Board in { … }`
type-checks only if `v` has the capability type, and the only functions that
return capability types are in `std/cap` and take an existing capability
(§4). So an inner scope can narrow what it was given, never widen it.

**3.4 Visible in reports.** `sol --requirements` prints capability
requirements in their own section, with the concrete path, host or
executable where it is a literal at the derivation site:

```
capabilities:
  Board    serial /dev/ttyACM0     (radio_ota.sol:41 via flashSlot)
  Esptool  process esptool.py      (radio_ota.sol:38)
  Station  net 192.168.4.1:80      (radio_ota.sol:52 via upload)
```

That listing is the permission set a person approves before running the
script.

## 4. Capability types and `std/cap`

Capability types are abstract. Their constructors are private to `std/cap`
and the runtime.

```
Cap.Root                          -- everything the run was granted
Cap.Serial, Cap.Net, Cap.Proc, Cap.Fs

Cap.serial   : Cap.Root -> String -> Result Cap.Serial String
Cap.net      : Cap.Root -> String -> Result Cap.Net String      -- host[:port]
Cap.proc     : Cap.Root -> String -> Result Cap.Proc String     -- executable
Cap.fs       : Cap.Root -> String -> Result Cap.Fs String       -- path prefix

Cap.readOnly : Cap.Fs -> Cap.Fs
Cap.under    : String -> Cap.Fs -> Result Cap.Fs String         -- narrower prefix
Cap.port     : Int -> Cap.Net -> Result Cap.Net String          -- one port of a host
```

Each derivation fails with `Err` when the request is outside what the parent
allows: `Cap.serial root "/dev/ttyUSB1"` fails if only `/dev/ttyACM0` was
granted. Failure is a `Result`, so a script can report it or fall back. A
derived capability is never wider than its parent.

`main` and Sol's top-level `>` statements receive `Cap.Root` as a capability
coeffect, `Root`, provided by the runtime. Every other function that wants
authority gets it from a capability that was handed down.

## 5. Primitives, granting and actors

### 5.1 Primitives take the token

| Today | With capabilities |
|---|---|
| `Serial.open : String -> Int -> Result Serial String` | `Serial.open : Cap.Serial -> Int -> Result Serial String` |
| `Http.request : HttpOptions -> HttpRequest -> Result …` | `Http.request : Cap.Net -> HttpOptions -> HttpRequest -> Result …` |
| `Proc.runNow argv …` | `Proc.runNow : Cap.Proc -> List String -> …` (argv head must match) |
| `Fs.copyNow`, `Fs.renameNow`, writes | take an `Cap.Fs`; the path must be under its prefix |

The token-free forms stay, for compatibility, as `IO` primitives. In a file
that has the `capabilities` feature (§6), calling one is refused unless the
function's contract declares `| effect IO` or the file is `unsafe`. So raw
access is still possible, and always visible in the contract.

Transactional reads and writes that Sol already journals (`readPath`,
`writePath`) are a separate decision (§9.3).

### 5.2 Granting

- **Sol on POSIX:** command-line grants, in the style of Deno:
  `sol --allow serial=/dev/ttyACM0 --allow net=192.168.4.1 --allow proc=esptool.py --allow fs=build/ radio_ota.sol`.
  With no `--allow`, a capability script gets an empty root, and every
  derivation fails with a message naming the flag that would grant it.
  `sol --grant-from-requirements` prints the `--allow` flags for the
  literal requirements in §3.4.
- **QOS:** the `.qa` manifest's permission list becomes the root. This is
  the manifest-declared access already planned for QOS apps.
- **Tests and dry runs:** run with no grants. A dry-run handler that needs
  no capability works; a live handler that does fails at derivation, before
  it touches anything.

### 5.3 Actors

A capability crosses to another actor only through
`Cap.delegate : Actor q -> c -> Result Unit String`, where `c` is a
capability type. The receiving actor's message type must name the
capability field, so the transfer is visible in both actors' types (see the
[typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md)). A plain
`send` of a message containing a capability is refused under §3.2.

## 6. Gating: Sol implies both

Owner's direction (4 December): **`profile sol` implies `effects` and
`capabilities` together.** The other profiles do not.

| Profile line | `effects` | `capabilities` |
|---|---|---|
| `profile sol.`, or any `.sol` file with no line | on | on |
| `profile base.` / `builtin.` / `extbase.` | off | off |
| `profile base, effects.` | on | off |
| `profile base, effects, capabilities.` | on | on |
| `profile sol, -capabilities.` | on | off (migration escape, §6.2) |

This amends the
[profile gating proposal](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md),
which defaults every feature to off. A profile now carries a default feature
set, and the comma list adds to it or (with `-`) removes from it.
`capabilities` requires `effects`; `profile sol, -effects.` therefore also
turns capabilities off. In `fpr.toml`, `kind = "sol"` implies the same
defaults, and `profile = "sol, -capabilities"` overrides them.

Base programs do not change meaning. Sol programs do, which is intended:
Sol is the profile for scripts that touch the outside world, so it is where
declared authority pays off.

### 6.1 Approving grants without long command lines

If every Sol script needed `--allow` flags, routine build scripts would be
tiresome to run. So a run's root comes from the first of these that applies:

1. **`--allow …` on the command line** (§5.2), for one-off runs and CI.
2. **`[grants]` in `fpr.toml`**, for a project's own scripts:
   ```toml
   [grants]
   "tools/radio_ota.sol" = ["serial=/dev/ttyACM0", "proc=esptool.py", "net=192.168.4.1"]
   ```
3. **A recorded approval.** On an interactive run with neither of the
   above, `sol` prints the script's `--requirements` capability list and
   asks once. The answer is stored in `.fpr/grants` keyed by the script's
   content hash, so the same script runs again without asking. When the script
   changes, sol asks again only if its requirements grew; a change that only
   narrows them reuses the approval. A non-interactive run never prompts: it
   fails and prints the flags or the `[grants]` entry to add.

`sol --sandbox` ignores 2 and 3 and uses only the command line, so an
unknown script runs with exactly what was typed. It also refuses token-free
primitives in every unit, through the existing `guardImmediate` check in
`sol-vm/Sol/Hal.hs`.

### 6.2 Migration

Today 84 of the 266 `.sol` files in this repository call a token-free
primitive (163 `Proc.*` uses in 73 files, 87 `Serial.*` in 16, 5 `Http.*`,
7 `Fs.*Now`). Turning the default on in one step would break all of them.

| Phase | Sol default | A token-free primitive in a Sol file |
|---|---|---|
| C0 | capabilities on | allowed, with one warning per call site naming the capability and derivation it needs; runs with a full root plus a warning line |
| C1 | on | refused unless the contract says `\| effect IO`, or the file says `profile sol, -capabilities.` |
| C2 | on | `-capabilities` itself warns; the 84 files are migrated |

The C0 warnings double as the work list. A fixup tool in the style of
`tools/unsafe-fixup.py` can do most of the mechanical part: add the
capability coeffect, change `Proc.runNow argv` to
`Proc.runNow (get Esptool) argv`, and insert the `with (Cap.proc (get Root) "esptool.py") as Esptool`
at the entry. People still choose the coeffect names and the grant scopes.

The Sol effect keywords also become reserved by default. About 20 files
use `stage` or `get` as ordinary names (`tests/run.sol`, `sol/lib/proc.sol`,
`sol/lib/http.sol`, the `get k = CLI.valueOr …` helpers, among others).
Keeping those words contextual, the way `as` is, avoids most renames.

### 6.3 What this commits to at 1.0

The gating proposal promises that a program which does not opt in keeps its
meaning through 1.x. With the 4 December defaults, every Sol script counts
as opted in. So at 1.0-rel, either the effects and capabilities surface
becomes a stable part of the Sol profile, or Sol as a whole stays explicitly
experimental. Turning them on by default and then removing them later would
break every Sol script.

**Decided 8 December 2026** ([goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§1.2): the named surface stays experimental, and Sol does **not** enable it
by default at 1.0. Scripts that use the named surface opt in with
`profile sol, effects.` (or the equivalent), the same way other profiles do.
The 4 December default must be reversed before the freeze.

## 7. With effects and handlers

The split stays clean:

- An effect operation (`Ops.Process.run`, a future `Flash.write`) says
  *what* happens. Its handler decides *how*.
- The live handler is where authority is spent, so it declares the
  capability: `liveProcess : ProcessSpec String -> Result … | coeffect Esptool`.
- `Ops.mockProcessFrom`, `Ops.dryRunWrite` and the fixture handlers stay
  `| pure`. A dry run needs no grants, and cannot touch a device, by
  construction.
- Recovery decisions (`ProcessFailure.resolve` and the like) need no
  capability to decide. They only get authority if the code they resume
  into already holds it.

Example, `radio_ota.sol` shaped:

```
Board   = Coeffect Cap.Serial.
Esptool = Coeffect Cap.Proc.

flashSlot : Image -> Result Unit FlashErr
  | coeffect Board, Esptool | effect FlashFailure.

> with (Cap.serial (get Root) port) as Board in
  with (Cap.proc (get Root) "esptool.py") as Esptool in
  handle FlashFailure.resolve (VerifyMismatch _) -> RetryWith lowerBaud
       | FlashFailure.resolve NoDevice         -> Retry
       | FlashFailure.resolve f                -> exit (Restore f)
  in { flashSlot img }.
```

The signature says this function opens the board and runs esptool, nothing
else. `--requirements` lists the port and the executable. Run without
`--allow serial=…`, it fails at `Cap.serial` with the flag to add.

## 8. Changes to the proposal, section by section

- **§5.1:** a coeffect whose type is a capability type follows the four
  rules in §3 here (declared as `Board = Coeffect Cap.Serial.`).
- **§5.4 Propagation:** capability coeffects are excluded from contract
  inference (scripts amendment, Proposal A).
- **§6.3 Resource ownership:** "a capability object" means a copyable token
  coeffect; the opened resource is a linear handle owned by its user.
- **§7 Preflight:** `--requirements` reports capabilities and literal targets.
- **§21 Tiers:** `capabilities` is on by default in `sol` and opt-in in the
  other profiles (§6); Builtin may use it once the escape check (§3.2) holds
  there.
- **§24 Safety:** property 5 ("unchecked or native operations cannot
  silently bypass checked effect contracts") is met for capability files by
  §5.1; add "a capability cannot be forged, widened or retained past its
  scope".
- **§28 question 4:** answered by §2.

## 9. Open points for the owner

1. **Inference.** Never infer capabilities (§3.1, recommended), or infer
   them within a module and require declarations only on exported names, as
   the library rule already does for other contracts? The softer rule costs
   less typing in long scripts and still shows authority at every library
   boundary.
2. **Granularity of grants.** Path prefixes, hosts and executable names, as
   above, or coarser kinds only (`serial`, `net`, `proc`, `fs`)? Finer is
   more useful for review, coarser is simpler to implement and explain.
3. **Transactional file I/O.** Should `readPath`/`writePath` need an
   `Cap.Fs`? They are already journalled and atomic, so they are less
   dangerous, but they are still authority over the filesystem. Proposed:
   yes for writes, no for reads under the working directory.
4. **Approval store.** §6.1 proposes `[grants]` in `fpr.toml` and
   approvals recorded by content hash. Is a recorded approval acceptable,
   or should every run outside `fpr.toml` need flags? Recording makes
   routine runs painless but turns one review into a standing permission.
5. **Migration pace.** How long C0 (warnings) lasts before C1 (refusals),
   and whether C1 waits until the 84 files are migrated.
6. **Revocation after `with managed`.** A token that survives through
   `unsafe` could be checked at use (a generation counter on the root).
   Worth the runtime cost, or rely on §3.2 alone?

## 10. Implementation sketch

Docs only for this PR. If accepted:

1. Recognising capability-typed coeffects and the four rules in `compiler/Effects.hs`:
   exclusion from inference, the escape and storability check, the
   provision rule, and a capabilities section in the reports.
2. `std/cap`: abstract types, the derivations, `Cap.delegate`.
3. Sol HAL (`sol-vm/Sol/Hal.hs`, `Sol/Http.hs`): token-taking forms of
   `Serial.*`, `Http.*`, `Proc.*` and the `Fs.*Now` writes; grant parsing
   for `--allow`; `--sandbox` through `guardImmediate`.
4. The `capabilities` feature name and per-profile defaults on the profile
   line, with `-feature` removal (after the gating implementation lands);
   `[grants]` in `fpr.toml`, the approval store and the C0 warnings (§6).
5. A first site: `radio_ota.sol` or `check_power.sol` (serial plus process),
   ported with grants, a dry run with none, and a test that a helper without
   the declaration is refused.

Size: the checker rules and `std/cap` are small; the HAL surface (adding a
token argument to about twenty-five primitives, with compatibility forms) is the
bulk of the work.

## 11. Built: a first slice (4 December)

This section records what is implemented, and where it differs from §3 to
§6. The open points in §9 were taken as recommended unless noted. Sol only:
the native profiles accept the `capabilities` feature name but have no
capability primitives.

**A capability is a coeffect whose type is a capability type.** There is no
`capability` keyword
([declaration syntax](2026-12-04-EFFECT-DECLARATION-SYNTAX.md) §2):
`Board = Coeffect Cap.Serial.` The types are `Cap.Root`, `Cap.Serial`,
`Cap.Net`, `Cap.Proc` and `Cap.Fs`, declared in the Sol preamble. Their
values are made only by the VM ([sol-vm/Sol/Cap.hs](../sol-vm/Sol/Cap.hs)).

**The root (differs from §4).** There is no `Root` coeffect. `Cap.root Unit`
returns the run's root, and the checker lets only a top-level statement (or
`main`) call it. A function that calls it is refused. The effect is the same
as "statements receive `Root`": every function gets its authority from an
argument or a capability coeffect.

**Derivations.** `Cap.serial`, `Cap.net`, `Cap.proc`, `Cap.fs` take the root
and return `Err` naming the missing `--allow` flag when the request is
outside the grants. `Cap.readOnly`, `Cap.under` and `Cap.port` narrow.
Paths are compared after resolving `.` and `..` in the text; symbolic links
are not followed.

**Primitives (differs from §5.1).** Sol has no overloading, so the forms
that take a token have their own names. The token-free forms are unchanged.

| Token-free | Takes a capability | Checked |
|---|---|---|
| `Serial.open` | `Serial.openWith : Cap.Serial -> Int -> ...` | opens the token's port |
| `Http.request`, `Http.download` | `Http.requestWith`, `Http.downloadWith : Cap.Net -> ...` | the URL's host, and port when narrowed |
| `Proc.runNow`, `Proc.streamNow`, `Proc.inheritNow` | `Proc.runWith`, `Proc.streamWith`, `Proc.inheritWith : Cap.Proc -> ...` | the first word of the command |
| `Fs.copyNow`, `Fs.renameNow` | `Fs.copyWith`, `Fs.renameWith : Cap.Fs -> ...` | written paths are under the prefix; not read only |

Not covered: `Proc.pipeline`, `Proc.start`, `Proc.query`,
`Proc.afterCommit`, `Fs.copyPublishNow`, `Child.*`, streams, and the
journalled `readPath` / `writePath` (§9.3 is still open). A redirect an HTTP
request follows is not checked against the token.

**Granting (§5.2, §6.1).** `sol --allow KIND=VALUE` (repeatable; kinds
`serial`, `net`, `proc`, `fs`). Without it, the `[grants]` table of the
nearest `fpr.toml` above the script:

```toml
[grants]
"tools/radio_ota.sol" = ["serial=/dev/ttyACM0", "proc=esptool.py"]
```

The command line replaces the table. With neither, the root is empty and
every derivation fails. The recorded-approval prompt and
`--grant-from-requirements` are not built (§9.4 is open). `sol --sandbox`
uses only the command line and makes a token-free primitive that has a
token-taking form a panic.

**Checker rules (§3).** In
[compiler/Effects.hs](../compiler/Effects.hs), `capabilityErrors` and
`capInferErrs`:

- Never inferred (§3.1): "'helper' needs capability 'Board' (via 'flash')
  but does not declare it". Other coeffects are still inferred.
- Not forged: the preamble's token constructors may not be written, and a
  forged value is a panic at the primitive.
- Not stored (§3.2): a capability type may not be a field of a declared
  type, may not sit inside another type in a coeffect, and may not be a
  function's result.
- No escape (§3.2): the `with` that provides a capability coeffect may not
  return the capability or a function that reads it.

Not caught: a closure that captured a token and is stored or passed
somewhere other than the `with`'s result. The gap §3.2 says must close
before this ships is still open. Actors and `Cap.delegate` (§5.3) are not
built. Nothing stops a script sending a token in a message.

**Report (§3.4).** `sol --requirements` ends with a `Capabilities:` section:
the capability coeffects declared, each derivation from the root with its
literal target, and the token-free primitives the script still calls with
the form that takes a capability. It does not yet tie a derivation to the
coeffect it is provided as.

**The feature (§6).** `capabilities` is a feature name. The `sol` profile
has `effects` and `capabilities` by default; `profile sol, -capabilities.`
removes one; `capabilities` needs `effects`. In this slice the feature only
changes the report: a file with `-capabilities` gets a count instead of the
work list.

**Migration (§6.2): phase C0, quieter than proposed.** Token-free primitives
run as before, with no warning at run time. The 84 scripts that use them are
unchanged and none was ported. The work list is the report. A warning per
call site on every run would have changed the output of every build script
and of the checks that compare it. No fixup tool was written.

**First site (§10.5).** A new example,
[sol/examples/capabilities.sol](../sol/examples/capabilities.sol), instead of
`radio_ota.sol` or `check_power.sol`, which need hardware to run. Tests:
group 46 of [tests/EffectsCheck.hs](../tests/EffectsCheck.hs).

**Not built:** the QOS manifest root, revocation (§9.6), native-profile
primitives.

**Added later on 4 December: token forms in the statement rule.** The token
forms were missing from the `>` statement check, so a transactional
statement that reached `Proc.runWith` failed with a panic when it got
there. They are now refused before anything runs, like the operations they
guard (`tokenOperations` in
[sol-vm/Sol/Main/Statements.hs](../sol-vm/Sol/Main/Statements.hs)). They
stay out of the `| effect IO` check: a function that holds a capability
coeffect does not declare `IO` as well.
