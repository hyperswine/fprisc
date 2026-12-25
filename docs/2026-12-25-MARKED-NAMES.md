# Marked names: a leading `_`

25 December 2026. The pre-1.0 audit's N4 (decided 15 December, Jack): there are no
privacy modifiers and everything is public; a leading `_` marks a name as "not for
use", by convention. This page records the rule as built, which names of `std` and
the prelude now carry the mark, and which were left as API.

## The rule

- A name may begin with **one** `_`, followed by a letter or a digit. After the mark
  it is an ordinary name, and what follows the mark says its kind: `_go` and `_1`
  are values, `_Node` is a type or constructor, `_M` a module alias.
- Alone, `_` is still the wildcard. `f _x = 1.` takes one parameter and `f _ x = 1.`
  two.
- `__x` is refused, and so is `1_000` ("a number is written without `_` between its
  digits"). Before, `1_000` could not be read as the number 1 and a name, because
  no name could start with `_`.
- **Nothing enforces the mark.** Another file may write `M._go`, and a test may call
  a helper directly. The mark is a promise from the author: this name may change or
  go in any release.
- The editor does not suggest a marked name of another module or of the prelude
  until the `_` has been typed. A file's own marked names are suggested as usual.

One function says what a name is (`isTypeName` and `isValueName` in
[Core.Syntax](../compiler/Core/Syntax.hs)); the lexer, the parser, both module
loaders, the path literals and Sol use it. The compiler's own invented names moved
out of the way: `_topN` is now `$topN` and `_pN` is `$pN`, which no program can
write.

## Which names carry the mark

A function of `std/*.fpr` or `core/*.fpr` got the mark when all of this held:

1. another definition in its own file uses it (it is a helper of something);
2. no code in any of the 31 repositories that use FP-RISC names it through its
   module, or, for the prelude, by its bare name;
3. no guide documents it as part of its module;
4. it is not a replacement name of the deprecation table
   ([StdDeprecations](../compiler/StdDeprecations.hs)), and the compiler does not
   write calls to it by name (the codecs' `wireMap`, `wireField`, `wireAt`,
   `wireCon`, and the fused forms `mapFilter`, `filterMapped`, `foldTakeWhile`,
   `mapTakeWhile`, `takeWhileMapped`, `foldZipWith`, `foldRange`, `mapWhere`);
5. it does not read as API (the table below).

**1,882 functions in 80 files** carry the mark now, among them the audit's examples
(`_parseRest`, `_insGo`, `_altGo`). Sol's own prelude
([Sol.Preamble](../sol-vm/Sol/Preamble.hs)) shares some of these helpers and has
more of its own: 30 of them carry the mark too.

`sol/lib` was left as it is. A Sol library's surface is the `Struct` at the end of
its file, so its helpers are already out of reach by name.

### What programs gain

A program cannot define a name that the prelude defines. The prelude's helpers took
146 plain names that way (`strTake`, `wireInt`, `serveTurn`, ...). They are free
again: `names-marked-freed` in the conformance suite defines three of them.

### Unused today, kept as API

These 186 names passed points 1 to 3: nothing outside their file uses them. They
keep their plain names because they read as part of their module's surface (a
variant of a documented function, a constructor of options, a projection of a
record), or by point 4. Each is a choice that can be changed before the freeze.

| Module | Names |
|---|---|
| `core/builtin` | `wireMap`, `wireField` |
| `std/actor` | `sendRetry`, `awaitReply`, `callSureUntil`, `awaitFromUntil` |
| `std/api` | `base`, `get` |
| `std/binary` | `u16le`, `putU16le` |
| `std/browser` | `consoleRemember`, `feedbackOnPointerDown`, `autocompleteOnPointerDown`, `autocompleteReset`, `media`, `mediaWithRetry`, `metricsSummary`, `metricsInitial`, `metricsSent`, `metricsReset`, `metricsFrame`, `noticeAppearance` |
| `std/codata` | `mapStream`, `mapCoList` |
| `std/color` | `hexColorParser` |
| `std/decode` | `number`, `map2`, `map4`, `andMap` |
| `std/file` | `entries`, `matches` |
| `std/fixedmap` | `getOr`, `isEmpty`, `toList` |
| `std/game` | `port`, `reload`, `clock` |
| `std/gameframe` | `runLiveResult`, `runLiveResultWithin`, `runWatchStartedWithin`, `runWatchOwnedWithin`, `runWithResult`, `runWithResultWithin`, `runWithModeWithin`, `run2Result`, `run3Result` |
| `std/geom` | `sub`, `lenSq`, `right`, `bottom`, `isEmpty` |
| `std/glob` | `parseRule`, `matchesRule` |
| `std/http` | `serveOnWith` |
| `std/job` | `wait`, `rows`, `field` |
| `std/journal` | `appendWithin`, `path` |
| `std/jsondoc` | `defaultLimits`, `string` |
| `std/keyedlist` | `empty` |
| `std/keys` | `modShift` |
| `std/kvlog` | `toDevice`, `startingWith`, `path` |
| `std/lens` | `find` |
| `std/list` | `mapWhere`, `mapFilter`, `filterMapped`, `foldTakeWhile`, `mapTakeWhile`, `takeWhileMapped`, `foldZipWith` |
| `std/live` | `notes` |
| `std/log` | `name`, `event` |
| `std/map` | `linStrings`, `linWithCapacity`, `linInsertAll`, `linGetOr`, `linMember`, `linIsEmpty`, `linCapacity`, `linInsertWith`, `linRemove`, `linAlter`, `linUpdate`, `linFold`, `linToList`, `linSortedList`, `linFreeze`, `linThaw` |
| `std/math` | `sign`, `isEven` |
| `std/media` | `on`, `states`, `accepts`, `keys`, `ms`, `stateOf`, `positionOf`, `durationOf`, `renditionOf`, `mutedOf`, `volumeOf`, `captionedOf`, `captionsOf`, `fullscreenOf`, `spinnerOf`, `messageOf`, `clockOf` |
| `std/mqtt` | `configWith` |
| `std/mvu` | `resolve`, `replayWith`, `serviceResolve`, `serviceTurnWith`, `serviceReplayWith` |
| `std/option` | `orElse`, `toList` |
| `std/order` | `fromInt`, `isLess` |
| `std/parse` | `apply`, `lineCol`, `formatError`, `end`, `satisfy`, `takeWhile`, `skipWhile`, `newline`, `map` |
| `std/persistent` | `make` |
| `std/semver` | `versionParser` |
| `std/sha` | `hex` |
| `std/std` | `foldRange`, `clampInt`, `retryN`, `backoffMs`, `pow2` |
| `std/stream` | `readUntil`, `readOn` |
| `std/string` | `isEmpty`, `mapCodes` |
| `std/supervisor` | `child`, `namedWith`, `monitor`, `lookupWithin` |
| `std/tangnano20k/sd` | `capacity` |
| `std/task` | `start` |
| `std/term` | `esc`, `clear`, `hideCursor`, `showCursor`, `altScreen`, `mainScreen`, `moveTo`, `paint`, `driverWith` |
| `std/test` | `report` |
| `std/tls` | `upgradeWith` |
| `std/transport` | `socketValid`, `socketReadNow`, `socketWriteNow`, `socketWaitNow`, `socketNow`, `socketRelease`, `fromHandle`, `adoptWith`, `watchFailure` |
| `std/txn` | `once` |
| `std/typedactor` | `callSome` |
| `std/ui` | `tone` |
| `std/view` | `static`, `cut`, `media`, `cacheFresh`, `cacheManyGo` |
| `std/watch` | `watch` |
| `std/wire` | `bytes`, `wire`, `wireAt`, `wireCon`, `version` |
| `std/ws` | `frame`, `readFrameWith`, `unmask` |

### Used by nothing at all

Seventeen functions are named by no code anywhere, their own file included. They
are neither helpers nor used API, so they were left alone. Remove them or mark
them, as you prefer:

| File | Names |
|---|---|
| `core/builtin.fpr` | `strCmpGo`, `fromTo`, `sumV`, `zipV`, `fstV`, `sndV`, `mapFstV`, `mapSndV` |
| `core/prelude.fpr` | `par2` |
| `std/api.fpr` | `template`, `parameter`, `scheme`, `openapi`, `reference` |
| `std/game.fpr` | `onto` |
| `std/media.fpr` | `playhead` |
| `std/mediajs.fpr` | `md` |

Seven names of Sol's prelude are in the same state (`isLink`, `logTo`, `mailboxAs`,
`wireAnd`, `wireToBool`, `wireToList`, `wireToStr`).

## The compiler finds some helpers by name

Five compiler modules recognise a library function by its name and then check its
shape. They changed in the same commit as the renames, and a later rename has to
change them again:

| Module | Names it looks for |
|---|---|
| [Core.Typed.ListFusion](../compiler/Core/Typed/ListFusion.hs) | the workers `_foldGo`, `_mapGo`, `_filterGo`, `_mapFilterGo`, `_filterMappedGo`, `_mapRangeGo`, `_buildRangeGo`, `_lengthRangeGo`, `_rangeGo`, `_lengthGo`, `_twGo`, `_lengthTakeWhileGo`, `_mapTakeWhileGo`, `_takeWhileMappedGo`, `_zipGo`, `_lengthZipWithGo`, and `reverse` or `_reverse` |
| [Core.Typed.MapLookups](../compiler/Core/Typed/MapLookups.hs) | `_insGo`, `_balance`, `_altGo`, `_getGo`, `_getOrGo`, `_memberGo` |
| [Core.Typed.OwnedMaps](../compiler/Core/Typed/OwnedMaps.hs) | `_balance`, `_node`, `_rotRight`, `_rotLeft`, `_glue`, `_join` |
| [Core.Typed.Pipeline](../compiler/Core/Typed/Pipeline.hs) | `_insGo`, `_pair`, `_glue`, `_join` |
| [Compiler.Compile.Emit](../compiler/Compiler/Compile/Emit.hs) | the module table's readers: `_modResolve`, `_modHas` and eleven more `_mod...` names |

A program's own function called `mapGo` is no longer looked at by these passes. A
module of your own that copies `std/list`'s shape is still fused when its workers
carry the same marked names.

## How it was checked

- The renames were made by a script that asks the compiler's own parser, for each
  definition, which names it binds and which it refers to. After the renames the
  parser was asked again: all 3,530 definitions of the 80 files bind the same
  names and refer to the same things, apart from the mark. One place needed a
  decision by hand (`std/mqtt`'s `step` binds a variable `clean` and also calls
  the function of that name).
- The generated code of 122 sample programs is the same before and after, line for
  line, apart from the names themselves: the mark, the hash of each changed
  module, and the column number inside a generated name. The data differs by 41
  strings: a helper's name that used to share its text with another string now has
  a text of its own.
- All 68 unit suites pass, and four conformance cases hold the rule on both hosts
  (`names-marked`, `names-marked-freed`, `names-marked-twice`,
  `names-marked-digits`). The editor's tests hold the suggestions.

## For other repositories

No repository uses a marked name: that was point 2. Two things to know at the next
compiler move:

- QOS pins library modules by content hash. Every changed module has a new hash,
  so its pins need `fpr repin`, as with any release that touches `std`.
- A branch that edits `std` and was cut before this change will conflict where it
  touches a helper (`tcp-connection-workers` edits two `std` files today).
