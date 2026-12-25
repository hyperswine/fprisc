# Durable transactions: std/txn/durable

Implemented 24 December 2026. It adds to the [transaction foundations](2026-12-14-TRANSACTION-FOUNDATIONS.md),
which keep their keys in memory and leave deferred work to the caller. Here both are in a
store, and what a program does outside itself is finished, or taken back, after a crash.

[`examples/bookings.fpr`](../examples/bookings.fpr) sells seats this way. It holds a seat,
charges a card and mails a ticket, each with a command you give it:

```
(t, s1) = D.begin store;
(owner, t1) = D.readKey seat t;                                    # None: it is free
(_, t2, s2) = D.step "free 12A" (fn u -> hold "12A") t1 s1;        # can be undone
t3 = D.defer "mail ann" (D.put "12A" "ann" t2);                    # after the commit
(end, s3) = D.finishAfter world "charge ann" (Ok Unit) t3 s2;      # cannot be undone
(left, s4) = D.settle world s3                                     # does what is owed
```

## What the program gives it

- **A disk**: `KV.disk db`, a prefix of a [KvLog](../std/kvlog.fpr) file. A commit then survives
  the program being killed. `KV.deviceDisk db` waits for the device too, and survives a loss
  of power. Any other store will do if it can save several keys at once, all or none.
  Closing the durable store leaves the log open, because it may hold others. `KV.close db`
  lets go of the file.
- **A world**: three functions that answer `Done`, `Refused why` (it certainly did not
  happen) or `Unknown why`.
  - `undo token` takes a step back. It is also asked about steps that never happened.
  - `perform id cmd` does a command. The `id` is the same each time the same command is
    tried, and no other command has it. Send it along as an idempotency key.
  - `performed id cmd` says whether it happened. For work that is safe to repeat,
    `Refused` is always a good answer. For `finishAfter`'s command it must be the truth.

## What holds after a crash

A commit is one record: its keys, their versions and the work it owes. Everything done
outside is written down before it is done. `open` and `settle`, which a program calls
anyway, then finish whatever the last run left. There is no separate recovery to get wrong.

| The program died | The next `settle` |
| --- | --- |
| before the step's token was saved | has nothing to do: the step did not happen |
| after that, before the commit | undoes the steps, newest first |
| while `finishAfter`'s command ran | asks `performed`: `Done` commits, `Refused` undoes the steps |
| after the commit | does the work that is left, oldest commit first |

- A step that is refused, or not answered, stops the commit, whether or not the program
  looks at the answer.
- `Installed` means saved. `Unsaved` means the store could not say so: tell nobody before
  `flush` answers `Ok`. The records are kept and written again before anything else is.
- When nobody can say whether a command happened, the transaction is `InDoubt`. Its keys
  are refused to others until `settle` learns the answer or a person gives it, with `decide`.
- What `settle` cannot do it answers, and leaves as it is. Work that fails holds back the
  work after it.

## What it costs

On an M4 Mac mini, with other work running:

| | |
| --- | --- |
| a commit of one key | 12 µs |
| a sale: a step, a payment, a mail and the commit (5 records) | 72 µs, and the world's own time |
| a commit that waits for the device | 4 ms |
| opening a store of 100,000 keys | 0.25 s to read the file, 0.2 s more |

A commit in that large store takes 3.5 ms. That is KvLog's: its owner copies its whole map
at every request, a read too, so any request takes about 3 ms at 100,000 keys and 0.3 ms
at 10,000. This was so before and is not changed here.

## What changed elsewhere

- `std/txn/core`: `finish` is now `check`, which answers the changes as data, and `apply`.
  A key's version no longer stops at 2,147,483,647: a stored key can be written for years.
- `std/txn`: the retry loop is `attempts`, over any owner. `T.run` is as before, and `D.run`
  is the same over a store.
- `std/kvlog`: `tryPutAll` saves several keys at once, `startingWith` reads all with a
  prefix in one request, and `toDevice` waits for the device.
- Two old faults in KvLog's files are fixed. After a crash inside the first record of a new
  file, the next record was joined to the scrap and lost. A file cut inside its binary
  header could not be opened again. Cutting off a torn end now also waits for the device.

## How it is checked

- `tests/base/txndurable.fpr`, native and in Sol, plays the disk and the world in memory. It
  starts the program again from every moment of 16 stories, and again from every moment of
  those starts, about 2,500 in all. Seven stories are repeated with each write failing.
- `tests/std/txndurable.fpr` uses real files in three formats and cuts them at every byte
  near a record's end, and at every fifth byte elsewhere.
- `tests/sol-checks/txn-durable.sol` kills `examples/bookings.fpr` with SIGKILL at each
  command it runs, before and after it takes effect, and then its clean-up too.
- 18 faults were put into copies of the library, one at a time, such as a token saved after
  its step or a failed write forgotten. The first test caught every one. The third was tried
  with the five that a kill between commands can show, and caught those.

## Not here

Two programs on one store, work done out of order, ranges of keys, and values other than
text. Give a store whose world is slow an actor of its own.
