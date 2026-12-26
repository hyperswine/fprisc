# QOS Codegen & Optimization Audit

**Date:** 2026-12-26  
**Updated 2026-12-27.** Sections 1–4 describe the pre-P1 compiler. Code excerpts and line numbers refer to that baseline. Section 5 records the opt-in implementation and measurements.

## Summary

Separate the system switch, policy profile and hart ABI. Native RV32 uses `Rv32` and `HartTp`, native RV64 uses `HostedBase` and `HartTp`, and portable applications use `QosApp` with target-specific hart access. Both QOS systems leave `oBase` false. Changing it globally would import unrelated hosted assumptions.

QOS `tools/build-native.sol` selects `--system=qos-native --target=rv32` for the RV32 kernel. `tools/build-process-app.sol` can use plain `--target=rv32`, which does not opt in. The desktop SDK (`tools/qos/riscv.fpr`) selects native explicitly. Check each unit's actual command before attributing a result to a pass.

## 1. `oBase` Gates (Affect Both `qos-portable` and `qos-native`)

In `compiler/Compiler/CommandLine.hs`, `oBase` is only `True` for `--system=posix`. Every QOS target leaves `oBase = False`, which triggers the following silent fallbacks:

### 1.1 Checked Base Selection Bypassed
- **Location:** `compiler/Compile.hs:351-355`
- **Code:**
  ```haskell
  specializeSelection catalog
    | usesRawAbi opts = NativeCore.compileSelectionArc (not (oRaw opts)) (if Options.cgTypeSpec codegen then Just pinnedTypeSpec else Nothing)
    | not (Options.cgTypeSpec codegen) = NativeCore.compileSelection
    | oBase opts && not (oSol opts) = NativeCore.compileSelectionBase catalog (remarkMode/=Remark.Off) pinnedTypeSpec
    | otherwise = NativeCore.compileSelection
  ```
- **Effect:** Both `qos-portable` and `qos-native` fall through to plain `NativeCore.compileSelection`, skipping `Carrier.specializeCarriers` and `BaseTransport.specializeTransport` in this selection path. Other specialization and inlining can still run. The carrier catalogue requires 64-bit words.
- **Runtime dependency:** None (compiler-only gate).

### 1.2 Variant Result Metadata Filtered
- **Location:** `compiler/Compiler/Compile/Emit.hs:293`
- **Code:**
  ```haskell
  resultProducts placed =
    (if Options.cgTypeSpec codegen && oBase opts then id else withoutVariantResults)
      (Regions.resultProductParameters placed)
  ```
- **Effect:** `withoutVariantResults` filters region metadata. The separate typed transform in `Compiler/Compile/Link.hs` uses the product width selected in `Emit.hs`. A native RV64 `maybeFloat` probe already emitted a two-register variant worker. Native RV32, qrv64, qa64 and qx64 did not emit it in the baseline probe.
- **Boundary:** Keep public and escaping results boxed. Private callers and workers must agree on width and tags.

### 1.3 Unboxed `I64` & Bounded Refined `Int` Constructor Fields Disabled
- **Location:** `compiler/Compile.hs:310`
- **Code:**
  ```haskell
  rawIntegers = oBase opts && not (oBuiltin opts || oLib opts || oPlugin opts || oQosApp opts || oSol opts || usesRawAbi opts)
           && Backend.tgtW (oTarget opts) == 8
  ```
- **Effect:** `I64` and bounded refined `Int` constructor fields remain boxed instead of storing raw words via `fpr_layout_raw` masks.
- **Runtime dependency:** Intentional for `QosApp` per the inline comment (*"plane memory answers no mask"*), so enabling it for `qos-portable` requires the QOS plane runtime to publish/read `fpr_layout_raw`. Native RV64 also needs runtime mask support verified. RV32 independently fails the word-width gate.

---

## 2. `QosApp` / `HostedBase`-Only Gates (`qos-portable`: `qa64`, `qx64`, `qrv64`)

`Compiler/Compile/Target.hs:114` sets `polProfile = QosApp` whenever `oQosApp opts` is `True` (`--system=qos-portable`, `qa64`, `qa64single`, `qa64mac`, `qx64`, `qrv64`). `--system=qos-native` gets `HostedBase` on RV64 and `Rv32` on RV32. The following checks vary by backend.

### 2.1 No Inline Bump Allocation
- **Locations:**
  - `compiler/Codegen/Policy.hs:100`: `bumpAllocates p = polBumpAlloc p && polProfile p == HostedBase`
  - `compiler/Codegen/Target/A64.hs:867`, `compiler/Codegen/Target/A64/Render.hs:513` (`a64InlinePends`)
  - `compiler/Codegen/Target/X64.hs:914` (also checks `cfgHart cfg /= HartBorrow`)
  - `compiler/Codegen/Target/RV.hs:726` (also checks ``cfgHart cfg `elem` [HartTls, HartTlsIe]``, excluding `HartQos`)
- **Effect:** Surviving ordinary constructor allocations use runtime calls. Nullary values, eliminated constructions and reuse need separate accounting.

- **Note on `qa64` / `qa64mac`:** `Compiler/Compile/Target.hs:142` already assigns `HartX28` to `qa64` and `qa64mac` (only `qa64single` uses `HartGlobal`), yet `bumpAllocates` and `a64InlinePends` are still disabled by the `HostedBase` check.
- **Runtime dependency:** Yes — QOS plane hart state must expose the bump-slab cursor and limit at the expected offsets.

### 2.2 No Float Register Pool (`floatPool`) on A64 and X64
- **Locations:**
  - `compiler/Codegen/Target/A64.hs:759`
  - `compiler/Codegen/Target/X64.hs:822`
- **Code:**
  ```haskell
  let pooled = if polProfile (cfgPolicy cfg) == QosApp || not (tuneFpPool (cfgTune cfg)) then sel0 else floatPool sel0
  ```
- **Effect:** Disabling the pool can shuttle intermediate floats through GPR word-bit moves (`O.WordBits`) instead of keeping them live in `d*` / `xmm*` registers.
- **Runtime dependency:** Partially. On hosted A64, `a64HostedInterfaceRev = 16` preserves callee-saved `d8..d15` across context switches, whereas `qa64` targets `a64InterfaceRev`. Preserving `d8..d15` requires a QOS host context-switch ABI bump; however, caller-saved float pooling between calls is compiler-only.

### 2.3 No Multi-Register Product Returns (`carrierCatalog`, `typedProductWidth`, `erasedPairs`)
- **Locations:**
  - `compiler/Compile.hs:348`: `carrierCatalog` forced to `Nothing` when `oQosApp opts`.
  - `compiler/Compiler/Compile/Emit.hs:341`: `typedProductWidth` requires `polProfile irPolicy == HostedBase` (otherwise `0`).
  - `compiler/Compiler/Compile/Emit.hs:369`: `erasedPairs` requires `polProfile irPolicy == HostedBase` (otherwise `False`, which also changes `typedReuse`'s `scalarized` predicate).
  - `compiler/Codegen.hs:459`: `productBackendWidth` returns `8` for `DirectA64`, `DirectX64`, `DirectRV W64`, and **`0` for `DirectQX64`**.
- **Effect:** Disabling private twins can leave boxed results. Inlining, local projections and reuse can still remove allocations.
- **Runtime dependency:** None — product-return twins are internal to the app's own units and do not cross the QOS host ABI boundary.

### 2.4 No Fused Actor Constructor Sends (`Sys.sendCon1..4`)
- **Locations:**
  - `compiler/Codegen.hs:244`
  - `compiler/Codegen/Expression.hs:523, 545`
- **Effect:** Gated on `polProfile == HostedBase`. Portable and native RV32 callers miss this fusion. Check runtime exports before extending it.
- **Runtime dependency:** Yes — QOS host HAL must export `fpr_g_Sys_sendCon1..4`.

### 2.5 No Persistent Loop Regions
- **Locations:**
  - `compiler/Compile.hs:377`
  - `compiler/Compiler/Compile/Emit.hs:353`
- **Effect:** Standard receive-loop regions are enabled on QOS apps, but `cgPersistentLoop` is forced to `Nothing` when `oQosApp opts`.
- **Runtime dependency:** Verify whether the QOS host region runtime already implements the persistent-loop hooks; if so, this is compiler-only.

---

## 3. Backend-Specific Regressions (`qx64` and `qrv64`)

### 3.1 `qx64` (`DirectQX64`) Disables C9 Frame / RA Optimizations
- **Location:** `compiler/Codegen.hs:255, 266`
- **Effect:** `DirectQX64` uses `HartBorrow` and `cfgFrames = False`. It receives `nmTune` directly. The hosted `x64Tune` overrides cannot explain this path. Inspect selected frames and generated saves at the call sites.
- **Boundary:** Verify borrowed-hart layout, stack growth and saved registers against the QOS runtime before changing frame selection.

### 3.2 `qx64` Disables Register-Preserving Runtime Calls (`keepingEnabled`)
- **Location:** `compiler/Codegen/Target/X64.hs:148`
- **Code:**
  ```haskell
  keepingEnabled cfg = polProfile (cfgPolicy cfg) /= QosApp && tuneFpPool (cfgTune cfg)
  ```
- **Effect:** Disables `emitKeepingCall` for `$vec.get`, `$vec.set`, `Vector.Lin.set`, and exact-int slow paths, losing the preservation guarantee at those calls.
- **Runtime dependency:** Verify whether QOS x64 runtime shims preserve the same register set as hosted x64.

### 3.3 `qx64` Defaults to Every-Entry Stack Checks
- **Location:** `compiler/Compiler/Compile/Target.hs:119`
- **Code:**
  ```haskell
  else if Options.nativeShallowDefault native && x64 && not qapp && tgtName (oTarget opts) /= "rv32" then StackCheckShallow
  else StackCheckEveryEntry
  ```
- **Effect:** The default policy requests every-entry checks. Overrides and actual frame emission determine which checks survive.
- **Runtime dependency:** None (as long as QOS x64 stack guard/headroom matches hosted x64).

### 3.4 `qrv64` Hart Access
- **Location:** `compiler/Codegen/Target/RV.hs:464`
- **Code:**
  ```haskell
  HartQos -> ["lla t3, fpr_g_tlsoff", ld ++ " t3, 0(t3)", "add t3, t3, tp", ld ++ " t3, 0(t3)"]
  ```
- **Effect:** The four assembly lines expand to five instructions in the unrelaxed object because `lla` expands to two. Final linked cost can differ. Native uses `tp` directly.
- **Runtime dependency:** Yes (QOS RV64 host ABI / reserved hart register).

---

## 4. What *Is* Enabled for QOS (Baseline)

List fusion, field workers, inlining, string/vector views and ordinary receive regions have individual eligibility tests. Native RV32 lacks the hosted typed reuse, TRMC, 64-bit compact cells and LoopCalls summaries. Loop motion normally requires `FPR_TYPED_IR_LOOP_MOTION=1`. A policy flag alone cannot establish a dynamic hit count.

## 5. QOS Native P1 implementation

Set `FPR_QOS_NATIVE_OPT=1` on explicit native builds. Defaults remain unchanged. Cache keys include the experiment and motion switch. Portable, raw, builtin, library, plugin and plain bare-metal units stay outside the experiment.

| Area | Implementation and safety boundary | Disable |
|---|---|---|
| Checked transport | `Compile.hs` selects checked Base transport. `BaseTransport.hs` looks through an outer source note on a matched RHS while retaining the typed callee. Existing W64 carrier eligibility stays in force. | `FPR_NO_TYPE_SPEC=1` |
| Private returns | `Emit.hs` retains variant metadata and admits checked two-word RV32 product and variant workers using a0/a1. Public entry points keep the tagged ABI. | `FPR_NO_PAIR_RETURNS=1` disables twins |
| Inline allocation | RV32 only for native. `RV.hs` uses tp, word-sized bucket and counter access, full padding, a backlink at −8 and a register-saving refill. `runtime/fpr.h` asserts hart, slab and pool offsets. Recheck these assertions with the linked runtime. | `FPR_NO_BUMP_ALLOC=1` |
| Loop motion | `Target.hs` enables the existing typed IR pass with its existing legality tests. | `FPR_NO_QOS_LOOP_MOTION=1` unless global motion was explicitly forced |

Portable frames, preserving calls, float registers, allocator contracts, raw masks, send fusion and persistent regions remain separate work. No portable ABI revision is implied.

### Validation and decision

Run `./fpr sol tests/sol-checks/qos-native-opt.sol` with the rebuilt compiler for checked forwarding, private variant, refill, individual controls and plain RV32 isolation. The 16 targeted Cabal suites cover options, regions, native data/stack, typed IR, products, variants, local products, core, traps, units, callbacks, loop optimization/form, inlining and optimization regressions.

Spectre MPU replay used a matched backport to QOS's local FP-RISC pin `d6419f04`. Native image lifetime and width refusal passed. The 19-frame desktop matched all frame signatures with app-side inline allocation disabled. Full inline Main was 1,131,884 bytes against a 1,015,808-byte limit. Asymmetric dual-issue desktop IPC fell from 1.0740 to 1.0535 and cycles rose 1.87%. Keep this opt-in pending a code-size budget and layout sensitivity tests. See the HDL pipeline proposal's QOS Native P1 section and `tools/spectre-mpu/issue/rv32-qos-native.txt` for the matched test configuration. These are simulated results for a modified test fixture.
