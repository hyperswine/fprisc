# `fpr watch` under an editor: a second save, an undo and a stop

Date: 26 December 2026. Kind: fix record, with the reference a user needs: a
new lock file, two new messages, and how to repair a project the first fault
already broke. Compiler and runtime (`compiler/Commit.hs`,
`compiler/Publish.hs`, `runtime/mod.c`, `machine/posix/os_module.c`); `std` and
generated code are unchanged. It supersedes one boundary of
[Host publication and watching](archive/2026-10-04-PUBLICATION-WATCH.md): a
publisher that is killed no longer leaves a lock to recover.

## What was wrong

`fpr watch` publishes a module on every save, and a publication takes a second
or more. Three things an editor does within that second each ended the
session. They were found by driving `Live.withReload` under `fpr watch`.

1. **A second save while the first was being published.** `fpr commit` read
   the file to hash it, the checker read it again, and at the end the file was
   copied into `.fpr/store` under the hash of the first read. A save in between
   filed the later text under the earlier text's hash. No loader accepts such a
   blob, so the watcher printed `publish: committed source identity mismatch`
   several times a second, and every later commit of the module was refused with
   `the prior version view.v1.1 (...) cannot be re-checked by this compiler`.
   The project stayed that way until the store was repaired by hand.
2. **An undo.** Text that goes back to a version the running program has
   already loaded commits as a new version with the old hash, and the program
   is handed the image it already holds. `Native.attach` refused that as
   `module already attached`. The page stayed on the later text until the file
   became a text the program had never loaded.
3. **A stop in the middle of a publication.** The lock was a directory,
   `.fpr/publication.lock`, which the publisher removed when it finished.
   `fpr watch` stops its publisher when it is interrupted, the directory
   stayed, and the next `fpr watch` ended at once with `publish: cannot acquire
   .fpr/publication.lock (another publisher or stale lock)`.

## What changed

**One text per commit.** The loader's read gives the hash and the text, and
that text is what the store receives, for the module and for each dependency
the commit stores. A blob is written whole or not at all (a temporary file,
then a rename). The checker still reads the file for itself, and now says which
hash it judged. A different one means a save came in between, and the commit
ends with nothing written. `fpr commit` refuses, with exit 1 as for every
refusal:

```
commit refused: view.fpr changed while it was being committed (hashed as #b3:925e..., checked as #b3:6c8e...); nothing was written
  fix: run it again: fpr commit view.fpr
```

The publisher, and so `fpr watch`, runs the commit again by itself and says so:

```
publish: view.fpr changed while it was being committed (hashed as #b3:925e..., checked as #b3:6c8e...); committing it again
```

What a publisher answers, published or refused, is therefore about a text the
file held for a whole commit.

**An outcome belongs to the bytes the watcher read only if nothing wrote the
file meanwhile.** The watcher notes what the kernel says about the file before
it reads it and after the publisher answers: which file, how long, when last
written. If that moved, nothing counts as tried and the next round publishes
what the file holds then. Before, an outcome could be put down against bytes
the commit never saw, and a text that changed and changed back during a
publication (a character typed and deleted, with an editor that saves on every
change) was never published. The price: a tool that writes the file again with
the same bytes during a publication has it published once more. That commit
answers `is already this exact content`, and no image is built.

**One process writes, under the kernel's lock.** The publisher commits in its
own process instead of starting `fpr commit` (which is also what lets it run a
commit again), and holds an `fcntl` record lock on `.fpr/publisher.lock` for as
long as it runs. The kernel drops the lock when the process ends, however it
ends. The file stays behind and means nothing by itself. A second publisher
waits for its turn and says so once:

```
publish: waiting for the publisher that is running in this project (process 4711)
```

`SIGTERM` ends a publisher or a watcher as Ctrl-C does: the unfinished image is
removed and the build is stopped with it. Nothing looks at
`.fpr/publication.lock` any more.

**An attach always adds one table, the newest.** `Native.attach` calls the new
`fpr_mod_attach_newest` (`runtime/mod.c`), which gives a table another slot
when it holds one. The reload gate asks for exactly one new table per attach
(`std/reloadgate.fpr`), and `Mod.find` answers from the newest, so going back
to an earlier text makes that text's table the newest again. `fpr_mod_attach`
is as it was (a table that is registered is left alone), which is what QOS
uses for its apps. A slot is 16 bytes for the life of the program, as for
every attached table; `fpr_mod_detach` empties every slot a table holds.

## A project that the first fault already broke

It shows as `publish: committed source identity mismatch` from `fpr publish`
and `cannot be re-checked by this compiler` from `fpr commit`, for one module.
With no publisher running:

1. Find the module's last line in `.fpr/versions.db`, for example
   `view v1.2 b3:678936287cd9c4c835fe45e89fcc0768`, and delete that line.
2. Delete the blob it names, `.fpr/store/b3-678936287cd9c4c835fe45e89fcc0768.fpr`.
3. Remove `.fpr/publication.lock` if it is there. It is no longer read.

The next `fpr commit` or save then compares with the version before it.

## Evidence

On macOS arm64 unless it says otherwise.

- `tests/SaveDuringPublish.hs` (a unit suite, `make unit-tests
  UNIT=SaveDuringPublish`) saves the scratch file at two points inside a
  commit, through a hook and so without timing: after the hash is taken (the
  commit writes nothing, the command exits 1, the publisher's commit runs
  twice and records the new text), and after the check (the store holds the
  text that was hashed, byte for byte, and the save is the next version). The
  same for a dependency that the commit stores. It also covers the watcher's
  rule and what counts as a write of the file. With the stored text, the
  comparison of the two hashes, the publisher's second run or the watcher's
  rule taken out, one at a time, the suite fails with the matching message.
- `tests/sol-checks/publish-reload.sol` needs no browser and no Node, so it
  runs on CI. It publishes a module twice and runs `tests/livereload_back.fpr`,
  which goes back to the first version, forward and back again; stops a
  publisher during its image build and publishes again, past a lock directory
  an older fpr left; starts a second publisher while the first is building;
  kills a publisher outright and publishes again. Against the build before
  this change the first part fails with `reload (view): module already
  attached` and each of the others with the left-over image or the lock.
- `tests/check_live_reload.cjs` has a fourth group, on a live WebSocket: an
  undo, a second save 250 ms after the first, a stop during the image build,
  and a second `fpr watch` in the same project. The build before this change
  fails it at the undo.
- By hand, on two apps, with a second save 150, 250, 350 and 400 ms after the
  first: the page reached the last text each time and every stored source
  matched its hash. In one run, at 150 ms, the save fell inside the commit: the
  publisher said so, committed again, and the page went to the last text. An
  undo was adopted in about 0.4 s (the image exists, so nothing is built). After
  Ctrl-C and after `SIGTERM` during a publication `.fpr` held nothing unfinished
  and the next `fpr watch` served the page.
- On Linux arm64 (Debian bookworm in a container, GHC 9.8.2): the build, the
  unit suite, `publish-reload` and the checks that commit (`commit-pin`,
  `commit-costs`, `repin`, `refusal-streams`, `module-hash-positions`). Linux
  x86-64 is CI's.

## What is left

- `fpr commit` run by hand takes no lock. Do not run it in a project while a
  publisher runs there.
- A publisher that is killed outright (`SIGKILL`) leaves its unfinished image,
  `.fpr/store/*.module-build`: its build finishes writing the file and nobody
  renames it. One killed while it writes a stored source leaves
  `.fpr/store/b3-HASH.fpr.tmp-PID`. Nothing reads those files, and they can be
  deleted.
- A committed version whose image build fails is still tried again in every
  round of the watcher, 100 ms after the last attempt ended, each time with
  `watch: publication refused for NAME; retrying committed version`.
- Inside one check the checker reads the file twice: for its `profile` line,
  then through the loader, whose hash it reports. A file that changes and
  changes back, so that only the first of the two reads saw the other text, is
  checked under that text's `profile` line and nothing notices.
- The watcher tells a save by which file it is, its length and the time of
  its last write. Where the filesystem keeps that time only to the second, a
  text that changes and changes back in place, at the same length and within
  the second of the save before it, still reads as untouched. APFS and ext4
  keep it to a few milliseconds or better.
- An older `fpr` and this one do not keep each other out of a project: one
  uses the directory, the other the kernel's lock.
- The lock was not tried on a network filesystem. Where the filesystem refuses
  it, `fpr publish` says `publish: cannot lock .fpr/publisher.lock` and
  publishes nothing.
