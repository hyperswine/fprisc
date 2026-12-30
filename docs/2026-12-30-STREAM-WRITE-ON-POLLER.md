# Stream.writeOn: a full socket is waited out on the Poller

Date: 30 December 2026. Kind: change record with measurements, on top of
`5aecbfbf`. `std/stream` could wait two ways to read and one way to write.
This adds the second way to write, gives `std/poller` the direction it needs,
and switches the servers that already hand their streams a Poller.

## What changes for a program

- `Stream.writeOn poller bytes stream` writes all of the bytes, like
  `Stream.write`. When the socket's buffer is full the actor sleeps in its
  mailbox until the descriptor has room, and writes again at once. The write is
  tried first and the Poller asked only on `"again"`, so a write that fits
  sends no message.
- `Poller.awaitWritable fd poller` is the wait under it, beside
  `Poller.awaitResult` (readable). A waiter is told only about the direction it
  asked for. A descriptor that has gone bad wakes both, and the read or the
  write says why.
- `Poller.waiting poller` answers the waits held now, `(for reading, for
  writing)`. It is a diagnostic; the test reads from it where a writer sleeps.
- `Ws.sendTextOn`, `sendBinaryOn`, `sendPongOn` and `sendCloseOn` take the
  Poller first and send the same frames through `writeOn`.
- `Http.serveOn` / `serveOnWith` write their answers through the Poller.
  `std/live` does too: pages, refusals, the WebSocket upgrade, and every frame
  the session's writer sends.
- `Stream.write`, `Http.serve` and `Ws.sendText` are unchanged. A program with
  no Poller waits on the timer as before: 0.1 ms doubling to 10 ms, back to
  0.1 ms on progress.
- `Poller.Watch` now carries the direction (`Watch fd 1 reply`), and the note
  that answers it is `Ready` where it was `Readable`. Only code that sends the
  poller's own messages sees this; `tests/std/poller_stop.fpr` was the one
  place in the tree.
- A wait on a negative descriptor answers `Err` at once. It used to wait for
  good.

## Why it was needed

The QOS server kernel on the ESP32-P4 serves FP-RISC programs over a TCP stack
whose send buffer was 5,840 bytes a connection. A 92 kB page took 0.15 s where
0.06 s was expected: each time the buffer filled, `write` slept on its timer.
The kernel then got a descriptor watcher, which fixed the read and accept
waits and changed nothing for writes, because no write ever reached the
poller (whole page 0.39 to 0.42 s with the small buffer, 0.32 s with a
128 KiB one). The kernel works around it with the large buffer, at 128 KiB of
heap for each open connection.

## Where the direction lives, and why

There were two places for it.

`std/readiness` already has directional waits over `Os.watchArmEvents`. Its
waits are tickets with deadlines, admitted and completed by two notes, on its
own `Poller` type with its own watcher thread and interrupt. A server would
have to start it beside the poller it has, hand both to every stream, and run
two host threads that wait on the same sockets.

`std/poller` is the service the servers already pass around: `Tcp.serveOn`,
`Http.serveOn` and `std/live` hold one, and `Stream.readOn` takes it. Giving
it a direction means the write wait takes the road the read wait takes, with
one actor, one watcher and one interrupt. That is what was done.

The poller keeps, for each descriptor, its waiters and the direction each
asked for. It arms the watcher with one `(descriptor, mask)` pair a
descriptor: 1 readable, 2 writable, 3 when it has both kinds of waiter. When
the watcher reports, the waiters whose direction is ready are answered and the
rest stay. This matters for `std/live`, where a session's reader and its
writer wait on one socket at the same time: bytes arriving must not wake the
writer into a write that answers `"again"` and asks again.

## What a machine must provide

`std/poller` now arms and reads its watcher with the directional primitives
only:

| Primitive | Use |
|---|---|
| `Os.watchOpen : Unit -> Result Int String` | the watcher and its interrupt; `Err` selects the timer fallback |
| `Os.watchArmEvents : Int -> List (Int, Int) -> Int -> Result Unit String` | arm with `(fd, mask)` pairs; the poller always passes `-1` (no timer) |
| `Os.watchTakeEvents : Int -> List (Int, Int)` | what was ready, as `(fd, mask)`; a descriptor gone bad reports 3 |
| `Os.watchClose : Int -> Bool` | on `Poller.stop` |
| `Os.poll : List Int -> List Int` | timer fallback, the descriptors with a reader |
| `Os.readyFor : Int -> Int -> Result Bool String` | timer fallback, mask 2, one call a descriptor with a writer |

`Os.watchArm` and `Os.watchTake` are no longer called by `std/poller`. A
machine that has only those two (the QOS ESP32-P4 kernel at the time of
writing) must add `Os.watchArmEvents` and `Os.watchTakeEvents` before it moves
to this std, for reads as well as writes. `watchArm w fds` is
`watchArmEvents w [(fd, 1), ...] (-1)`, and `watchTake` is `watchTakeEvents`
without the masks, so the old pair can be kept as two thin wrappers. The
timeout argument can be refused when it is not `-1` on a machine that runs no
`std/readiness`.

If `Os.watchArmEvents` answers `Err`, nobody is left waiting on a wait that
was never armed: every waiter of that turn gets `Err` from its await, and the
reason is written to stderr once.

## The timer fallback

Where `Os.watchOpen` fails the poller still polls on its own timer, backing
off to 5 ms, and only while somebody waits. The look is now one `Os.poll` over
the descriptors that have a reader and one `Os.readyFor fd 2` for each that
has a writer. The waiting actors still sleep in their mailboxes; the one timer
is the poller's.

## Measured

`tests/std/writeon.fpr` on this Mac (M4, loopback), from the moment the peer
starts reading until the writer has finished a 1,328,894-byte message begun
past a full socket, six runs each, while the std suite was running beside it:

| Writer | Time |
|---|---|
| `Stream.write` (timer) | 2.7 to 16.5 ms |
| `Stream.writeOn` (poller) | 1.0 to 2.2 ms |

The timer writer had backed off to 10 ms while nobody read, and that is its
first step. On loopback the buffers are megabytes, so one refill is nearly the
whole message; on a 5,840-byte buffer the same page is sixteen refills. The
board has not been measured with this change: that needs the kernel to add the
two primitives above and move its pin.

## The test

`tests/std/writeon.fpr` fills a socket until the kernel has refused for 50 ms
with nobody reading, so the message that follows is more than the host's
buffers hold whatever their size. It then shows, in order:

1. the writer in `writeOn` is held by the poller as a wait for writing
   (`Poller.waiting` answers `(0, 1)`), which a writer on its own timer never
   is;
2. a ping from the peer wakes an actor waiting to read the same socket and
   leaves the writer asleep;
3. the peer reading wakes the writer, and the message arrives whole.

It runs twice, with the kernel watcher and with every watcher taken, which
puts the poller on its timer fallback.

Run on this Mac on 30 December: `std-golden` and the checks that serve pages or
sessions (`sol-live`, `live-client-init`, `live-reload`, `publish-reload`,
`api`, `reactor`, `reactive-service`), with `std-layers`, `std-panics`,
`std-deprecations`, `stdcheck`, `std-hidden-unsafe`, `std-contracts`,
`std-shared`, `mvu-drivers` and `layer-gate`. All seventeen passed. The
full `tests/run.sol` was not run.

## Not done

- A route handler given to `std/live` (`handlers`) receives the bare Stream
  and writes with `Stream.write`. To write through the poller it needs the
  Poller, which the handler's type does not carry.
- `Ws.receive` and `receiveMax` answer pings and closes themselves with
  `Stream.write`. Those frames are at most 127 bytes. `std/live` reads with
  `receiveOnly` and is not affected.
- `Tcp.serve` and `Http.serve`, which have no Poller, wait on the timer.
- A wait on the poller has no deadline, for reading or for writing. A peer
  that stops reading holds its writer until the connection ends. `std/live`
  already ends a session's writer when its reader returns.
