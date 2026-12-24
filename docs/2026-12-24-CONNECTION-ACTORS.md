# Connections share actors: a web server that stays the same size

Date: 24 December 2026. Kind: measurement and fix record. Library only
(`std/tcp.fpr`, `std/live.fpr`); no runtime or compiler change.

## What was wrong

An actor that ends gives back its stack, slabs and channel block, but its
control block stays for good: a handle is the block's address, and a send to a
dead actor must still answer "dead actor" (`runtime/actors.c`). That is about
900 bytes for every actor ever started. A web server started two:

1. **One per connection.** `Tcp.serveOn` spawned an actor for each.
2. **One per page.** `std/live`'s `ask`, a request to the register with a 10 s
   limit, used `T.callWithin`, which starts a helper so that a late answer
   cannot be read as a message. `Every` timers used the same `ask`, so each
   tick cost one as well.

Found in POS v1, which two health probes a minute kept growing.

macOS arm64, `footprint`, pos1 built by the same compiler:

| Load | Main | With this change |
|---|---|---|
| 204,000 requests answered 404 | 45 to 182 MB, 842 bytes each | 10 to 13 MB, 13 bytes each |
| 17,800 pages, one hart | 24 to 50 MB, still rising | 22 MB from the first 2,200 on |

Time per request did not change. Under bursts of 150 connections at once with
20 sessions, idle workers keep more memory than ended actors did: about 225 to
250 MB against 185 MB. The idle cap (8, 16 or 64) made no difference to that.

## What changed

`Tcp.serveReusing` is `serveOn` whose handler answers a `Bool`: may this actor
carry another connection? One dispatcher keeps up to 64 idle workers and starts
another only when none is idle. `serve` and `serveOn` are as they were.

The answer is the handler's because only it knows whether anybody still holds
the actor's address. A worker that is reused with a late message on its way
would pass it to the wrong connection. `std/live` answers:

| Connection | Reused |
|---|---|
| A page, a 404, a refused upgrade, a bad or empty request | yes: its one request to the register is an `ask`, already answered |
| A websocket session | no: its writer holds this actor's address |
| An app's own handler (`cfg.handlers`) | no: app code may have given the address to anybody |

A worker receives only from its dispatcher. One that finds other mail when its
connection is over ends, whatever the handler answered, and the dispatcher
never waits on a worker: one that refuses work is stopped. So a handler that
breaks the rule costs an actor, not the pool. The dispatcher serves every
connection accepted before the server stopped, and ends within seconds of a
server that was killed.

`Live.ask` uses `T.callUntil`, which starts no helper. A late answer needs no
guarding against there: when the time runs out, `ask` ends the actor. It tries
again while the register's mailbox is full, as `callWithin` did.

## What still leaves a control block behind

- A websocket session: two actors. One per visit, not per request.
- `std/http`'s `serve` and `serveOn`: the handler is app code. An app that
  meets the rule can call `Tcp.serveReusing` itself.
- Commands in `std/live` that start an actor each: `After`, `Run`, and a
  delayed save. `Every` starts one for the subscription, not one per tick.
- Any use of `T.callWithin`, as its comment says.

Reusing control blocks in the runtime would cover these too. It needs handles
that carry a generation, so that a stale one still answers "dead actor".

## Seen on the way, not changed

- A handler that fails never closes its connection, so the client waits and the
  descriptor is lost. `serve` and `serveOn` do the same.
- On macOS `Tcp.stop` on an idle listener does not wake `serveOn`'s poller;
  `Poller.stop` does.

Checks: `tests/std/tcpreuse.fpr` (who served each connection) and
`tests/std/liveactors.fpr` (300 pages, 300 404s and 300 refused
upgrades start at most 10 actors each).
