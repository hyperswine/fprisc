# Unified MVU compatibility candidate, 17 December 2026

Use the local branch `mvu-compat-17` in all three repositories. This
FP-RISC build pairs with QOS `1a86bbd` (GUI shell `9eabc46`) and Terra II
`23b1349`. Build from matching sources. The compiler code generation
revision is 316. No SDK or compiler release has been published.

## During the compatibility release

The pure builtin contract lives in `std/mvucore`. Use that module for
`App`, `Cmd`, `Sub`, `run`, `step`, `play`, `turn` and `replay`. Game,
Term and Live own their scheduling and effects. Existing clients of the
actor frame protocol can continue importing `std/mvu`.

- Keep the existing game configuration. Use a named subscription function
  returning `Mvu.SubBatch` and unpack the app before starting a frame worker.
- Replace `TermApp.run` with `Mvu.run Term.driver` or `Term.driverWith`.
  The old module adapts its events and commands to the same terminal loop.
- Replace `Live.serveProjectedBody` with a driver built using
  `Live.projected cfg body ready spec` and `Live.application spec`. For
  routes use `Live.routed` or `Live.withStatus`. Serving adapters share
  the driver and pass only the presentation fields to it.

## Next release

After a release with the adapters and upgrades of separate consumers
including Inventory and Logbook, use the `mvu-drivers-17` stage across
all three repositories. Move frame imports to `std/gameframe` first,
then change pure `std/mvucore` imports to `std/mvu`. The terminal adapter
and Live serving shims are absent from that stage. Publish the matching
GUI shell revision before distributing the new QOS gitlink.

## Local verification

- `fpr sol tests/sol-checks/mvu-drivers.sol` passed the shared headless,
  Game, terminal and Live counter. The compatibility fixtures also
  displayed counts 0 through 4 in a pseudo-terminal and recorded three
  Pulse messages via the legacy projected Live API.
- The direct-call regression suite passed. A cold QA64 Dungeon build
  passed the QOS dispatch audit for initialization, update, subscriptions
  and view. The scripted Portable trace matched the original byte for byte.
- All 200 top-level QOS tests passed QA64 compile checks. Terra II passed
  QA64 and a64mac entry checks. These are compilation results. The full
  headless Terra II trace comparison is recorded on the M4 branch.
- Inventory, Logbook, Media, POS1 and Signkey passed native compile checks.
  The trust-disabled sweep found no hidden unsafety across 88 modules.
  The proof checker passed 75 of 86 with the 11 known failures.
- All 70 standard library goldens passed. The layer gate reported zero failures.
