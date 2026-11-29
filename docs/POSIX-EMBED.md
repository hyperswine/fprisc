# Embedding FP-RISC in an Apple Silicon host

`fpr build main.fpr --embed -o libApp.dylib` links a Base or
ExtBase/POSIX program and its runtime into a Mach-O library. The install
name uses `@rpath`. Import `machine/unix/embed.h` in the host and call
`fpr_embed_run(argc, argv)` on a dedicated worker thread. The host
owns the main event loop.

Each call runs one single-hart session. Keep the library loaded for the
process lifetime and retain the arguments until the call returns. The
program's normal result or explicit POSIX exit is returned as a status.
A fatal FP-RISC runtime error reports status 1.

A normal guest return stops scheduling. The host worker joins the idle job
broker, poll watchers and descriptor reactor. It releases actor-owned
resources and joins resolver, TLS and crypto workers. After closing the
session's remaining raw descriptors, it releases the heap and resets its
scheduler, allocator, layout and IRQ state. The next call starts a fresh
session. A concurrent call returns `FPR_EMBED_ALREADY_RUN`.

An explicit exit or runtime error can interrupt an operation and leave a
lock held. Outstanding driver jobs or native workers that fail to stop
also prevent safe reuse. Native resource owners are asked to stop and
have one second to complete. An unsuccessful teardown reports
`FPR_EMBED_TEARDOWN_FAILED`. When an exit is abrupt or teardown fails,
any still-mapped guest heap stays mapped and further calls return
`FPR_EMBED_ALREADY_RUN`.

Explicit host callbacks are suitable for exchanging data with the
running program. QRepo Editor uses an event queue and borrowed view
bytes, which Swift copies during each callback. Graceful shutdown drains
the event queue and then gives the FP-RISC loop EOF.

The embedded entry leaves process signal handlers alone. Use
host-provided callbacks for UI, interactive I/O and other process-wide
effects. Embedded `Os.run` uses `posix_spawn` with an absolute executable,
empty input, and inherited directory and environment. Embedded `Os.exec`
returns an error. The embedded runtime shares the host's address space,
so native faults and violations of the C ABI remain host failures.

## Host adapters

The embedding host owns terminal mode and signal handlers. Native modules
for an embedded app are linked when it is built. Custom C adapters own any
threads, descriptors and other state they create outside the runtime's APIs.
Quiesce them before the guest returns or register their cleanup through the
actor resource API. After a call returns, discard any guest pointers and
session-local actor IDs. Use a new callback context and a fresh event queue
for each application session.

`tests/check_posix_embed.sol` exercises repeated runs in one host process,
including actor, allocator, DNS, watcher, descriptor and job activity. It
compares host thread and descriptor counts between sessions, checks that
SIGPIPE disposition stays intact, races a concurrent caller and checks the
refusal after abnormal exit or live driver work.
