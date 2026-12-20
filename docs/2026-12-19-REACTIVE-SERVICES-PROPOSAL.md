# Reactive services with an optional view

19 December 2026 · Proposal. Names and examples are sketches, with no new language or ABI commitments.

A temperature logger should keep sampling when the touchscreen is unplugged.
Make the state transition the reusable part of an MVU application. A headless
service supplies a model and update (MU), subscriptions and commands. A graphical
app adds a view. Both can own independent mailboxes and lifetimes.

## One sensor, two applications

The following sketches the contract for a sensor with a bounded history.

```text
initial = { current = None, history = Persistent.Every 100 (Ring.empty 256) }
subscriptions model = [Port.onChange temperature Sample]

update (Sample reading) model =
    next = { model | current = Some reading,
                     history = Ring.push reading model.history }
    (next, Cmd.SendValue reading)
```

A timer can request a port read instead. Its completion delivers the same
`Sample` message. The runner owns I/O and installs the new model before
publishing the reading. A read of `/sensor` observes the last completed turn,
including an explicit no-sample state at startup. Reading never runs the ADC.

The touchscreen is a separate MVU client. It subscribes through IPC, receives
the current reading followed by changes, and renders in its chosen units.
Define an atomic snapshot-and-subscribe operation or use sequence numbers to
close the gap between reading and listening. A slow display can keep just the
latest value. A logger that needs every sample must detect and report gaps.
Bound queues and cancel subscriptions when the consumer exits.

Build on the [pure update and command work](2026-11-29-MVU-EFFECTS.md).
Keep ordered, in-turn work distinct from tasks that complete in later turns.
On a small target a fixed event loop could run the same transition without a
renderer or dynamic actor allocation. State which facilities each runner needs.

## Persistence belongs to fields

For `students : Persistent (List Student)`, `Persistent.Every 100 []` requests
a batch after 100 completed updates that changed students. Editing a search
box does not count. Multiple edits within one turn count once. Decide how to
mark a field dirty without scanning a large list on every turn.

- Track the pending revision separately from the last durable revision.
  If revision 101 arrives while 100 is flushing, acknowledging 100 leaves 101 dirty.
- Allow snapshots for arbitrary values and folded deltas for collections that
  supply them. Bound pending bytes and define failure, retry and close behaviour.
- A quiet service may never reach 100. Allow a time limit or explicit flush.
  Publishing a reading makes no durability promise. Applications requiring
  durability before publication should wait for a commit result.

## From a reading to a remote task

Let FPRLive discover a candidate via mDNS or accept an explicit endpoint.
One versioned hello should suffice to start exploring permitted resources.
Reuse established trust where available. Discovery alone grants no execution rights.

An MCU may implement only a static path table and typed reads. A compute node
can also expose `/fpr`. Open it, agree on the execution ABI and limits, then
use typed send and receive. A task written like `Cmd.Task (fn v -> …)` needs a
portable meaning. Start with the [distributed experiment](2026-11-30-STD-DISTRIBUTED.md)
and send an approved module hash, export and encoded arguments. Reject unsupported
captures such as local handles. Distinguish readiness, job acceptance and completion.
A lost reply can leave the outcome unknown.

Keep discovery and execution in the distributed bundle. A headless loop needs
neither QOS nor a network. QOS can mount an endpoint for apps that prefer paths.

## First checks

Replay the same samples with and without the display and compare histories.
Delay a flush across update 101 and inject a failed write. Then read from a
sensor-only node and verify that it needs no compute handshake. On a compute
node, reject an incompatible ABI before submitting work.
