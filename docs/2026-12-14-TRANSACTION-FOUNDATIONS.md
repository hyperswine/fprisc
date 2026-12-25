# Transaction foundations, 14 December 2026

Sol already checks mutation classes, handles compensable operations and
reports deferred work. All inspections now use the VM's numbered blocks.
In `./fpr sol --plan sol/examples/deferred_publish.sol` the two producers
are statements 1 and 3. Their readers occupy slots 2 and 4.

The [failure policy proposal](2026-12-13-TXN-EFFECTS-AMENDMENT.md) has
three initial library components. They are independent of the Sol VM's
filesystem transaction and its crash journal.

- [Core](../std/txn/core.fpr) has a linear owner, snapshot log and point
  keys with string values. Begin and finish on the same owner lineage.
  The owner actor must perform finish in one turn. A write publishes one
  new version per key, retaining tombstones. Finish only releases deferred
  strings on success. Dispatch belongs to the caller.
- [Retry](../std/txn.fpr) takes a pure body, locally handled policy and
  timer callback. Scope the handler around choose as in
  [txnretry](../tests/base/txnretry.fpr). A handler can exit that scope
  without owning the transaction. A normal single-use closure in unrelated
  code can still own a value. The retry driver rejects capturing an owner
  in its repeatable callback. Its synchronous body has exclusive access.
  Use separate begin and finish calls to interleave clients.
- [Journal](../std/txn/journal.fpr) models compensation and publication
  as separate linear phases. Adapters provide the operation outcomes.
  A refused inverse preserves its token and earlier tokens. Unknown
  outcomes preserve evidence for reconciliation. Successful publication
  exposes only the FIFO work queue. Recovery never restarts the body.

Run `cabal test EffectsCheck` with a matching checkout binary. It includes
native and Sol fixtures for core, journal and retry, and negative checks
for an effectful body, an unhandled policy and a captured owner.

Limits include in-memory state, public constructors and a same-lineage
precondition. There is no range isolation or cross-actor lock.

Since 24 December 2026 [std/txn/durable](2026-12-24-DURABLE-TRANSACTIONS.md)
keeps the keys, the tokens and the deferred work in a store, does that
work, and finishes after a crash what was begun before it.
