# Shared contracts for compiler primitives

Intent document for fprisc at `7d50ea6f`, 25 December 2026. The changes below are proposed.

## Problem

To audit `Vector.Lin.map`, a reader follows its type in [Infer.Builtins](../compiler/Infer/Builtins.hs), ownership modes in [Ownership.Primitives](../compiler/Ownership/Primitives.hs), callback positions in [Effects](../compiler/Effects.hs) and builder identity in [VectorLayout](../compiler/Compiler/VectorLayout.hs). The [code generator](../compiler/Codegen.hs) also has specialized lowering cases. These decisions are related, but changing one does not force review of the others.

## Direction

Start with linear vector builders. Give each primitive a stable identity and one discoverable declaration of its public name, type scheme, argument modes, callback positions and lowering family. Represent intentional exceptions explicitly. For example, the callback to map occupies argument zero and the result element type may differ from the input type. A same-element operation has a distinct contract.

Project the existing lookup tables from those declarations. Keep inference, effect propagation, ownership checking and machine-specific lowering in their current passes. Place shared data below the passes in the import graph. Editor metadata can consume a public projection after the compiler agrees on the contract.

## First proof

Compare old and new tables for the migrated family. Reject duplicate names, out-of-range callback positions, argument-mode arity errors and missing required lowering entries. Review any differences in behavior separately. Run programs that consume a vector once, reuse a moved input, pass an effectful callback and return records with captured values. Compare diagnostics and generated behavior on the supported targets.

## Open decisions

Should aliases share an identity or have their own diagnostic names? Which internal lowering helpers have no public type? Decide how to expose editor metadata across compiler versions before replacing any generated catalog.
