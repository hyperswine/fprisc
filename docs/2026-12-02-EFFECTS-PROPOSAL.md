# Proposal: Restricted Effects and Coeffects for FP-RISC and Sol

**Status:** Implemented (Milestones 1–6)
**Scope:** FP-RISC Core, Base, ExtBase and Sol
**Primary application:** Systems programming, library development and operational scripting

> **Implementation summary (Milestones 1–6):**
> - **M1–M3 (`compiler/Effects.hs`, `compiler/Frontend/Parser.hs`)**: `coeffect`/`effect` declarations, `| pure` / `| coeffect` / `| effect` contracts, `with [managed] ... as C in { ... }`, `get`, `perform`, pattern-matching `handle ... in`, `forward`, `exit`, hidden-argument and handler-record lowering.
> - **M4 (`sol/lib/ops.sol`, `sol-vm/Sol/Txn.hs`)**: Structured operational effects (`FileRead`, `FileWrite`, `Process`, `Warning`, `FileConflict`, `ProcessFailure`), `Ops.tempWorkspace` recursive cleanup, `Ops.writeChecked`, `Ops.runWithRetry`, and `stage "Name" { ... }` boundaries.
> - **M5 (`compiler/Effects.hs`, `std/effect.fpr`)**: Restricted higher-order effect/coeffect parameter propagation, monomorphic `$exit` twins for exiting callbacks, `std/effect` traversals, native handler specialization, and 3-way Native AOT / Sol VM / Sol JIT conformance.
> - **M6 (`sol-vm/Sol/Main.hs`, `sol-vm/Sol/Hal.hs`, `sol/lib/ops.sol`)**: `sol --requirements`, `--effects`, `--plan`, `--check`, `--trace[=FILE]` (with secret redaction), dry-run/fixture handler helpers, and stage journals with `sol --resume`.
> - **Verification**: `tests/EffectsCheck.hs` (38 test groups) and `sol/examples/ops_pipeline.sol`.

## 1. Overview

This proposal introduces a deliberately restricted effect and coeffect system to FP-RISC.

Effects describe operations and interactions that a computation may perform. Coeffects describe contextual values, resources and capabilities that a computation requires from its environment.

Together, they extend FP-RISC's existing approach to expressing computational contracts through types, preconditions, measures, linearity and resource bounds.

The intended purpose is to make interactions with inherently stateful, unreliable or externally controlled systems more explicit, composable and predictable without compromising FP-RISC's functional programming model.

Sol is expected to be one of the primary beneficiaries, particularly for scripts involving:

- Filesystems and configuration.
- External processes and toolchains.
- Databases and remote services.
- Serial devices and embedded hardware.
- Build, test and deployment workflows.
- Interactive decisions and recovery policies.
- Transactions with multiple publication boundaries.

The proposal deliberately avoids general continuation manipulation, multi-shot handlers, unrestricted effect polymorphism and sophisticated effect inference.

## 2. Motivation

### 2.1 Limitations of the existing programming model

FP-RISC has established a relatively expressive foundation for describing pure computations and composing domain-specific libraries.

Projects such as HDL, CoSCAD and existing application libraries demonstrate that functions, records, ADTs, signatures and ordinary higher-order operations are sufficient for expressing sophisticated domain models.

However, interactions with external systems remain comparatively awkward.

A function may currently perform filesystem operations, send messages, execute processes or access resources without those requirements necessarily being apparent from its type.

For example:

```haskell
build : Project -> Result Artifact Error.
```

This signature does not establish whether `build`:

- Reads a configuration file.
- Requires particular environment variables.
- Executes external programs.
- Modifies the filesystem.
- Requires network access.
- Acquires or retains external resources.

These dependencies must be established through documentation or by inspecting the implementation.

### 2.2 Existing Sol scripting issues

The November 26 Sol scripting review identifies several recurring problems with real operational scripts.

Transactions are frequently bypassed through immediate filesystem operations and external process execution. Longer workflows require intermediate artifacts to be available before the complete script terminates.

Scripts also frequently implement their own mechanisms for discovering executables, reading environment variables, locating files, handling subprocess failures and acquiring external resources.

The HDL synthesis workflow provides a concrete example:

```text
Generate RTL
    -> Write RTL artifact
    -> Execute synthesis tool
    -> Write mapped netlist
    -> Execute placement and routing
    -> Generate bitstream
    -> Program physical device
```

The entire workflow cannot realistically be treated as a single atomic transaction.

Some operations can be staged and discarded. Others produce immediate and potentially irreversible external effects.

The current approach therefore relies heavily on immediate operations, manually constructed staging directories and application-specific error handling.

The objective is not to eliminate these mechanisms but to give them a coherent and inspectable programming model.

### 2.3 Environmental requirements are discovered too late

A script may depend on:

- A `.env` file.
- A typed `build.config` file.
- A particular executable.
- A valid database connection.
- An accessible serial device.
- A temporary workspace.

Without explicit environmental contracts, these dependencies may only be discovered after the script has begun making changes.

The language should make it possible to establish and validate important environmental requirements before executing the computations that depend on them.

### 2.4 Failure handling is frequently too restrictive

`Result` and `Option` are appropriate for representing ordinary computational outcomes.

However, an external operation may encounter a situation that does not necessarily warrant terminating its enclosing computation.

Examples include:

- An existing file conflicting with a requested write.
- An external process timing out.
- A missing optional configuration.
- A numerical approximation exceeding a preferred threshold.
- An operation requiring user confirmation.
- An external service returning an uncertain outcome.

The appropriate response may depend on the surrounding operational context.

Returning an error through every intermediate function can obscure the main computation. Trapping is unnecessarily restrictive, while automatically choosing a recovery strategy inside a library embeds policy into mechanism.

Effects provide another option: request a typed decision from the surrounding context and continue the computation using the supplied response.

## 3. Design goals

The effect and coeffect system should:

- Make important interactions and environmental requirements visible in function signatures.
- Preserve the existing semantics of ordinary FP-RISC computations.
- Allow libraries to expose operations independently of their implementations.
- Separate operational policy from reusable library mechanisms.
- Support scoped acquisition and cleanup of resources.
- Allow recoverable situations to be resolved without unwinding the entire computation.
- Integrate with Sol's transactional execution model.
- Enable meaningful preflight checks and execution diagnostics.
- Remain opt-in for ordinary application and library development.
- Avoid unnecessary compiler and runtime complexity.

The feature should primarily be used at boundaries where ordinary value-oriented functional programming is insufficient.

Pure numerical computation, circuit construction, geometry generation and ordinary collection processing should generally remain unaffected.

## 4. Effects and coeffects

The two concepts describe complementary aspects of a computation.

| Concept | Meaning |
|---|---|
| Input type | Values explicitly supplied to a function |
| Precondition | Conditions that must hold for its inputs |
| Coeffect | Context required from the surrounding environment |
| Effect | Operations a computation may request |
| Output type | Values produced by the computation |
| Measure | A basis for establishing termination |
| Resource bound | Limits on computational resource usage |

An illustrative function signature:

```haskell
deploy : Artifact -> Result Report Error
    | coeffect DeployConfig, MainDB
    | effect Process, FileWrite, DatabaseWrite.
```

This function requires deployment configuration and a database connection, and may request process execution, filesystem modifications and database modifications.

The effect declaration is an upper bound on permitted operations, not a claim that every listed operation will occur.

Similarly, a coeffect declaration establishes what must be available to the computation, even if a particular execution path does not use every requirement.

## 5. Named coeffects

### 5.1 Declaration

A coeffect is a named, typed contextual dependency.

```haskell
coeffect BuildConfig : Config.
coeffect DeployConfig : Config.
coeffect MainDB : DB.Connection.
coeffect Toolchain : BuildTools.
```

Coeffect identity is distinct from the type of the supplied value.

`BuildConfig` and `DeployConfig` may both contain values of type `Config`, while representing different contextual requirements.

Coeffect names should have module-qualified identities, avoiding ambiguity between independently developed libraries.

There is no type-directed instance search or implicit selection between providers based on their value types.

### 5.2 Requiring context

A function declares the coeffects it requires as part of its signature.

```haskell
generate : Project -> Circuit
    | coeffect BuildConfig.

generate project =
    config = get BuildConfig;
    constructCircuit project config.
```

The `get` operation retrieves the value associated with the named coeffect.

A function cannot retrieve a coeffect unless that dependency is available through its declared requirements or an enclosing provision scope.

### 5.3 Providing context

The `with` expression establishes a scoped provider for a named coeffect.

```haskell
with (open "build.config") as BuildConfig in {
    circuit = generate project;
    analyse circuit
}.
```

The example assumes that `open` produces a managed provider of a validated configuration value.

Any function called within the block may require `BuildConfig`, subject to the usual static checking rules.

The provider is available only within the scope of the `with` expression.

Outside the scope, the following would be invalid unless the caller independently provides or declares the requirement:

```haskell
circuit = generate project.
```

A diagnostic should identify the unsatisfied requirement and the function that requires it.

### 5.4 Propagation

A function calling another function with coeffects must either:

1. Declare the corresponding coeffects itself.
2. Supply them locally using `with`.

For example:

```haskell
load : String -> Model
    | coeffect Workspace.

analyse : Model -> Report
    | coeffect BuildConfig.

run : String -> Report
    | coeffect Workspace, BuildConfig.

run name =
    model = load name;
    analyse model.
```

Providing `Workspace` locally removes that requirement from the outward contract:

```haskell
runLocal : String -> Report
    | coeffect BuildConfig
    | effect FileRead.

runLocal name =
    with (Workspace.open ".") as Workspace in {
        run name
    }.
```

The acquisition operation may itself introduce effects and coeffects, which remain part of the enclosing function's contract.

## 6. Managed context providers

The `with` mechanism should support both immutable values and managed resources.

### 6.1 Immutable context

```haskell
with config as BuildConfig in {
    generate project
}.
```

An existing immutable value is made available within the scope.

No resource acquisition or cleanup is necessary.

### 6.2 Managed resources

```haskell
with (DB.connect url) as MainDB in {
    migrate Unit;
    generateReport Unit
}.
```

A managed provider establishes a resource lifecycle.

```text
Acquire
    -> Validate
    -> Provide
    -> Execute body
    -> Release
```

This is similar to a Python context manager, except that the contextual dependency is named and statically tracked through function signatures.

Library authors should be able to construct managed providers using ordinary library abstractions.

An illustrative provider interface:

```haskell
Provider a = {
    acquire : Unit -> Result a ProviderError,
    release : a -> Result Unit ProviderError
}.
```

This is a conceptual interface; its final definition must account for effects, ownership and linear resources.

Acquisition failures prevent the body from executing. Successfully acquired resources must be released when leaving the scope through normal completion or controlled unwinding.

If acquisition of a later resource fails, previously acquired managed resources must be released in reverse acquisition order.

### 6.3 Resource ownership

`get` must not implicitly duplicate linear resources.

A managed resource may instead be exposed through:

- A scoped borrow.
- A capability object.
- An interface whose operations are mediated by the resource owner.
- Another explicitly linear mechanism.

The initial implementation should avoid introducing a general lifetime calculus if scoped capabilities can establish the required guarantees.

A managed resource must not escape its owning scope through a returned value or captured closure.

An effectful or coeffectful closure may retain its declared contextual requirements, rather than implicitly capturing the actual provider.

## 7. Static satisfaction and preflight

There are two different forms of requirement satisfaction.

**Static satisfaction:** The compiler establishes that a suitable provider is available for every required coeffect.

**Runtime satisfaction:** The provider successfully acquires, resolves or validates the requested value.

The compiler cannot establish that `.env` exists on the machine where a script will eventually execute. It can establish that the script has a provider responsible for supplying its required configuration.

Sol should support entry-point provisioning so that startup requirements can be resolved before the main computation begins.

For example:

```haskell
coeffect Environment : DeploymentEnv.
coeffect BuildConfig : Config.
coeffect Toolchain : BuildTools.

main : Unit -> Report
    | coeffect Environment, BuildConfig, Toolchain
    | effect Process, FileWrite.
```

A script entry-point wrapper or provisioning declaration could establish the required context:

```haskell
with (Env.load ".env") as Environment in {
    with (Config.load "build.config") as BuildConfig in {
        with (Tools.discover Unit) as Toolchain in {
            main Unit
        }
    }
}.
```

If configuration is missing, malformed or incomplete, the main computation does not execute.

Sol could expose this information through commands such as:

```text
$ sol --requirements build.sol

Required context:
  Environment
    Provider: .env
    DATABASE_URL: present
    API_KEY: present

  BuildConfig
    Provider: build.config
    Schema: Config
    Status: valid

  Toolchain
    yosys: available
    nextpnr: unavailable

Preflight failed.
Main computation not executed.
```

Secret values must not appear in requirement reports.

Preflight should distinguish non-modifying validation from resource acquisition that may itself have external consequences.

The runtime availability of a resource is not guaranteed indefinitely. A database connection may subsequently fail, a file may change, or a device may disconnect. Such situations still require ordinary runtime handling.

## 8. Effect declarations

An effect defines a named collection of typed operations.

```haskell
effect Process {
    run : ProcessSpec -> ProcessOutcome
}.

effect Warning {
    report : Diagnostic -> Unit
}.

effect Confirm {
    ask : Confirmation -> Bool
}.
```

Effects may be defined by ordinary libraries rather than being restricted to a predefined set of language-level operations.

An effect operation describes a request. Its implementation is supplied by a handler.

Different handlers may interpret the same request differently.

For example, a process effect may be interpreted by:

- A native process executor.
- A restricted build environment.
- A test fixture.
- A dry-run handler.
- A remote execution service.

## 9. Performing effects

The `perform` expression invokes an effect operation.

```haskell
runTool : ProcessSpec -> ProcessOutcome
    | effect Process.

runTool spec =
    perform Process.run spec.
```

The result of `perform` has the return type declared by the effect operation.

A checked function must declare the effects it may perform, including effects introduced transitively by functions it calls, unless those effects are handled locally.

Effects should remain visible through module interfaces and higher-order function types where applicable.

## 10. Pattern-matching handlers

Handlers use a syntax resembling ordinary pattern matching.

```haskell
handle
    ProcessFailure.resolve failure ->
        RetryWith (changeSeed failure.spec)
  | Warning.report warning ->
        print (format warning)
in
{
    build project
}.
```

Each handler clause identifies an effect operation and binds its arguments.

The handler is installed within the scope of the `in` block.

When a computation performs an operation, the nearest applicable handler is selected.

Ordinary pattern matching and guards may be supported within handler clauses, subject to the same principles as existing FP-RISC function definitions.

The handler body may perform ordinary computations and may itself require coeffects or perform effects.

These additional requirements must be reflected in the enclosing computation's contract.

## 11. Automatic single-shot resumption

A handler normally returns a value to the original `perform` expression.

For example:

```haskell
effect FileConflict {
    resolve : ConflictInfo -> ConflictDecision
}.

ConflictDecision = Type (
    Replace
  | KeepExisting
  | Rename String
  | Skip
).
```

A handler:

```haskell
handle
    FileConflict.resolve info ->
        if info.identical then KeepExisting
        else if info.generated then Replace
        else Skip
in
{
    copyFiles files
}.
```

The computation performing `FileConflict.resolve` receives the resulting decision and continues.

There is no explicit continuation object.

The handler's final expression automatically supplies the result of the corresponding `perform`.

This is single-shot, synchronous resumption by construction.

The initial handler model does not support:

- Resuming a computation multiple times.
- Retaining a continuation for later use.
- Cloning execution state.
- Returning to an arbitrary earlier computation.
- Arbitrary suspension and re-entry.

Most operational scripting requirements can be satisfied without these mechanisms.

## 12. Exiting a handled computation

A handler may explicitly terminate its enclosing handled scope using `exit`.

```haskell
handle
    ProcessFailure.resolve failure ->
        if failure.attempt < 3 then Retry
        else exit (Failed failure)
in
{
    Completed (build project)
}.
```

Normal handler completion must produce a value compatible with the operation's return type.

An `exit` expression instead produces the result of the enclosing handled computation.

For example:

```text
ProcessFailure.resolve : Failure -> RecoveryDecision
```

A normally completing handler returns `RecoveryDecision`.

If the enclosing handled block returns `BuildOutcome`, then `exit` must supply `BuildOutcome`.

The continuation after the original `perform` is not executed when the handler exits.

Managed resources belonging to scopes that are left must be released through the defined unwinding mechanism.

The precise relationship between `exit` and transaction boundaries is defined separately. Exiting a handler scope does not automatically imply global process termination or rollback of previously committed operations.

## 13. Handler forwarding and nesting

Nested handlers should allow specialised policies to be established for particular scopes.

For example:

```haskell
handle
    Warning.report warning ->
        Log.record warning
in
{
    handle
        Warning.report warning ->
            if warning.severe then exit (Failed warning)
            else forward Warning.report warning
    in
    {
        validateAndBuild project
    }
}.
```

An explicit forwarding operation delegates to an outer applicable handler.

The original computation resumes when the forwarded operation produces a result.

The initial semantics should avoid accidental recursion in handlers. Performing an operation from its own handler should not silently re-enter the same clause.

A simple initial rule is that the current handler is masked while executing its clause for the handled effect. An explicit nested handler may establish a new interpretation.

A locally handled effect is removed from the outward effect contract only when all possible operations are handled and none are forwarded or otherwise escape.

## 14. Effects as recoverable conditions

Effects are not limited to direct OS operations. They may represent situations that require a policy decision.

A reusable library should be able to identify a situation without determining how the entire application must respond.

### 14.1 Missing resources

```haskell
effect MissingFile {
    resolve : Path -> Bytes
}.
```

A library may request replacement content when an expected file is unavailable.

```haskell
handle
    MissingFile.resolve path ->
        defaultConfigBytes
in
{
    loadConfiguration path
}.
```

A different handler could request an alternative path, retrieve a cached copy or exit the enclosing computation.

### 14.2 Process failures

```haskell
ProcessDecision = Type (
    Retry
  | RetryWith ProcessSpec
  | UseExisting Artifact
  | Abandon
).

effect ProcessFailure {
    resolve : ProcessFailureInfo -> ProcessDecision
}.
```

An FPGA synthesis script could use:

```haskell
handle
    ProcessFailure.resolve failure ->
        if failure.attempt >= 5 then Abandon
        else if failure.tool == "nextpnr"
            then RetryWith (changeSeed failure.spec)
        else if failure.timedOut then Retry
        else Abandon
in
{
    synthesise design
}.
```

The library implements execution, validation and bounded retry behaviour.

The handler determines the recovery policy.

Retries are ordinary repeated operations, not repeated resumptions of a continuation.

Retrying an operation must account for its possible external consequences. An uncertain or irreversible operation must not automatically be repeated merely because it returned a failure.

### 14.3 Warnings

```haskell
effect Warning {
    report : Diagnostic -> Unit
}.
```

A handler may record a warning and allow execution to continue.

```haskell
handle
    Warning.report warning ->
        Log.record warning
in
{
    analyse model
}.
```

Another handler may escalate selected warnings:

```haskell
handle
    Warning.report warning ->
        if warning.severe then exit (Failed warning)
        else Log.record warning
in
{
    Completed (analyse model)
}.
```

### 14.4 Interactive decisions

```haskell
effect Confirm {
    ask : Confirmation -> Bool
}.
```

A library may request a decision without directly depending on a terminal, GUI or other interactive mechanism.

The operation could be handled by an interactive prompt, an automated policy, a test fixture or a QOS application interface.

A noninteractive execution environment should not unexpectedly become interactive because a deeply nested library function directly reads from standard input.

## 15. Relationship to Result and Option

Effects do not replace ordinary algebraic data types for representing failure.

| Mechanism | Intended meaning |
|---|---|
| `Option` | A value may be absent |
| `Result` | A computation has a meaningful success or failure outcome |
| `perform` | A computation requests an operation or contextual decision |
| Handler return | Supply a value and continue |
| Handler exit | Terminate the enclosing handled computation |
| Transaction abort | Discard changes within an uncommitted transaction |
| Runtime fault | A computational or safety invariant has been violated |

A parser should still return `Result` when given malformed input.

A deployment library encountering malformed configuration may then use an effect to request an operational decision.

This separates discovering a problem from deciding what to do about it.

Runtime faults such as memory corruption, invalid internal invariants or resource exhaustion must not become arbitrarily resumable.

Effects may expose explicitly supported fallback operations, but a handler cannot make an invalid computation safe simply by choosing to continue.

## 16. Effects and transactions in Sol

### 16.1 Existing limitations

The current Sol transactional model works particularly well for short operations whose changes can remain staged until the script completes.

Longer workflows are different.

External processes may require real files to exist. A physical device cannot generally participate in a filesystem transaction. Network operations may have consequences that cannot be undone locally.

The scripting environment should represent these differences explicitly.

### 16.2 Transaction handlers

An effect may be interpreted through a transactional handler.

```haskell
handle
    FileWrite.write request ->
        Transaction.stage request
  | FileRead.read request ->
        Transaction.read request
in
{
    modifyProject project
}.
```

The handler establishes a transactional view of the participating resources.

Writes may be staged, and subsequent reads may observe the staged changes according to the transaction's defined isolation semantics.

The transaction implementation determines the precise guarantees it provides.

An effect declaration does not itself guarantee atomicity, isolation or rollback.

### 16.3 Recovering within a transaction

A handled operational condition should not automatically invalidate the enclosing transaction.

For example:

```text
Stage file A
Stage file B
Encounter conflict on file C
    -> Handler returns Skip
Stage file D
Commit transaction
```

The transaction can still publish A, B and D.

An explicit abort or an unrecoverable transaction failure would instead discard the uncommitted changes.

A handler may recover from a problem only if the transaction remains in a valid state. Operations that invalidate the transaction must not be treated as successfully recovered without an appropriate repair mechanism.

### 16.4 Commit stages

Sol should support explicit publication boundaries within longer workflows.

Illustrative syntax:

```haskell
rtl = stage "Generate RTL" {
    generateAndPublishRTL design
};

netlist = stage "Synthesis" {
    synthesise rtl
};

bitstream = stage "Routing" {
    route netlist
};

stage "Publish" {
    publish bitstream
}.
```

The precise implementation may be a language construct or a specialised library abstraction.

Each stage establishes an execution and publication boundary.

If routing fails after synthesis has committed, the synthesis artifacts may remain available for diagnostics, retry or subsequent execution.

This avoids requiring the entire workflow to be atomic.

### 16.5 Exit and rollback

A handler's `exit` must not implicitly undo unrelated or already committed operations.

The initial design should distinguish:

- Exiting an ordinary handled scope.
- Aborting an active transaction.
- Successfully completing a transaction.
- Failing after an earlier stage has committed.

A transaction should have an explicit commit policy. For a transaction configured to commit only after successful body completion, an abnormal exit crossing the transaction boundary should abort its uncommitted changes.

Returning a normal application value from a handler is not automatically an abort.

### 16.6 External operations

Unrestricted external processes and physical device operations must not be presented as transactional unless the underlying system provides appropriate guarantees.

An external operation may instead be:

- Executed in an isolated workspace.
- Restricted by a capability or sandbox.
- Followed by explicit output validation.
- Compensated where supported.
- Recorded as irreversible.

Sol should report the difference between guaranteed rollback and best-effort compensation.

## 17. Black-box operation contracts

External processes should be expressible through structured operation descriptions rather than arbitrary shell commands alone.

An illustrative process specification:

```haskell
spec = {
    executable = "yosys",
    args = ["-s", "synth.ys"],
    reads = ["design.il", "synth.ys"],
    writes = ["design.json"],
    timeoutMs = 120000,
    network = False,
    successCodes = [0]
}.
```

Such descriptions may be used by effect handlers to establish:

- Input and output dependencies.
- Resource permissions.
- Execution limits.
- Expected exit conditions.
- Post-execution validation.
- Diagnostic reporting.
- Retry and caching policies.

Declared process behaviour is not necessarily enforced behaviour.

For example, a claim that a subprocess does not access the network is only a guarantee if the underlying execution mechanism actually restricts network access.

Sol should distinguish declared, observed and enforced properties.

## 18. Example: Integrated Sol build script

The following illustrates the intended programming model.

```haskell
coeffect BuildConfig : Config.
coeffect Toolchain : BuildTools.
coeffect Workspace : Directory.

effect ProcessFailure {
    resolve : ProcessFailureInfo -> ProcessDecision
}.

effect Warning {
    report : Diagnostic -> Unit
}.

effect FileConflict {
    resolve : ConflictInfo -> ConflictDecision
}.

build : Project -> BuildReport
    | coeffect BuildConfig, Toolchain, Workspace
    | effect Process, FileWrite,
             ProcessFailure, Warning, FileConflict.

build project =
    config = get BuildConfig;
    design = Design.create project config;

    rtl = stage "Generate RTL" {
        HDL.generateAndPublish design
    };

    netlist = stage "Synthesis" {
        Synth.run rtl
    };

    bitstream = stage "Routing" {
        Route.run netlist
    };

    stage "Publish" {
        Artifact.publish bitstream
    }.

main Unit =
    with (Config.load "build.config") as BuildConfig in {
      with (Tools.discover Unit) as Toolchain in {
        with (Fs.tempWorkspace Unit) as Workspace in {

          handle
              ProcessFailure.resolve failure ->
                  if failure.attempt >= 5 then Abandon
                  else if failure.tool == "nextpnr"
                      then RetryWith (changeSeed failure.spec)
                  else Abandon

            | Warning.report warning ->
                  print (Warning.format warning)

            | FileConflict.resolve conflict ->
                  if conflict.generated then Replace
                  else Skip
          in
          {
              build project
          }
        }
      }
    }.
```

The example assumes that the Sol entry-point environment supplies the standard handlers for primitive process execution and filesystem operations.

The script is primarily a composition of operational policies.

The reusable library owns the domain computation and the mechanics of synthesis.

The surrounding script establishes dependencies, transaction boundaries and recovery strategies.

The same `build` function may be reused in an interactive environment, an automated build system or a test environment by supplying different providers and handlers.

## 19. Restricted static checking

### 19.1 Explicit contracts

The initial system should favour explicit annotations over comprehensive inference.

```haskell
f : Input -> Output
    | coeffect C1, C2
    | effect E1, E2.
```

A checked function cannot introduce undeclared effects or unsatisfied coeffects.

Calls to other functions propagate their declared requirements.

Locally supplied coeffects and fully handled effects are removed from the outward requirements.

Conceptually:

```text
Requirements of a call =
    Callee requirements
    + Requirements of evaluated arguments
```

```text
Requirements of with =
    Provider requirements
    + Body requirements
    - Locally provided coeffect
```

```text
Effects of handle =
    Body effects
    - Fully handled effects
    + Handler effects
```

These rules represent finite sets of named dependencies rather than general-purpose row unification.

The actual checker must also account for partial application, closures, control-flow branches and handler forwarding.

### 19.2 Pure functions

Pure computations should remain straightforward.

```haskell
double x = x * 2.
```

The introduction of effects should not require ordinary numerical, collection-oriented or domain-model functions to carry verbose annotations.

The compiler should be able to establish a conservative pure subset.

An explicit purity assertion may also be supported:

```haskell
optimise : Circuit -> Circuit
    | pure.
```

Unannotated legacy functions must not automatically be trusted as pure by checked callers.

A migration mechanism may distinguish verified pure functions, explicitly checked effectful functions and unchecked legacy functions.

### 19.3 Higher-order functions

Ordinary higher-order functions should remain pure and context-independent by default.

```haskell
List.map : (a -> b) -> List a -> List b.
```

An effectful or coeffectful callback cannot be passed to such a function unless its requirements have been discharged through an appropriate mechanism.

This preserves predictable behaviour for common collection operations.

For example, `List.map` should not unexpectedly perform network requests, modify external state or acquire resources.

Specialised effectful traversal functions may be provided separately.

```haskell
Effect.traverse.
Effect.fold.
Effect.sequence.
```

Where necessary, effect and coeffect polymorphism may be introduced in explicitly designated higher-order library functions.

An illustrative signature:

```haskell
traverse : (a -> b | effect e)
        -> List a
        -> List b
        | effect e.
```

The first version may restrict these variables to direct propagation from callback contracts into enclosing contracts.

General effect-row inference, arbitrary constraints over effect variables and higher-rank effect polymorphism are not required.

## 20. Compiler implementation direction

The initial implementation should favour ordinary elaboration and specialisation over introducing a complex control-flow runtime.

### 20.1 Coeffects as hidden typed arguments

A function:

```haskell
generate : Project -> Circuit
    | coeffect BuildConfig.
```

Could be elaborated into an internal form equivalent to:

```haskell
generateInternal : Config -> Project -> Circuit.
```

`get BuildConfig` accesses the hidden contextual argument.

A `with` expression establishes the argument supplied to calls within its scope.

Managed providers additionally introduce acquisition and cleanup boundaries.

### 20.2 Effects as scoped handler interfaces

An effect operation may be lowered to a call through a typed handler interface.

This may reuse concepts and implementation mechanisms already present in `Sig`, `Struct`, closure conversion and specialisation.

The handler environment is passed to computations that require it.

Where the implementation is statically known, ordinary compiler specialisation may eliminate unnecessary dispatch overhead.

### 20.3 Normal handler completion

Because normal handlers automatically resume exactly once, the execution mechanism can initially resemble an ordinary function call.

```text
perform operation
    -> resolve handler
    -> call handler
    -> receive typed result
    -> continue computation
```

No general continuation capture is required for this behaviour.

### 20.4 Scoped exit

`exit` requires controlled unwinding to the appropriate handler boundary.

The implementation must preserve:

- Resource ownership.
- Managed provider cleanup.
- Region lifetime rules.
- Transaction state.
- Actor fault semantics.
- Scheduler invariants.

The specific implementation may use explicit control-flow lowering, tagged outcomes or a restricted runtime unwinding mechanism.

The design should not require general `shift`/`reset` semantics.

### 20.5 Future suspension

If a concrete use case later requires suspending an effectful computation and resuming it asynchronously, a linear single-shot continuation mechanism may be investigated.

Such a continuation would be owned, consumable and nonduplicable.

This is explicitly outside the initial implementation and should not be introduced merely to support ordinary synchronous handlers.

## 21. Interaction with FP-RISC language tiers

| Tier | Intended responsibility |
|---|---|
| Core | Effect and coeffect contracts, scope checking and operation semantics |
| Builtin | Restricted handlers suitable for bounded and bare-metal execution |
| Base | Filesystem, process, network, actor and resource mechanisms |
| ExtBase | Application-level contextual services and interactions |
| Sol | Provisioning, transactions, stages, orchestration and diagnostics |
| Independent bundles | Domain-specific effects, providers and recovery policies |

Core need not contain privileged definitions for every OS operation.

Effects such as process failure, warning, confirmation and resource conflict can be defined by ordinary libraries.

Builtin and hard real-time code should remain subject to the existing restrictions on allocation, termination and resource usage.

An effect handler must not provide a route around WCET, fuel or memory guarantees.

For statically bounded computations, the effects and possible handlers must themselves have compatible bounds or be rejected.

## 22. Native FP-RISC and Sol compatibility

The feature should have the same observable semantics in native FP-RISC, the Sol VM and future JIT-compiled execution.

Implementations may use different internal representations, but the following must remain consistent:

- Handler selection.
- Coeffect identity and scope.
- Evaluation order.
- Automatic resumption.
- Exit behaviour.
- Resource cleanup.
- Effect and coeffect contract checking.

Source-only bundles should not need separate implementations merely because they are executed in Sol rather than compiled natively.

An external-operation provider may be platform-specific, but its documented interface and guarantees should remain consistent.

This preserves the intended model in which `.fpr` modules can be loaded directly into Sol and used interactively.

## 23. Diagnostics and introspection

Effects and coeffects provide opportunities for improved diagnostics.

Potential Sol commands:

| Command | Purpose |
|---|---|
| `sol --requirements` | Display declared environmental dependencies |
| `sol --effects` | Display permitted operations |
| `sol --check` | Resolve and validate supported startup requirements |
| `sol --plan` | Describe statically identifiable stages and operations |
| `sol --trace` | Record actual effect requests and outcomes |
| `sol --resume` | Resume eligible incomplete workflows |

These capabilities should be implemented incrementally.

The system cannot necessarily determine every operation before execution, particularly when subsequent behaviour depends on external observations.

Planning output should explicitly identify conditional or unresolved operations.

Execution traces should preserve meaningful diagnostics while redacting secrets and sensitive resource contents.

## 24. Safety considerations

The following safety properties should be established before the feature is considered stable:

1. Checked functions cannot invoke undeclared effects or retrieve unavailable coeffects.
2. Resource-bearing context cannot escape its valid lifetime.
3. Managed resources are released during controlled unwinding.
4. Handlers cannot duplicate continuations or implicitly duplicate linear resources.
5. Unchecked or native operations cannot silently bypass checked effect contracts.
6. An effect handler cannot claim transactional guarantees unsupported by its underlying mechanisms.
7. External operation failures distinguish confirmed failure from uncertain outcomes where applicable.
8. Resource and execution bounds remain valid across handler dispatch.
9. Handler resolution is predictable and unambiguous.
10. Previously committed operations are never implicitly treated as rolled back.

Process crashes, power failures and externally terminated execution may prevent normal cleanup. Crash recovery and durable transaction guarantees require separate underlying mechanisms.

## 25. Non-goals

The initial implementation does not attempt to provide:

- General first-class continuations.
- Multi-shot effect handlers.
- General delimited continuation operators.
- Unrestricted effect polymorphism.
- Comprehensive effect and coeffect inference.
- Graded effects or coeffects.
- Typeclass-style implicit handler resolution.
- A universal distributed transaction system.
- Automatic rollback of arbitrary external operations.
- Automatic conversion of all existing IO APIs into effects.

The feature should remain deliberately smaller than a general algebraic effect and coeffect calculus.

## 26. Development milestones

### Milestone 1 — Explicit contracts

- Named effect declarations.
- Named coeffect declarations.
- Explicit function contracts.
- Conservative purity checking.
- Module-qualified effect and coeffect identity.
- Diagnostics for unsatisfied requirements.

### Milestone 2 — Scoped provisioning

- `with` and `get`.
- Immutable contextual values.
- Hidden context argument lowering.
- Managed providers.
- Basic resource lifetime and cleanup rules.
- Sol startup requirement checks.

### Milestone 3 — Scoped handlers

- `perform`.
- Pattern-matching `handle ... in` blocks.
- Automatic single-shot resumption.
- Explicit forwarding.
- Scoped exit.
- Handler-aware contract checking.

### Milestone 4 — Sol operational integration

- Structured filesystem and process effects.
- Transactional handlers.
- Explicit commit stages.
- Resource-aware workspace management.
- Typed process failure and conflict policies.
- Improved OS and device interfaces.

### Milestone 5 — Restricted higher-order support

- Explicitly effectful traversal functions.
- Limited effect and coeffect parameter propagation.
- Handler specialisation.
- Native, VM and JIT conformance tests.

### Milestone 6 — Tooling

- Requirement and effect reports.
- Preflight validation.
- Execution tracing.
- Stage journals.
- Supported dry-run and test handlers.
- Controlled workflow resumability.

Every milestone should be independently useful. Later milestones should not be required merely to obtain the benefits of the earlier ones.

## 27. Initial validation cases

The feature should be tested against existing scripts and applications rather than primarily synthetic language examples.

| Project | Validation scenario |
|---|---|
| HDL | Synthesis stages, routing retries, generated artifacts and FPGA programming |
| CoSCAD | Configuration, export conflicts, numerical warnings |
| FP-RISC | Compiler builds, tool discovery and test workflows |
| QOS | Scoped service dependencies, transactional operations and resource ownership |
| Printer dashboard | Device connections, external service failures and diagnostics |
| Embedded systems | Statically bounded device handlers and resource access |

Representative conformance tests should include:

- Missing coeffect rejected at compile time.
- Invalid provider prevents body execution.
- Nested provider shadows an outer provider predictably.
- Effectful callback rejected by a pure higher-order function.
- Handler return resumes the original operation once.
- Handler exit skips the remaining handled computation.
- Forwarding selects the appropriate outer handler.
- Resources acquired before a failed operation are released.
- A recovered conflict does not unnecessarily abort a transaction.
- A failed later stage preserves earlier committed artifacts.
- Native FP-RISC and Sol produce equivalent observable results.

## 28. Open design questions

The following should be settled through small prototypes before committing to a stable syntax and ABI:

1. Whether effect contracts should appear exclusively as trailing signature annotations or also within nested function types.
2. How much automatic purity analysis is practical for legacy code.
3. Whether managed providers require a distinct type from ordinary values.
4. How scoped capabilities interact with the existing linearity system.
5. Whether coeffectful closures retain requirements or may explicitly capture immutable contextual values.
6. Whether partial handler definitions are supported initially.
7. How handler exit is lowered without introducing general continuation capture.
8. How cleanup failures are represented alongside an original failure.
9. Whether commit stages require dedicated syntax or can be implemented through library abstractions.
10. Which primitive OS operations should be migrated first.
11. How actor creation and scheduling interact with inherited handler and provider environments.
12. Whether the restricted effect polymorphism model is sufficient for real higher-order library use.

## 29. References within the FP-RISC ecosystem

Relevant existing design and implementation material includes:

- `docs/2026-11-19-V1-CORE-SPEC.md`
- `docs/2026-11-26-V1-SEMANTICS.md`
- `docs/2026-11-26-SOL-SCRIPTING-REVIEW.md`
- `docs/2026-11-26-RECURSION-BUDGETS.md`
- `sol/lib/project.sol`
- `sol/lib/proc.sol`
- HDL's `tools/synthesise.sol` and `project.sol`

These provide context for existing safety contracts, transactional escapes, operational scripting requirements and external toolchain integration.

## 30. Conclusion

Restricted effects and coeffects extend FP-RISC's ability to describe computations whose behaviour depends on the external world.

Coeffects establish what must be provided to a computation. Effects establish the operations and decisions that a computation may request.

The `with` mechanism provides a familiar, structured context-management model with statically tracked requirements.

The `handle` mechanism provides a typed, pattern-matching approach to interpreting operations and resolving recoverable situations, with automatic single-shot resumption.

Combined with explicit transaction stages and managed resources, these mechanisms could substantially improve Sol's suitability for operational scripting without requiring a general continuation system or a sophisticated effect calculus.

The guiding principle is that ordinary pure programming should remain simple, while interactions with external systems should become more explicit, inspectable and dependable.

The language should not pretend that the external world is deterministic or fully reversible. It should instead provide a precise vocabulary for describing its requirements, interactions, uncertainties and guarantees.

---

## 31. Amendments (3 December 2026)

Decided by the owner after the [implementation review](2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md);
the details are in the [Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md) §7.

1. **Handlers bind lexically.** A `perform` inside a closure is handled by
   the handlers in scope where the closure was made, not where it is called
   (review bug 6). An `exit` that would leave a lambda is refused unless the
   lambda is passed where an effectful traversal has an `$exit` twin, so a
   closure cannot exit into a handler that has returned.
2. **A panic is not unwinding.** A panic (a failed `require`, `error`, a
   trap) ends the actor. Handlers do not see it and `with managed` providers
   are not released by it (review bug 11); resources an actor owns are the
   runtime's to reclaim when it ends.
3. **Raw I/O is the built-in effect `IO`.** A declared contract that
   reaches an impure primitive must list `IO`. `main`, `>` statements and
   functions without a contract provide it implicitly. `IO` has no
   operations and is not lowered.
4. **`| trusted pure`.** A function in a trust-listed module may assert
   purity it cannot show (it runs on actors or raw memory); the assertion is
   believed and refused elsewhere. `parMap` and `parMapReduce` use it and
   require `(a -> b | pure)` callbacks.
5. **Inferred contracts, transparent traversals, handling functions**
   (later the same day; [scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md)
   §8). A function without a contract has one inferred, and library names
   must declare theirs. A higher-order function whose parameter is not
   `| pure` accepts an effectful callback, and the callback's requirements
   count where it is written. A function whose callback parameter names an
   effect it does not list handles that effect for the callback.
