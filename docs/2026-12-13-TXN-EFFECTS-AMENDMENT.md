# Transaction failure policy with `Txn.Fail`

13 December 2026. Draft amendment to [Txn, a linear transaction type](archive/2026-10-29-TXN.md),
against FP-RISC `a6a88489`. This revises the bounded retry section and adds
a pure read/write set implementation. The original resource journal,
pivot and recovery rules still apply. The library remains proposed.
Sol's [whole-script transaction](2026-11-22-TXN-SPLIT.md) is separate.

**Roll back first, then perform `Txn.Fail.raise`.** The transaction library
owns cleanup. The handler chooses what to do after a clean failure.
A retry always runs the entire body again from a fresh snapshot.

## One attempt in pure FP-RISC

Keep `std/txn/core` usable without the effects profile. Implement the
transaction state, read/write sets, journal operations and attempt transitions
as FP-RISC data and `| pure` functions. Keep the linear owner threaded through
every outcome. A transaction body returns its updated transaction alongside
`Ok value` or `Err cause`. It cannot perform `Txn.Fail`, sleep, publish a
message or escape through an outer handler while the log is live.

1. Begin with an immutable snapshot and empty sets. Reads see the newest
   staged write first. Record the observed version on the first access to
   each key, including absence and blind writes. Keep the original version
   across repeated writes. A delete is a staged tombstone.
2. On body error, discard the private changes and deferred commands.
   On success validate the observations against the current owner and
   install the entire write set in one indivisible owner transition.
   A conflict publishes nothing and follows the same discard path.
   Preserve concurrent changes by dropping the overlay instead of writing
   the original snapshot back over the current owner.
3. With one actor owning an immutable root, validation and replacement
   can run in one turn. A shared backend needs an equivalent atomic
   compare-and-publish operation. A pure log alone provides no cross-actor
   isolation or crash durability. Limit the first version to point keys
   with versions that detect delete/reinsert cycles.
4. For the original compensating resource, undo applied steps newest
   first from captured tokens. Stop at the first failed inverse and
   preserve outstanding tokens. Keep external I/O in the resource adapter.
   Compensation may be observable. A passed pivot cannot be undone.

Only a successful commit releases the body value. A failed attempt must
finish cleanup, release attempt-local reservations and return control to
the owner before invoking any policy. A crash, panic or unreported I/O
failure needs its own recovery mechanism.

| Attempt outcome | What reaches the caller | Can the handler restart the body? |
| --- | --- | --- |
| Installed successfully | Value and updated owner | No failure effect |
| Conflict, explicit abort or known refusal, fully restored | Owner plus a copyable failure report for `Txn.Fail` | Yes, within budget |
| Inverse refused or state moved | `Blocked` with owner, cause and remaining undo tokens | No |
| Publication or pivot outcome unknown | Latched uncertainty with owner and recovery evidence | No |
| Pivot crossed or deferred work partly published | Committed phase and remaining or uncertain work | No, recover that phase separately |

The bottom three paths bypass the retry effect. Never label a stuck
transaction as rolled back even when its body returned `Ok`.

## The effect boundary

Use the existing [effect declarations](2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
and [scoped handlers](../compiler/Effects.hs). The public façade is
`std/txn`, imported as `Txn`. The effect is `Txn.Fail` and its operation
is `Txn.Fail.raise`. No new runtime transaction primitive is required.

The following two-file probe shows the policy boundary. In `txn.fpr`,
the two integers in `RolledBack` are the zero-based failed attempt index
and the number of further attempts available. Neither the log nor a
linear handle enters the effect payload.

```haskell
profile base, effects.
Cause = Type (Conflict | Refused String).
Failure = Type (RolledBack Cause Int Int).
Decision = Type (Retry | RetryAfter Int | Stop).
Fail = Effect { raise : Failure -> Decision }.
```

In `demo.fpr`, `choose` represents the call made after cleanup. In the
library it belongs beside the effect, and the application supplies the
handler. The example uses a 10 ms initial delay and a 1,000 ms cap.

```haskell
profile base, effects.
Txn = use "txn".
choose : Txn.Failure -> Txn.Decision | effect Txn.Fail .
choose failure = perform Txn.Fail.raise failure.
backoff : (k : Int | measure k) -> Int | pure .
backoff k = if k <= 0 then 10 else if k >= 7 then 1000 else 2 * backoff (k - 1).
policy failure =
  handle Txn.Fail.raise f -> (case f of
      Txn.RolledBack Txn.Conflict k left ->
        if left > 0 then Txn.RetryAfter (backoff k) else Txn.Stop
    | Txn.RolledBack (Txn.Refused _) _ _ -> exit Txn.Stop)
  in { choose failure }.
main =
  _ = print (policy (Txn.RolledBack Txn.Conflict 2 1));
  _ = print (policy (Txn.RolledBack Txn.Conflict 3 0));
  print (policy (Txn.RolledBack (Txn.Refused "invalid") 2 1)).
```

The local native `./fpr` 0.24.0-dev ran these two files and printed
`RetryAfter 40`, `Stop`, `Stop` on separate lines. This checks qualified
effects, a measured backoff function and handler exit. It does not exercise
storage, timers, the linear driver or Sol.

## Who owns the retry loop?

The driver retains the restored owner outside the policy call. Scope
`handle ... in` around the decision alone, as in `policy`. Its result is a
`Decision`. Returning a decision resumes at the completed cleanup boundary.
`exit Txn.Stop` leaves that scope immediately. Neither path resumes an
aborted body. To leave the enclosing application, first return the owner
and cause to the caller, which can close or transfer the resource and exit.

For a maximum of `N >= 1` attempts, start at `k = 0`. After a clean failure
perform the effect once with `left = N - k - 1`, even when that is zero.
Use a decreasing attempts-remaining measure in the driver. Enforce the
budget independently of handler behaviour.

- `Stop` returns the restored owner and final cause (`GaveUp`).
- `Retry` starts a fresh attempt immediately when budget remains.
- `RetryAfter ms` requests a wait outside the transaction. The handler
  computes the delay and can choose exponential backoff or jitter. A
  timer adapter carries any clock or sleep requirements. Reject negative
  waits, cap large waits and stop on cancellation or timer failure.
- At zero remaining attempts, return `GaveUp` without sleeping or running
  another body, even if the handler asks to retry.

Each restart increments `k`, obtains a current snapshot and allocates an
empty log. No previous reads, writes, commands or continuations carry over.
For example, if two attempts read version 7 and one commits version 8,
the loser discards its writes before the handler runs. After waiting it
reads the latest version, which may already be 9.

Keep the original pure bounded retry helper available as a fixed policy
over the same transitions. Effect-enabled callers can replace the policy
without duplicating validation, rollback or accounting. Require an explicit
handler or propagate the effect contract. Avoid an implicit infinite retry.

## Acceptance tests

1. Trace a failing body and a validation conflict. Assert cleanup finishes
   before exactly one handler call, the handler sees no staged changes and
   the next attempt reads current state. Success performs no failure effect.
2. Check read-your-writes, absent keys, repeated writes, blind conflicts,
   delete/reinsert and all-or-nothing publication. Verify deferred work
   runs once after successful publication.
3. Inject a failed inverse, an unknown pivot and partial deferred success.
   Check exact outstanding evidence and zero full-body retries.
4. With a fake timer check immediate retry, delays of 10, 20, 40 through
   the cap, cancellation and exhaustion. An always-retry handler with
   budget three runs exactly three bodies and at most two waits.
5. Run native and Sol fixtures for ordinary return and handler `exit`.
   Check the owner is returned exactly once on every path. Reject a body
   that performs the failure effect, a handler capturing a linear owner
   and an unhandled effect in a pure caller. Keep the original proposal's
   linearity checks as prerequisites for claiming ownership safety.
