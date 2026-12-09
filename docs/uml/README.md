# UML diagrams of the fprisc compiler

Four diagrams drawn from the Haskell source on `origin/main` at `d9925456` (9 December 2026).

## 1. Modules by stage

![Modules by stage](modules.svg)

Component diagram. Each package holds the .hs modules of one stage. A dashed arrow with an open head is a UML dependency: the package at the tail imports modules from the package at the head. Only the main dependencies are drawn; the CLI arrows name the subcommand that reaches each driver.

## 2. Compile pipeline

![Compile pipeline](pipeline.svg)

Activity-style pipeline, in the order the drivers call the stages (`Compile.hs` and `Compiler/Compile/Emit.hs` for native, `Sol/Main.hs` for Sol). Each box names the stage, the functions that do it, the module they live in (bottom line) and the data it hands on (top right). The front end is shared; after type inference the native backend builds typed Core and the Sol backend lowers to erased Core and bytecode. The dashed arrow marks the optional JIT tier, which compiles only recursion schemes.

## 3. Core data types

![Core data types](core-types.svg)

Class diagram. The stereotype «…» above each class name is the module that declares it. Fields are listed with their types where the source gives them; a class that joins two or three types with a slash lists the constructors of each. A diamond marks composition or a field of that type; a dashed open arrow marks a transformation from one representation to the next, labelled with the function that performs it. The erasure boundary is `Compiler/Native/Core.hs`, which publishes erased Core downstream.

## 4. Module system and hashing

![Module system and hashing](module-hashing.svg)

How a module gets its identity. A module's own use declarations are pin-normalized to the resolved dependency hashes before hashing, so the hash is a Merkle root over the dependency tree. The hash is the first 128 bits of BLAKE3 over the printed, position-free AST, as 32 hex digits. Inside the compiler it is untagged (`name@hash`); pins, `fpr commit` and `.fpr/versions.db` write it as `b3:` plus the digits, and a store blob is `.fpr/store/b3-HASH.fpr`. A pre-1.0 16-digit FNV-1a pin is refused with a pointer to `fpr repin`.

## Module roles

| Module | Role |
|---|---|
| `app/Main.hs` | The fpr binary; dispatches subcommands to the native, Sol and module-store drivers |
| `compiler/Compile.hs` | Native compile driver: parse, load, expand, effects, preconditions, inference, typed Core, safety, linearity |
| `compiler/Compiler/Compile/Emit.hs` | Native emission driver: builds unit artifacts, links them, places regions, emits each unit |
| `compiler/Compiler/Compile/Link.hs` | linkAndOptimize: the linked sequence of checked typed passes |
| `compiler/Modules.hs` | Content-addressed file modules: loadProgram, hashAST, qualify (name@hash) |
| `compiler/Blake3.hs` | BLAKE3 module hash, the b3: tag, pin forms, store blob names |
| `compiler/Commit.hs` | fpr commit, pin and versions: store blobs and .fpr/versions.db |
| `compiler/Repin.hs` | fpr repin: moves old 16-digit pins, blobs and versions to BLAKE3 |
| `compiler/Layers.hs` | The std layer gate on the resolved import graph |
| `compiler/Frontend/Parser.hs` | Surface grammar, with Frontend/Lexer.hs |
| `compiler/Frontend/Syntax.hs` | Surface AST: STop, SExpr, SPat, Ty |
| `compiler/Frontend/Desugar.hs` | Surface to erased Core and lambda lifting (compileTop, liftFix), used by Sol |
| `compiler/Frontend/Desugar/Typed.hs` | Inference-guided typed Core (prepareChecked, specializeCheckedSource) |
| `compiler/Infer.hs` | Hindley–Milner inference with row-polymorphic records (inferTopsChecked) |
| `compiler/Type/Syntax.hs` | Checked type vocabulary: Type, Row, Scheme |
| `compiler/Effects.hs` | Effects, coeffects and purity contracts: checking and lowering |
| `compiler/Precond.hs` | Preconditions and refined aliases (Refine) |
| `compiler/Safety.hs` | The safe/unsafe line: recursion and unsafe taint must be declared |
| `compiler/Struct.hs` | ML-style sigs and structures, expanded and specialized |
| `compiler/Frontend/Linearity.hs` | Linearity checking over surface syntax and ownership shapes |
| `compiler/Frontend/LinearForms.hs` | Use-site linearity: T 1 args names the linear form of T |
| `compiler/Core/Typed/Syntax.hs` | Typed Core: Expr, Node, Function, Binder |
| `compiler/Core/Typed/Pipeline.hs` | Typed passes on ClosedProgram: specialization, inlining, fusion, TRMC, reuse |
| `compiler/Core/Syntax.hs` | Erased Core and Prog |
| `compiler/Core/LoweringPlan.hs` | TE, the expression plans native lowering consumes |
| `compiler/Compiler/Native/Core.hs` | The native erasure boundary; builds NativeCore from a source selection |
| `compiler/Compiler/Native/Linked.hs` | Linked artifacts and the linked typed-pass entry points |
| `compiler/Compiler/Native/Regions.hs` | Receive-turn and loop region planning |
| `compiler/Compiler/Native/TypedLowering.hs` | Typed lowering of a unit into expression-plan builders |
| `compiler/Codegen.hs` | Native selection over a unit: nativeSelect, emitNative, emitNativeUnit |
| `compiler/Codegen/LowerTyped.hs` | Checked functions and regions to prepared expression plans |
| `compiler/Codegen/Expression.hs` | Expression plans to SSA control-flow graphs |
| `compiler/Codegen/IR.hs` | Typed SSA IR: Fn, Block, Instr, Op, Term |
| `compiler/Codegen/Simplify.hs` | SSA simplification passes, each verified |
| `compiler/Codegen/Selected.hs` | Selected-instruction stream: SFn, SInstr |
| `compiler/Codegen/Allocate.hs` | Linear-scan register allocation and frame layout |
| `compiler/Codegen/Target/RV.hs, A64.hs, X64.hs` | Per-ISA selection, allocation and assembly rendering |
| `sol-vm/Sol/Main.hs` | Sol script driver (compileScriptSession) |
| `sol-vm/Sol/Bytecode.hs` | Register bytecode: compileProg, Instr, Fn, BProg |
| `sol-vm/Sol/VM.hs` | The Sol register interpreter: execFn, runLoop |
| `sol-vm/Sol/HandJIT.hs` | Optional native JIT tier for recursion schemes |
| `sol-vm/Build.hs` | fpr build and fpr run: compile to assembly, then link with the runtime |
