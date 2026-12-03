# Capabilities as coeffects (amendment)

3 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md). Nothing here
is decided and nothing changes code. It answers that proposal's open question
28.4 ("how scoped capabilities interact with the existing linearity system")
and gives §6.3's "a capability object" a concrete meaning.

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
capability coeffect Board : Cap.Serial.
capability coeffect Station : Cap.Net.
capability coeffect Esptool : Cap.Proc.
```

`capability` marks a coeffect whose type is a capability type (§4). Four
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

## 6. Gating

Per the [profile gating proposal](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md)
§6, where the comma list after the language profile is the extension point,
capabilities are a second feature name:

```
profile sol, effects, capabilities.
```

`capabilities` requires `effects`. Without it, `capability coeffect` is a
profile error and the token-free primitives behave exactly as today. A
program that does not opt in does not change meaning.

At run time, `sol --sandbox` refuses token-free primitives in every unit,
including ones without the feature, so a person can run an unknown script
with only what they granted. That is a runtime guard: it reuses the existing
`guardImmediate` check in `sol-vm/Sol/Hal.hs` that already blocks immediate
I/O in some modes.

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
capability coeffect Board : Cap.Serial.
capability coeffect Esptool : Cap.Proc.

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

- **§5.1:** add the `capability` modifier and its four rules (§3 here).
- **§5.4 Propagation:** capability coeffects are excluded from contract
  inference (scripts amendment, Proposal A).
- **§6.3 Resource ownership:** "a capability object" means a copyable token
  coeffect; the opened resource is a linear handle owned by its user.
- **§7 Preflight:** `--requirements` reports capabilities and literal targets.
- **§21 Tiers:** `capabilities` is opt-in in every profile; Builtin may use
  it once the escape check (§3.2) holds there.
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
4. **Manifest field.** Grants in `fpr.toml` (`[grants]`) for project
   scripts, or command line only? Recording grants in the manifest makes
   routine runs shorter, but turns a reviewed decision into a default.
5. **Revocation after `with managed`.** A token that survives through
   `unsafe` could be checked at use (a generation counter on the root).
   Worth the runtime cost, or rely on §3.2 alone?

## 10. Implementation sketch

Docs only for this PR. If accepted:

1. `capability` modifier and the four rules in `compiler/Effects.hs`:
   exclusion from inference, the escape and storability check, the
   provision rule, and a capabilities section in the reports.
2. `std/cap`: abstract types, the derivations, `Cap.delegate`.
3. Sol HAL (`sol-vm/Sol/Hal.hs`, `Sol/Http.hs`): token-taking forms of
   `Serial.*`, `Http.*`, `Proc.*` and the `Fs.*Now` writes; grant parsing
   for `--allow`; `--sandbox` through `guardImmediate`.
4. The `capabilities` feature name on the profile line (after the gating
   implementation lands).
5. A first site: `radio_ota.sol` or `check_power.sol` (serial plus process),
   ported with grants, a dry run with none, and a test that a helper without
   the declaration is refused.

Size: the checker rules and `std/cap` are small; the HAL surface (adding a
token argument to about twenty-five primitives, with compatibility forms) is the
bulk of the work.
