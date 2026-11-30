# Proposal: FP-RISC HDL Bundle

**Bundle:** `hdl`  
**Status:** Proposed  
**Dependencies:** FP-RISC Builtin libraries; Base/Sol for tooling  
**Distribution:** Source-only bundle

> The APIs, signatures, code examples, Sol commands and bundle conventions in this proposal are illustrative and unverified against the current FP-RISC toolchain.

## 1. Overview

`hdl` is an embedded domain-specific language for describing, composing, simulating and generating digital circuits in FP-RISC.

Rather than introducing a separate hardware description language or extending the FP-RISC compiler, HDL represents circuits as ordinary, composable FP-RISC values.

A circuit can be constructed using functions, records, algebraic data types, lists, higher-order functions and explicit interfaces. The resulting representation can be inspected, transformed, validated, simulated and exported to Verilog or a netlist.

The bundle also serves as a reference implementation of how independent FP-RISC libraries can be structured, documented, tested, versioned and distributed.

## 2. Design principles

- **Library-first:** No modifications to the FP-RISC compiler or runtime are initially required.
- **Source-only:** The bundle consists of FP-RISC source, Sol scripts, documentation and tests.
- **Explicit semantics:** Widths, clock domains, state, arithmetic behaviour and conversions have well-defined meanings.
- **Composition:** Circuits are values that can be constructed and combined through ordinary functions.
- **Immutability:** Circuit descriptions are immutable. Transformations produce new descriptions.
- **No typeclasses:** Polymorphism, records, signatures and explicit functions provide abstraction.
- **Predictable hardware:** Users should be able to reason about the physical structures their programs describe.
- **Mechanism separation:** Technology mapping, placement, routing and bitstream generation remain the responsibility of external tools.
- **Single representation:** Simulation, validation and generation operate on the same canonical circuit IR.

## 3. Programming model

An HDL program executes at elaboration time to construct a finite representation of a digital circuit.

There are two distinct execution regimes:

| Regime | Meaning |
|---|---|
| Elaboration | FP-RISC executes functions to construct hardware |
| Hardware execution | The generated circuit processes signals and advances its state |

Ordinary FP-RISC values exist during elaboration. Signals describe values that exist within the resulting hardware.

For example:

```haskell
H = use "hdl".

width = 8.
input = H.inputBits "data" width.
```

Here, `width` is an ordinary FP-RISC integer. `input` represents eight physical signal lines.

An ordinary FP-RISC conditional selects which hardware is constructed. An HDL multiplexer selects between values during hardware execution.

```haskell
# Elaboration-time selection
circuit = if fast then fastAdder a b
                  else smallAdder a b.

# Hardware-time selection
output = H.mux select a b.
```

This distinction should remain explicit.

## 4. Core abstractions

### 4.1 Signals

```haskell
Signal a
```

A `Signal a` represents a hardware value with an associated finite physical representation.

A signal is not an actual sampled value, mutable variable, actor, asynchronous computation or infinite stream.

Internally, it identifies an expression or node in a circuit.

The type parameter describes the logical interpretation of the signal, while associated layout information determines its physical width and encoding.

Initially supported representations:

| Signal type | Physical representation |
|---|---|
| `Signal Bool` | Single bit |
| `Signal I32` | 32 bits |
| `Signal I64` | 64 bits |
| `Signal Bits` | Explicitly sized bit vector |

Signal construction must preserve the relationship between logical type and physical representation.

### 4.2 Bits

Arbitrary-width bit vectors are required for practical digital design.

```haskell
Bits = Type (Bits Int Int).
```

Conceptually, a bit-vector value contains its width and bit pattern.

Example:

```haskell
opcode = H.inputBits "opcode" 7.
funct3 = H.slice 14 12 instruction.
funct7 = H.slice 31 25 instruction.
address = H.concat upper lower.
```

Widths are determined and validated at elaboration time.

Implicit widening, narrowing and signedness conversions are prohibited. Operations that change representation must do so explicitly.

The first version does not require type-level integers or dependent types.

### 4.3 Combinational operations

The initial primitive operation set should include:

- Boolean AND, OR, XOR and NOT.
- Bitwise operations.
- Addition, subtraction and multiplication.
- Signed and unsigned comparisons.
- Shifts.
- Multiplexers.
- Concatenation.
- Bit selection and slicing.
- Explicit extension and truncation.
- Constants.

Representative signatures:

```haskell
andGate : Signal Bool
       -> Signal Bool
       -> Signal Bool.

mux : Signal Bool
   -> Signal a
   -> Signal a
   -> Signal a.

add32 : Signal I32
     -> Signal I32
     -> Signal I32.
```

FP-RISC's named infix functions provide convenient syntax without introducing operator overloading.

```haskell
result = a `H.add32` b.
valid = ready `H.andGate` enabled.
```

### 4.4 Components

A combinational component can be represented as an ordinary function from signals to signals.

```haskell
fullAdder a b carry =
    p = a `H.xorGate` b;
    s = p `H.xorGate` carry;
    c = (a `H.andGate` b)
        `H.orGate`
        (p `H.andGate` carry);
    {sum = s, carry = c}.
```

Records provide named inputs and outputs without requiring a separate interface-description language.

```haskell
alu inputs =
    {
        result = compute inputs,
        zero = isZero inputs,
        carry = carryOut inputs
    }.
```

Row polymorphism allows functions to operate on compatible subsets of larger interfaces.

Reusable components may also carry metadata for module hierarchy, naming and debugging.

## 5. Sequential logic

### 5.1 Registers

Registers represent explicit state boundaries in the circuit.

A register definition describes:

- Clock domain.
- Reset behaviour.
- Reset value.
- Data input.
- Optional enable.
- Current output.

Registers are the primary mechanism for introducing discrete time and feedback into a circuit.

All registers in a clock domain update simultaneously on the specified clock edge.

### 5.2 State-transition systems

A Mealy-style abstraction provides a convenient model for sequential circuits.

Conceptual signature:

```haskell
mealy : Clock
     -> Reset
     -> a
     -> (Signal a -> Signal b
                  -> (Signal a, Signal c))
     -> Signal b
     -> Signal c.
```

The transition function describes the relationship between current state, input, next state and output.

Example:

```haskell
counter clock reset enable =
    H.mealy clock reset 0
        (fn state en ->
            next = H.mux en
                (H.add32 state (H.const32 1))
                state;
            (next, state))
        enable.
```

The resulting circuit contains combinational next-state logic and registers holding the current state.

This model is similar to existing functional state-transition and MVU patterns, but the transition is implemented as physical logic.

It can be used to describe:

- Counters.
- Finite state machines.
- UART controllers.
- PWM generators.
- Bus controllers.
- Processor datapaths and control units.

Feedback is introduced through explicit state elements rather than lazy recursive signal definitions.

### 5.3 State representation

The first implementation may restrict state to primitive signals and explicitly encoded bit vectors.

A subsequent implementation should support records and ADTs through explicit layout descriptions.

For example, an FSM may use:

```haskell
Mode = Type (Idle | Reading | Writing | Done).
```

With an associated encoding determining how each constructor maps to physical bits.

The encoding should be explicit or derived through a well-defined mechanism, rather than relying on the native runtime representation of FP-RISC values.

## 6. Circuit generation through ordinary FP-RISC

One major advantage of an embedded HDL is the ability to use existing language features to generate hardware.

### 6.1 Collections

A list of signals describes a collection of circuit connections.

```haskell
allHigh inputs =
    List.fold H.andGate
        (H.constBool True)
        inputs.
```

The list itself need not exist in the generated hardware.

A fold constructs a finite chain of operations during elaboration.

### 6.2 Structural alternatives

The library should allow users to choose circuit topology explicitly.

```haskell
H.serialReduce op inputs.
H.treeReduce op inputs.
H.pipelineReduce clock op inputs.
```

These operations may implement the same logical computation with different physical characteristics.

| Structure | Typical property |
|---|---|
| Serial chain | Simple, potentially long critical path |
| Balanced tree | Reduced combinational depth |
| Pipeline | Additional registers and latency |
| Parallel replication | Increased throughput and resource usage |
| Sequential reuse | Reduced resource usage over multiple cycles |

Hardware generation should not automatically obscure these architectural choices.

### 6.3 Explicit interfaces

FP-RISC signatures can abstract over different hardware implementations.

```haskell
Arithmetic = Sig {
    zero : t,
    add : t -> t -> t,
    sub : t -> t -> t,
    mul : t -> t -> t
}.
```

Possible implementations include:

- Native software arithmetic.
- Fixed-width combinational arithmetic.
- Saturating arithmetic.
- Fixed-point DSP arithmetic.
- Specialised resource-efficient circuits.

This allows generic algorithms to be reused across software and hardware where their semantics are compatible.

No implicit typeclass resolution is required.

## 7. Circuit intermediate representation

The canonical IR describes a finite graph of hardware nodes and connections.

Illustrative definitions:

```haskell
NodeId = Type Int.

Operation = Type (
    And
  | Or
  | Xor
  | Not
  | Add
  | Sub
  | Multiply
  | Equal
  | Mux
  | Slice Int Int
  | Concat
).

Node = Type (
    Port String Int
  | Literal Int Int
  | Combinational Operation (List NodeId) Int
  | Register RegisterSpec
).

Circuit = {
    nodes : List Node,
    outputs : List OutputPort
}.
```

The complete representation should include:

- Explicit node identity.
- Port direction, names and widths.
- Signal layout.
- Operation and operand information.
- Register and memory specifications.
- Clock-domain information.
- Optional component hierarchy.
- Optional debug names and source metadata.

The public signal abstraction may use expression trees or graph-building functions internally, but elaboration produces a canonical graph.

Identical combinational expressions may be shared. Independent stateful instances must preserve their separate identities unless explicitly shared.

## 8. Elaboration and validation

Elaboration translates component descriptions into a finite circuit graph.

Validation must occur before simulation or export.

Required checks:

- Every referenced node exists.
- Port names and node identities are valid.
- Connected signal widths are compatible.
- Constants fit their declared representation.
- Slices and indexes are within bounds.
- Operations receive valid operand types and widths.
- Combinational cycles do not exist.
- Registers have valid clock and reset specifications.
- Outputs are fully defined.
- Clock-domain crossings are rejected unless explicitly supported.

Validation failures should return structured errors rather than generate invalid HDL.

```haskell
validate : Circuit -> Result Circuit (List Diagnostic).
```

Where possible, diagnostics should identify the component, signal or expression responsible for the failure.

FP-RISC preconditions and measures can help constrain circuit generators, but they are not a substitute for circuit-level validation.

## 9. Simulation

The bundle should include a deterministic cycle-based simulator operating directly on the circuit IR.

Conceptual interface:

```haskell
initialise : Circuit -> SimState.

step : Circuit
    -> Inputs
    -> SimState
    -> (SimState, Outputs).
```

Each simulation step:

1. Applies external input values.
2. Evaluates the required combinational logic.
3. Determines next-state values.
4. Updates registers simultaneously.
5. Evaluates and reports the resulting outputs.

Pre-edge and post-edge observation semantics should be defined explicitly.

The initial simulator should support a single synchronous clock domain and deterministic two-valued logic.

Additional capabilities may include:

- Signal traces.
- Named probes.
- Assertions.
- VCD waveform export.
- Multi-cycle test sequences.
- Comparison against software reference implementations.
- Interactive stepping.
- Explicit modelling of unknown values and multiple clock domains.

Simulation is intended primarily for functional correctness, not transistor-level timing or electrical behaviour.

## 10. Optimisation and analysis

Because a circuit is a structured value, optimisation can be implemented as ordinary transformations.

```haskell
optimise : Circuit -> Circuit.
```

Possible passes include:

- Constant folding.
- Common subexpression elimination.
- Unused logic elimination.
- Redundant multiplexer removal.
- Redundant slice and concatenation simplification.
- Combinational reduction balancing.
- Width analysis.

Optimisation must preserve observable circuit semantics.

Transformations that change latency, clock behaviour or externally visible timing should be explicit.

The representation also enables analysis of:

- Register count.
- Combinational operation count.
- Logical depth.
- Fan-out.
- Estimated resource consumption.
- Estimated critical paths.

Actual physical timing and resource utilisation remain dependent on the FPGA or ASIC target and synthesis results.

## 11. Export backends

### 11.1 Verilog

Verilog is the primary output format for the initial bundle.

```haskell
emitVerilog : Circuit -> Result String (List Diagnostic).
```

Generated Verilog should be:

- Synthesizable.
- Deterministic.
- Human-readable.
- Explicit about widths and signedness.
- Free from unintended latches.
- Compatible with conventional FPGA synthesis tools.

Example output:

```verilog
module full_adder (
    input wire a,
    input wire b,
    input wire cin,
    output wire sum,
    output wire cout
);

    wire p = a ^ b;

    assign sum = p ^ cin;
    assign cout = (a & b) | (p & cin);

endmodule
```

### 11.2 Netlist

A target-independent RTL netlist may also be exported.

The initial format could be JSON containing nodes, connections, ports, widths and component metadata.

This enables other FP-RISC programs to inspect, visualise or transform circuits without parsing generated Verilog.

Technology-specific gate-level netlists may be produced by external synthesis tools.

### 11.3 Additional formats

Possible future backends:

- SystemVerilog.
- RTLIL.
- Graphviz.
- Schematic representations.
- Formal verification models.

The canonical circuit IR remains independent of any individual export format.

## 12. Bundle structure

The bundle should be hosted and versioned independently of FP-RISC itself.

```text
hdl/
    README.md
    LICENSE
    hdl.fpr

    src/
        signal.fpr
        bits.fpr
        layout.fpr
        ir.fpr
        elaborate.fpr
        validate.fpr
        optimise.fpr
        verilog.fpr
        netlist.fpr
        sim.fpr
        diagnostic.fpr

    components/
        gates.fpr
        arithmetic.fpr
        registers.fpr
        counter.fpr
        shiftreg.fpr
        memory.fpr
        fsm.fpr
        uart.fpr
        pwm.fpr

    tools/
        build.sol
        simulate.sol
        test.sol
        synthesise.sol
        flash.sol

    examples/
        fulladder.fpr
        rippleadder.fpr
        counter.fpr
        trafficlight.fpr
        uart.fpr
        pwm.fpr
        alu.fpr

    tests/
        bits.fpr
        gates.fpr
        validate.fpr
        simulation.fpr
        verilog.fpr
        equivalence.fpr

    docs/
        design.md
        semantics.md
        api.md
        tutorial.md
```

`hdl.fpr` represents the intended public entry point.

The exact export mechanism and bundle identity metadata should follow the FP-RISC bundle conventions once those are established.

Implementation details should remain separate from the documented public interface.

## 13. Distribution and dependency model

The HDL bundle should be source-only.

It should not require:

- Precompiled FP-RISC libraries.
- Bundled native binaries.
- An HDL-specific compiler.
- Dynamically loaded native extensions.
- A separate package runtime.

The minimal bundle should depend only on the required FP-RISC library tier.

Pure circuit construction, validation, transformation and simulation should target Builtin where practical.

File operations, external processes and toolchain orchestration belong in Base or Sol.

A consumer should be able to acquire a specific immutable version of the bundle and use its source directly.

FP-RISC's existing hash-qualified imports provide a potential foundation for reproducible library references.

Bundle acquisition, dependency resolution and version selection should remain responsibilities of the general FP-RISC tooling, not HDL itself.

## 14. Sol integration

Sol scripts provide the operational workflow around the pure library.

Example commands, subject to the eventual bundle command conventions:

```bash
sol tools/build.sol examples/counter.fpr
sol tools/simulate.sol examples/counter.fpr
sol tools/test.sol
sol tools/synthesise.sol examples/counter.fpr
sol tools/flash.sol examples/counter.fpr
```

A typical FPGA workflow:

```text
FP-RISC source
    -> Elaboration
    -> Circuit validation
    -> Verilog
    -> Synthesis
    -> Placement and routing
    -> Bitstream generation
    -> FPGA programming
```

The scripts may integrate external tools such as Yosys, nextpnr, Icarus Verilog, Verilator and openFPGALoader.

These are optional toolchain dependencies, not dependencies of the HDL core library.

The Tang Nano 20K is a suitable initial physical validation target.

## 15. Testing strategy

The bundle should provide tests at several levels.

| Test category | Purpose |
|---|---|
| Primitive tests | Verify individual operations and widths |
| Elaboration tests | Verify graph construction and identity |
| Validation tests | Confirm invalid circuits are rejected |
| Simulation tests | Verify expected cycle-by-cycle behaviour |
| Export tests | Verify deterministic Verilog generation |
| Equivalence tests | Compare native simulation with Verilog simulation |
| FPGA tests | Confirm selected designs work on physical hardware |

For small combinational circuits, exhaustive testing should be preferred.

For larger circuits, deterministic generated test vectors and reference models can be used.

The principal correctness criterion is that the same circuit description produces consistent observable behaviour in the FP-RISC simulator and the generated Verilog.

## 16. Development milestones

### Milestone 1 — Combinational foundation

- Signal representation.
- Arbitrary-width bits.
- Circuit graph IR.
- Boolean and arithmetic primitives.
- Width validation.
- Verilog generation.
- Combinational simulation.

Demonstration: full adder and parameterised ripple-carry adder.

### Milestone 2 — Sequential foundation

- Registers.
- Clock and reset semantics.
- Explicit feedback.
- Mealy state-transition abstraction.
- Cycle-based simulation.
- Waveform export.

Demonstration: counter, shift register and traffic-light controller.

### Milestone 3 — Reusable components

- Arithmetic components.
- Multiplexers and decoders.
- Explicit layouts.
- Finite state machines.
- Hierarchical components.
- Memory primitives.

Demonstration: ALU, PWM generator and UART.

### Milestone 4 — Bundle and toolchain integration

- Reproducible source distribution.
- Stable public API.
- Sol build and test scripts.
- External synthesis integration.
- Physical FPGA validation.
- Documentation and examples.

Demonstration: import the HDL bundle into a separate FP-RISC project and deploy a generated circuit to the Tang Nano 20K.

### Milestone 5 — Advanced applications

- Processor datapaths.
- Register files and memory controllers.
- Pipelining.
- Resource and timing analysis.
- Multiple clock domains.
- Custom RISC-V core experiments.

These capabilities are extensions rather than requirements for the first stable release.

## 17. Initial release guarantees

HDL 1.0 should guarantee:

1. Circuit elaboration is finite for terminating, valid generators within available host resources.
2. Signal widths and arithmetic semantics are defined.
3. Invalid circuit connections are rejected before export.
4. Sequential state and reset semantics are documented and deterministic.
5. Exported Verilog preserves the supported circuit semantics.
6. Identical circuit descriptions and configuration produce deterministic output.
7. The public API and netlist format are explicitly versioned.
8. The bundle remains source-only and does not require compiler modifications.

## 18. Non-goals

The initial release does not attempt to implement:

- A general FP-RISC-to-hardware compiler.
- Automatic synthesis of arbitrary FP-RISC functions.
- Typeclasses or complex type-level arithmetic.
- Automatic hardware scheduling of arbitrary computations.
- FPGA placement and routing.
- Analog or transistor-level simulation.
- Cycle-accurate physical timing prediction.
- Arbitrary dynamic allocation in hardware.
- Automatic synthesis of actors, networking or OS services.

These features are unnecessary for establishing a useful digital design library.

## 19. Open design questions

The following questions should be investigated through small prototypes before freezing the API:

1. Whether the existing type system can enforce phantom signal types and restrict unsafe signal construction.
2. Whether circuit construction should primarily use expression trees, explicit graph builders or a combination of both.
3. How distinct register and component identities are represented without introducing accidental sharing.
4. How records and ADTs should be explicitly encoded as finite hardware layouts.
5. How module hierarchy and source-level debug information are preserved.
6. How the bundle's immutable identity, public entry point and dependency references fit the general FP-RISC bundle mechanism.
7. How much structural optimisation should occur within HDL rather than the external synthesis toolchain.

## 20. Conclusion

HDL treats digital circuits as a domain of ordinary FP-RISC values.

It establishes a small collection of hardware-specific primitives and uses existing language features to compose them into more complex structures.

The primary deliverable is not a new compiler, but a reusable source bundle containing a coherent circuit representation, composition model, simulator, validation system and export backends.

Its success should be measured by how easily a user can describe, inspect, test and deploy a digital circuit using the same language and development practices they already use for other FP-RISC programs.

It should also demonstrate that substantial domain-specific capabilities can be developed independently of the FP-RISC core and distributed as simple source bundles.
