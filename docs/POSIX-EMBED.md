# Embedding FP-RISC in an Apple Silicon host

`fpr build main.fpr --embed -o libApp.dylib` links a Base or
ExtBase/POSIX program and its runtime into a Mach-O library. The install
name uses `@rpath`. Import `machine/unix/embed.h` in the host and call
`fpr_embed_run(argc, argv)` on a dedicated worker thread. The host
owns the main event loop.

The call runs one single-hart session for the lifetime of the library.
The host keeps the library loaded and retains the arguments until the
call returns. The program's normal result or explicit POSIX exit is
returned as a status. A fatal FP-RISC runtime error reports status 1.
Return releases the FP-RISC heap reservation. A second call is refused.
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
