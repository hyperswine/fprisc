# Proposal: FP-RISC distributed computation (std/distributed)

Date: 30 November 2026. Status: design proposal, not an implementation record or stable API contract.

## 1. Intent and existing foundation

Make named, typed function applications executable across heterogeneous LAN machines with minimal deployment work. The same computation should be usable locally, through local parallel collections, or through a distributed executor. Take inspiration from Unison's immutable code identity and Julia's remote execution, while retaining FP-RISC's explicit safety, ownership and service contracts.

The hosted runtime and Sol already expose parallel collection operations; see [parallel map/fold](2026-11-15-PARALLEL-MAP-FOLD.md). Sol also has interpreter, JIT and eligible numerical GPU execution paths. Distributed execution is a separate placement layer, not a claim that every backend implements every operation.

Terra II self-play is an initial workload, not a dependency of the library. See the [companion game proposal](https://github.com/hyperswine/terra-ii/pull/5).

## 2. Distributed computation library

### 2.1 Scope and placement

Start as a standalone `distributed` bundle with the intention of graduating stable, general abstractions into ExtBase `std/distributed`. The API depends on network transport, serialization, authentication and service lifecycle, so it does not belong in Builtin. Separate the client API from the node daemon and management application. FPRLive can be a user-facing name for the daemon/CLI, not a required language construct.

The M4 is the initial coordinator and may also execute jobs. Other Macs (16 GB RAM) and the Ryzen 5 3600/RX 7600 workstation (32 GB RAM, larger storage) join as workers. All can run the same node program. Advertise actual capabilities rather than assuming GPU support. Use local CPU workers first; schedule by measured throughput, available memory and cache locality.

```text
Application / Sol script
  -> Distributed client API
  -> local node service (localhost:5761)
  -> authenticated LAN transport
  -> local or remote execution worker
```

A separate LAN endpoint is advertised by mDNS; the management endpoint binds to loopback by default. mDNS discovers candidates, not trusted identities. Pair nodes explicitly, authenticate connections and authorize execution. Start with one coordinator, a flat tree, and a single LAN.

### 2.2 Public surface

Illustrative interfaces; do not introduce general-purpose Promise semantics simply to support remote work. `Job` is a typed service handle; completion can be reported as an actor message or awaited through a bounded service call.

```haskell
Distributed = use "std/distributed".

node     : NodeConfig -> Result NodeHandle DistError.
discover : DiscoveryConfig -> List NodeInfo.
connect  : Endpoint -> Result Cluster DistError.
nodes    : Cluster -> List NodeInfo.
send     : Cluster -> FunctionRef a b -> a -> Result (Job b) DistError.
await    : Job b -> Result b DistError.
status   : Job b -> JobStatus.
cancel   : Job b -> Result Unit DistError.
map      : Cluster -> FunctionRef a b -> List a -> Result (List b) DistError.
mapReduce : Cluster -> FunctionRef a b -> Reducer b -> b
            -> List a -> Result b DistError.
```

Actual effects/safety annotations and types need adapting to FP-RISC conventions. All transport/serialization failures are explicit. `map` preserves input order. `mapReduce` requires an associative combiner and two-sided identity; order-sensitive associative reductions preserve chunk order. Floating-point addition is not associative: strict reproducibility requires a fixed reduction tree or canonical serial combination. Do not promise transparent remote execution of arbitrary closures or linear resources in V1.

```haskell
job = Distributed.send cluster mytraininglib#<hash>.train data;
result = Distributed.await job.
```

The hash-qualified syntax is proposed, not assumed to exist. Initially use an explicit typed reference constructor if easier. An executor record can abstract local, parallel and distributed implementations without baking networking into the trainer. Account for different effect signatures at that boundary.

### 2.3 Code and data identity

```haskell
FunctionRef a b = {
  moduleHash : Hash,
  exportName : String,
  signatureHash : Hash
}.

JobSpec = {
  jobId : JobId,
  function : FunctionRef a b,
  input : DataRef,
  resources : ResourceSpec,
  executionContract : Contract
}.
```

Use immutable content-addressed module bundles with explicit transitive dependency manifests and typed serializable inputs/outputs. Include runtime/compiler/ABI requirements and numerical semantics. Module identity is portable; compiled artifact keys include target architecture, toolchain, options and dependency hashes. V1 supports named exports and first-order serializable arguments, not process-local pointers, actors, open files or arbitrary closures. Verify hash, type compatibility and authorization before execution. A hash identifies content; it is not a proof of safety.

Start by registering trusted exports or building cached executable wrappers around hashed modules. Later support Sol interpretation, expanded JIT or native compilation on demand. Keep compiler/runtime caches local and bounded. Large datasets and model populations can be stored by hash and fetched only when absent; use explicit cache leases/pinning and garbage collection. Avoid copying a full population into every match job: submit model references and seed batches.

### 2.4 Protocol, scheduling and failure

Initial wire messages: Hello, Capabilities, Submit, Accepted, FetchContent, ContentChunk, Progress, Completed, Failed, Cancel, Heartbeat. Version and frame the protocol; bound message sizes and validate inputs. Use authenticated encrypted transport, replay protection, timeouts, restricted effects, process isolation, memory/fuel limits and explicit FFI policy. Start with an allowlist of trusted computation modules and no arbitrary network/filesystem effects from jobs.

A coordinator maintains a durable job journal: Pending -> Leased -> Completed/Failed/Cancelled. Expiring leases may return retryable work to Pending. Every attempt has a separate attempt ID; commit one result per logical job ID, reject stale lease results or reconcile identical results. Pure deterministic tasks may execute more than once, but results are committed idempotently. Do not promise exactly-once physical execution. For effectful jobs, require explicit idempotency/transaction semantics; otherwise do not automatically retry.

Schedule compatible jobs by available capacity, observed runtime and cache locality, with bounded queues and batch sizes. Use progress/heartbeat messages, cancellation and graceful worker drain. Persist coordinator state so restarting the M4 does not discard queued work. Worker failures are reported independently from valid game losses.

For strict determinism, pin rule/model/data versions, seeds, action ordering and numerical contract. Floating-point differences across CPU/GPU architectures may change decisions: test cross-node equivalence, use fixed-point inference or reference kernels if bitwise reproducibility is required. Never confuse deterministic result ordering with deterministic arithmetic.

### 2.5 Recursive nodes and P2P

A worker may also act as a hub. A flat star is a tree of depth one. In the initial recursive design each node has at most one active upstream parent; advertise local and aggregated capacity separately. A hub can partition a batch among its own workers, aggregate results and return them upstream.

```text
M4 coordinator
  |-- local CPU pool
  |-- secondary Mac
  `-- Ryzen hub
       |-- local CPU/GPU pool
       `-- future downstream nodes
```

Use bounded delegation depth, stable node IDs, lineage/path checks, explicit lease ownership and per-subtree quotas. Do not double-count capacities, treat total RAM as one address space, or allow cycles. Root-owned job identities and indexed shards make recursive map/reduce composable. Subtree loss can cause retries; deduplicate at the root. Keep control-plane messages small and data transfers locality-aware. Defer arbitrary P2P routing, distributed consensus, multiple coordinators and automatic root failover until a concrete need arises. P2P discovery and direct data transfers can be independent future extensions without changing the computation API.

### 2.6 Relationship to Server.qa

Keep Server.qa's LAN IoT and device-management semantics separate from finite computation jobs. Share reusable node identity, pairing, discovery, encrypted transport, service registry, event logging and optionally hierarchical routing. Device operations may have physical side effects and cannot inherit the compute service's retry policy. Separate service capabilities, authorization domains and APIs; sharing a transport does not mean exposing every device to every compute worker.

Potential QOS-style management paths:

```text
/services/distributed/nodes
/services/distributed/jobs/<id>/status
/services/distributed/jobs/<id>/logs
/services/distributed/content/<hash>
/services/distributed/metrics
```

A CLI or MVU management UI can display node capabilities, queue depth, job progress, cache usage, logs, failed attempts and application-specific metrics.


## 3. Implementation milestones and acceptance criteria

| Milestone | Deliverable | Acceptance criteria |
|---|---|---|
| A | Local node and typed remote call | Pair two heterogeneous hosts, discover over LAN, submit a named pure function, fetch missing code/data once, return a typed result; reject unauthorized or incompatible requests |
| B | Distributed collections | Ordered map matches local reference; reduction contract tested; bounded batching; worker termination, lease expiry, duplicate results and coordinator restart tested |
| C | Content-addressed execution | Pin transitive dependencies, toolchain and numerical contract; verify cache hits and invalidation; enforce resource limits |
| D | Recursive hubs | Three-level delegation without routing cycles or double counting; subtree failure recovery; explicit cancellation and ownership |
| E | Application validation | Run Terra II match batches and an independent numerical sweep across heterogeneous hosts; compare local and remote outputs and throughput |

Start with an integer computation, then a real simulation workload. Measure dispatch latency, throughput per node, cold/warm cache transfers, compile time, queue latency, peak memory, retries, duplicates, recovery and network bytes. No benchmark targets are assumed before measurement.

## 4. Open decisions

- Whether the mature API belongs in ExtBase or remains an independent bundle.
- Canonical serialization and hashing, typed function reference construction, and compatibility with package versioning.
- Initial hosted execution mechanism (registered exports, cached native wrappers or Sol).
- Transport and authentication implementation shared with Server.qa, while preserving distinct service authorization.
- Whether strict cross-architecture reproducibility is mandatory or selected per job contract.

## 5. Non-goals and verification status

V1 does not require distributed shared memory, arbitrary closure migration, distributed consensus, automatic root failover, unrestricted remote code execution or distributed gradient synchronization. All API sketches are proposals requiring typechecking and integration. This document introduces no runtime or standard-library implementation changes.
