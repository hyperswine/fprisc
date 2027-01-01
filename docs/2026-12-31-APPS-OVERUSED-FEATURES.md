# FP-RISC apps: overused features, 31 December 2026

Original read-only static audit of the same 16 app repos, after pulling them and fprisc main (5df5fb38). No builds, commits, pushes or PRs.

## Review scope

See the [implementation and matched reruns](2027-01-01-APPS-AUDIT-FOLLOWUP.md) for the working-tree changes, regression results and limits. The original counts and timings below refer to the December snapshots.

The ranking is a static triage order. Counts include examples, tests and design tools. They do not establish runtime cost. At Terra II `59c0ea5`, 113 of 211 list-index matches were under src, including 78 in savecodec.fpr. Validate missing fields there first. Measure concurrent session counts before replacing video session lists. For PCB tidy, indexing alone leaves whole-board obstacle scans.

A shared image cache must preserve direct HTTP errors and removal checks even when the gallery retains its previous snapshot.

## Short answer

The first pattern to investigate is **lists used where maps, sets or vectors fit better**, especially in the PCB tidy pass, video-platform sessions and search loops. Next are **strings and integers used as enums and optional values**, above all in Terra II and the two media servers, followed by hand-written list recursion and custom helpers that duplicate std. Errors, `unsafe` and polling matter in specific places. Actors, environment variables, external processes and persistent vectors are not generally overused.

## Ranked findings

Counts are per pattern; exact regexes are below. `std/`, `core/`, `docs/` and `compiler/` paths refer to fprisc main.

| # | Pattern | Stood in for | Better feature today | Apps and counts | Examples | Verdict |
|---|---|---|---|---|---|---|
| 1 | Repeated list indexing and positional updates | Vectors / indexed arrays | `Vector 1`, written by `Vector.Lin.*` (`core/prelude.fpr:21-23`); shared reads: `std/vector.fpr:18`; sequential passes: `List.indexedMap` (`std/list.fpr:141`) | **227** `list_index` — terra-ii 205, pcb-planner 10, hdl 1, video 2, guishell 5, elfqar 3, dungeon 1 | `pcb-planner/src/tidy.fpr:538-539`, `:545`: each edit walks the track list; `terra-ii/src/savecodec.fpr:73-76` | **Potential cost** in nested loops. Measure before changing representation. Terra II mostly decodes short saved records; silently defaulting missing fields to zero matters more there. |
| 2 | Lists searched by key | Maps | `SortedMap.fromList`, `get`, `alter` (`std/sortedmap.fpr:35`, `:88`, `:202`); hashed `Map.insert` (`std/map.fpr:190`) | **117** `key_find` — pcb-planner 58, hdl 2, video 25, image 6, printer 10, newstorygame 3, qrepo 5, pos1 5, inventory 3<br>**240** `string_pairs` — terra-ii 3, pcb-planner 27, hdl 76, video 70, image 41, printer 1, newstorygame 3, qrepo 7, guishell 11, pos1 1 | `fpr-video-platform/src/app.fpr:157-161`: sessions found and replaced by scanning; `pcb-planner/src/parts.fpr:124`; `hdl/boards/tangnano20k/spectre32/system.fpr:63` | **Potential cost** for growing collections such as server sessions. One lookup in a small constant table is fine. |
| 3 | List membership and deduplication | Sets | `SortedMap.member`, `insert`, `remove` (`std/sortedmap.fpr:108`, `:158`, `:171`); main has no separate std/set module | **216** `member` — terra-ii 77, pcb-planner 74, video 17, image 20, printer 18, newstorygame 2, qrepo 5, elfqar 2, inventory 1<br>**62** `unique` — terra-ii 13, pcb-planner 29, hdl 4, video 3, image 4, printer 4, inventory 5 | `newstorygame/src/navigation.fpr:63-66`: growing visited set; `pcb-planner/src/designs/ecp5dsp.fpr:377`; `hdl/src/ir.fpr:175` | **Performance problem** inside searches. `std/list.fpr:380` documents `unique` as quadratic. Literal sets such as `terra-ii/src/actionpolicy.fpr:171` are fine. |
| 4 | Rebuilding maps | Compiled simulation state | Reuse a name-to-slot index and clear validity each cycle. Merging old input values risks accepting missing signals or reversing first-binding precedence. | **6** `hdl_nameMap` — hdl 6<br>**31** `map_exports` — image 16, printer 3, qrepo 12 | `hdl/src/sim.fpr:28-31`, `:206-207`: rebuilds input and register maps every cycle; `qrepo/merge.fpr:35`: builds a map only to combine keys | Measure separately. The earlier HDL profile identified readVal, not map construction, as its largest entry. |
| 5 | Strings as status, kind, mode or role | Variants | `Type` variants, as in `terra-ii/src/model.fpr:42`; decode external values once with `Json.decode` (`std/json.fpr:465`) | **111** `string_cmp` — terra-ii 11, pcb-planner 35, video 41, image 7, printer 4, qrepo 11, guishell 1, elfqar 1<br>**19** `string_decl` — pcb-planner 2, video 10, image 2, printer 1, qrepo 4 | `fpr-image-platform/src/log.fpr:88`, `:183-195`: trust roles; `fpr-video-platform/src/app.fpr:195`; `pcb-planner/src/symbol.fpr:29` | **Correctness problem.** Typos and missed cases are not checked, including where the image platform decides upload permission. |
| 6 | Integer flags, numeric codes and -1 | Bool, variants, Option | `Option.map`, `andThen` (`std/option.fpr:14`, `:18`), `Bool`, variants | **101** `int_flag` — terra-ii 82, printer 3, guishell 10, pos1 6<br>**15** `sentinel_cmp` — terra-ii 5, pcb-planner 6, qrepo 1, guishell 3 | `terra-ii/src/model.fpr:24-31`: screen codes; `:51`: animation codes explained only in a comment; `hdl/src/sim.fpr:40`: width 0 means missing; `fpr-video-platform/src/app.fpr:153` | **Correctness and readability problem.** Terra II stores many of these in saves; use typed values internally and preserve the encoding in the codec. Compact simulation and routing arrays are more defensible. |
| 7 | Hand-written list recursion | Standard list combinators | `List.map`, `filterMap`, `fold`, `sum` (`std/list.fpr:104`, `:172`, `:184`, `:193`) | **387** `rec_list` — terra-ii 107, pcb-planner 35, hdl 81, image 3, printer 4, newstorygame 54, grapher 4, qrepo 26, guishell 39, dungeon 30, pos1 2, inventory 2 | `hdl/boards/artys7.fpr:68` → `filterMap`; `newstorygame/src/game.fpr:102` → `map`; `grapher/cli/features.fpr:29` → `sum` | **Readability and consistency problem.** Fusion is built around std/list pipelines (`compiler/Core/Typed/ListFusion.hs:343-351`); the runtime cost of these loops was not measured. Tree walks and unusual parsers can stay recursive. |
| 8 | Custom helpers duplicating std | Builtins and std | `List.length`, `reverse`, `append` (`std/list.fpr:75`, `:89`, `:95`); `String.join`, `lines`, `startsWith` (`std/string.fpr:34`, `:73`, `:142`); `Encoding.hex` (`std/encoding.fpr:27`) | **22** `wrapper` — terra-ii 8, hdl 2, newstorygame 1, guishell 3, dungeon 5, pos1 2, logbook 1<br>**20** `core_calls` — terra-ii 19, dungeon 1 | `terra-ii/native/mods/coreutil.fpr:17-19`, `:75-79`; `qos-guishell/src/guishell.fpr:49-52`; `elfqar/elf.fpr:28` | **Maintenance problem.** Worth removing plain duplicates. `coreutil` came from QOS and is used by Terra II and Dungeon; check their separately compiled modules when replacing it. |
| 9 | `unsafe` recursion | Recursion with a proven termination measure | Measured or refined parameters (`std/string.fpr:149`), or std loops; see `docs/SEMANTICS.md:178-188` | **92** `unsafe_sig` — hdl 41, printer 1, newstorygame 9, guishell 16, dungeon 21, mcmod 4<br>**21** `unsafe_header` — terra-ii 3, printer 6, newstorygame 3, qrepo 4, guishell 2, dungeon 3 | `printer/src/printer-host.fpr:46-47`: finite scan marked unsafe; `newstorygame/src/world.fpr:227`, `:231` | **Weakens verification.** These markers mainly identify recursion without a measure, rather than a missing safe std API. Blanket file headers are the least precise. Unbounded server and receive loops are legitimate. |
| 10 | Manual index loops and index ranges | Iteration combinators | `List.foldRange`, `mapRange`, `indexedMap` (`std/list.fpr:36`, `:54`, `:141`); `String.codes` (`std/string.fpr:248`) | **188** `rec_index` — terra-ii 64, pcb-planner 29, hdl 42, image 13, printer 3, newstorygame 7, grapher 2, qrepo 9, guishell 4, dungeon 3, pos1 4, inventory 4, mcmod 4<br>**19** `range_start0` — pcb-planner 3, hdl 3, video 5, printer 4, qrepo 2, elfqar 2 | `fpr-image-platform/src/app.fpr:797`: reimplements a range; `printer/src/printer-host.fpr:46-49`; `fpr-video-platform/src/ingest.fpr:429` | **Minor to moderate.** Standard iteration removes index arithmetic and temporary range lists. Heaps, binary searches and firmware polling are justified exceptions. |
| 11 | Stopping instead of returning an error | `Result` / `Option` | `Result.mapError`, `andThen`, `collect` (`std/result.fpr:16`, `:20`, `:59`); `String.toInt`, `String.get` (`std/string.fpr:285`, `:168`) | **207** `error` — terra-ii 125, hdl 41, video 7, image 4, printer 8, qrepo 5, guishell 10, pos1 1, inventory 3, logbook 3<br>**86** `err_panic` — terra-ii 25, hdl 21, video 12, image 5, printer 7, grapher 2, qrepo 1, guishell 11, pos1 1, inventory 1<br>**5** `parseInt` — printer 5<br>**0** `unwrap` | `qos-guishell/native/main.fpr:59`: file read failure stops execution; `terra-ii/src/cardart.fpr:107`; `terra-ii/training/targetprobe.fpr:12` | **Problem for external input and runtime I/O.** Fine at startup, in tests and for impossible internal states. The printer checks its digits before calling `parseInt` (`printer/src/printer-dashboard/care.fpr:32`). |
| 12 | Appending one element to the end | Cons accumulator or queue | Cons followed by `List.reverse` (`std/list.fpr:89`); `List.concatMap` (`std/list.fpr:179`) | **175** `snoc` — terra-ii 48, hdl 82, video 16, image 8, printer 6, newstorygame 1, grapher 2, qrepo 2, guishell 3, elfqar 1, dungeon 4, inventory 2<br>**9** `snoc_acc` — terra-ii 2, hdl 6, video 1 | `hdl/src/ir.fpr:175`; `terra-ii/src/save.fpr:85`; `grapher/native/main.fpr:42` | **Only a problem when repeated** in a loop or on a growing queue. A single append to a UI tree or command batch is fine. |
| 13 | Sleeping between I/O attempts | Readiness notifications and mailboxes | `Poller.start`, `awaitResult`, `awaitWritable` (`std/poller.fpr:78`, `:257`, `:261`); `Clock.receiveWithin` (`std/clock.fpr:81`) | **20** `sleep` — terra-ii 3, printer 12, qrepo 1, guishell 4 | `printer/src/printer-dashboard/gateway.fpr:113`, `:125`; `qos-guishell/native/main.fpr:51`; video also rescans on a timer (`fpr-video-platform/src/app.fpr:146`, `:499`) | **Problem for busy hosted services**, mainly the printer: extra latency and wakeups. Frame pacing is reasonable. Cached or write-triggered video metadata would help more than changing that timer. |
| 14 | Long primitive tuples | Named records | `Record { ... }`, as in `pcb-planner/src/symbol.fpr:29` | **34** `tuple4` — terra-ii 3, pcb-planner 18, hdl 1, video 8, newstorygame 4 | `fpr-video-platform/src/app.fpr:135`; `hdl/src/optimise.fpr:118`; `fpr-video-platform/tests/abr.fpr:76-77`: six integers explained by a comment | **Readability problem** across module boundaries, especially when several fields have the same type. Coordinates, colours and local pairs are fine. |
| 15 | Delimited text as structured data | Typed data or a typed codec | `Json.encode`/`decode` (`std/json.fpr:462`, `:465`); `Wire.pickle`/`unpickle` (`std/wire.fpr:408`, `:412`) | **16** `split` — terra-ii 3, pcb-planner 2, video 3, image 3, printer 1, grapher 1, qrepo 1, inventory 1, logbook 1<br>**1** `roundtrip` — grapher 1 | `terra-ii/src/savecodec.fpr:155`: silently drops malformed rows; `qrepo/qr.fpr:665`; `printer/src/printer-dashboard/printeralertcodes.fpr:16`: substring test as set membership | **Mostly fine.** Much of this parses external HTTP, HLS and OCR text. Legacy saves need compatibility readers. The only direct parse-of-render match is a Grapher round-trip test. |
| 16 | Comments describing input requirements | Preconditions / refinements | Inline refinements (`std/string.fpr:149`); named refinements already exist, e.g. `hdl/src/bits.fpr:7`, `printer/src/printers.fpr:50` | **28** `comment_contract` — terra-ii 4, pcb-planner 10, hdl 3, video 2, image 5, printer 1, guishell 1, elfqar 1, pos1 1<br>Existing refinements: **38** `refine` — terra-ii 11, pcb-planner 3, hdl 2, printer 11, grapher 2, pos1 5, inventory 4 | `hdl/components/uart.fpr:5`: `clkDiv` must be >= 2; `terra-ii/src/publicfeatures.fpr:97`; `pcb-planner/src/values.fpr:40` | **Minor.** Most matching comments describe general system requirements, not function preconditions. Add refinements at component boundaries. |
| 17 | Hand-written JSON | Standard JSON encoder and parser | `Json.object`, `render`, `parse` (`std/json.fpr:136`, `:146`, `:198`) | **142** `json_keys` — pcb-planner 35, video 74, newstorygame 33<br>**0** `html` | `pcb-planner/src/kicadpcb.fpr:252-288`, including an interpolated design name at `:288`; `fpr-video-platform/src/app.fpr:602-603`: dispatches on JSON text prefixes | **Minor and localized.** Many matches are tests or diagnostics. The KiCad filename would be safer through the encoder. The HTML pattern found no interpolated raw HTML. |
| 18 | Repeated string concatenation; boolean `case` | Single joins; `if` and boolean operators | `String.join`, `concat` (`std/string.fpr:34`, `:37`); built-in `if`, `and`, `or` | **6** `string_concat_acc` — terra-ii 3, video 1, image 1, elfqar 1<br>**32** `bool_case` — terra-ii 4, printer 1, pos1 27 | `terra-ii/native/mods/coreutil.fpr:128`; `elfqar/elf.fpr:28`; `pos1/src/pos1.fpr:475` | **Minor or style only.** |
| 19 | Environment-based configuration | Central configuration | `Config.load` (`std/config.fpr:29`) and a passed config record; coeffects via `std/effect.fpr:20` | **9** `env_all` — terra-ii 1, video 1, printer 2, pos1 2, inventory 1, logbook 2<br>**0** `coeffect` | `pos1/src/pos1.fpr:686`; `printer/src/printer-telemetry.fpr:75`; `terra-ii/native/mods/gamerun.fpr:64` | **Not overused.** Mostly startup and debug reads. Coeffects are opt-in and unnecessary for this scale. |
| 20 | External processes | Specialized tools | `Proc.spawn`, `run` (`std/proc.fpr:31`, `:34`) | **9** `proc` — video 4, image 3, qrepo 2 | `fpr-image-platform/src/main.fpr:304` (sips), `:517` (tar); `fpr-video-platform/src/app.fpr:481-482`: detached worker launched through `/bin/sh` | **Mostly justified.** These calls run media tools, OCR, archives and other programs, not hashing or JSON. `std/proc` returns only after the child exits, which explains the video platform's shell workaround. |
| 21 | Actors | Plain functions | Plain functions for pure work; `std/typedactor` for concurrent state | **26** `actor_calls` — terra-ii 2, video 2, printer 12, grapher 1, guishell 9 | `grapher/cli/features.fpr:46-60`: wraps a pure translation, as a test of actor messaging; `printer/src/printer-dashboard/sessionauth.fpr:83-89`: serializes session access | **Not overused** in the inspected code. In the reverse direction, the image platform reloads its catalogue for direct requests (`fpr-image-platform/src/http_handlers.fpr:152`, `:312`) instead of sharing a cached verified copy. |
| 22 | Persistent vectors | Shared immutable snapshots | Persistent vectors for shared reads; `Vector.Lin.*` for single-owner updates (`core/prelude.fpr:21-28`) | **6** `vec_persist` — pcb-planner 6<br>**0** `persistent_write`<br>**94** `vec_lin` — terra-ii 35, pcb-planner 43, hdl 9, qrepo 7 | `pcb-planner/src/occ.fpr:184-219`, `:345-349`: reads frozen occupancy snapshots | **Justified.** No direct persistent vector writes were found. The inspected linear uses, such as Terra II shuffling (`terra-ii/src/cards.fpr:239-252`) and HDL simulation, update their vectors in place. |

## Uses that look suspicious but are justified

- **Frozen PCB snapshots**, as in row 22. Converting these to linear vectors would prevent sharing.
- **Linear vectors generally.** The inspected uses are in routing, simulation and shuffling.
- **External formats and legacy saves.** HTTP headers, HLS playlists, OCR output and Terra II's versioned saves dictate their text formats.
- **Firmware and long-running loops.** HDL firmware polls hardware; server loops do not terminate, so `unsafe` on those individual loops is appropriate.

## Counting method and exact patterns

Scope: all git-tracked `.fpr` files in the 16 repos, including tests, designs and examples. Sol scripts were not counted. In the table, video = fpr-video-platform, image = fpr-image-platform, guishell = qos-guishell.

Main counts: `python3 /tmp/fprapps/work/reportcounts.py`, which runs `rg -n --pcre2` on each app's tracked files and counts matches per line, skipping lines whose first non-space character is `#`. Comment and recursion counts come from `/tmp/fprapps/work/finalcount.py` and `/tmp/fprapps/work/struct2.py`; the actor and HDL name-map counts were collected with the same rg method by this report's assembly script.

Exact patterns:

```
list_index = \b(L|List)\.(get|getWithDefault|setAt)\b
key_find = \b(L|List)\.find\s+\(fn\b[^\n]*==
string_pairs = \bList\s+\(String,\s*[^()\n]+\)
member = \b(L|List)\.member\b
unique = \b(L|List)\.unique\b
map_exports = \b(M|Map|SM|SortedMap)\.(toList|keys|values|entries)\b
string_cmp = (?<![A-Za-z0-9_])(?:[A-Za-z_][A-Za-z0-9_]*\.)?(status|state|kind|mode|phase|screen|role|type)\s*(==|!=)\s*"[^"]*"
string_decl = (?<=[{, ])(status|state|kind|mode|phase|screen|role)\s*:\s*String\s*(?=[,}])
int_flag = (?<![A-Za-z0-9_])(?:[A-Za-z_][A-Za-z0-9_]*\.)?(dead|alive|ready|active|enabled|disabled|done|visible|hidden|selected|retired|voided|cripple|hide)\s*(==|!=)\s*[01]\b
sentinel_cmp = (==|!=)\s*\(?0\s*-\s*1\b
wrapper = ^[a-z][A-Za-z0-9_]*(\s+[a-z][A-Za-z0-9_]*)+\s*=\s*(L|List|S|Str|String|M|Math|Int|O|Option)\.(length|len|get|getWithDefault|setAt|removeAt|member|reverse|append|concat|map|filter|fold|find|unique|take|drop|splitAt|min|max|clamp|abs|first|last|head|tail|join|split|trim|lines|startsWith|endsWith)(\s+[A-Za-z0-9_\"]+)*\s*\.\s*$
core_calls = \bCore\.(and2|or2|not1|strEq|startsWith|lines|listAppend|listLen|concat|joinWith|revS)\b
unsafe_sig = :\s*unsafe\b
unsafe_header = ^unsafe\s+(base|extbase|module|program|builtin)\b
range_start0 = \b(L|List)\.range\s+0\s+\(?.*(String\.len|L\.length|List\.len|List\.length|Vector\.len)
error = (?<![A-Za-z0-9_.])error\s+"
err_panic = (?<![A-Za-z0-9_.])Err\s+(_|[a-z][A-Za-z0-9_]*)\s*->\s*error\b
parseInt = (?<![A-Za-z0-9_.])parseInt\b
unwrap = \b[A-Z][A-Za-z]*\.unwrap[A-Za-z]*\b
snoc = [A-Za-z0-9_)\]]\s*\+\s*\[|\b(L|List)\.append\s+[A-Za-z_][A-Za-z0-9_.]*\s+\[
snoc_acc = \b(acc|out|res|result|seen|ordered)\s*\+\s*\[|\b(L|List)\.append\s+(acc|out|res|result|seen)\s+\[
sleep = (?<![A-Za-z0-9_.])[A-Z][A-Za-z]*\.sleep(Ms|Us)\b
tuple4 = \((?:Int|String|Bool|F64|F32|I32|I64)(?:\s*,\s*(?:Int|String|Bool|F64|F32|I32|I64)){3,}\)
split = \b[A-Z][A-Za-z]*\.split\s+\"(\||[,;:]|\\t)\"
roundtrip = \.(parse|decode)\s+\(?\s*[A-Z][A-Za-z0-9_]*\.(render|encode|toString|pretty)\b
comment_contract = #.*\b(must be|must not|assumes|assuming|requires that|precondition|caller must|guaranteed to|never empty|non-empty|not found returns|returns -1|means none|-1 (if|when|means))\b
refine = \(\s*[a-z][A-Za-z0-9_]*\s*:\s*[A-Z][A-Za-z0-9_]*\s*\|[^()\n]*(>=|<=|>|<|==|!=)
json_keys = \\\"[A-Za-z0-9_-]+\\\"[ ]*:
html = <(div|span|p|script|html|body|a|li|td|button)[ >][^\"\n]*\{[A-Za-z]
string_concat_acc = \bString\.cat\s+(acc|cur|out)\b|\b(acc|out)\s*\+\s*\"
bool_case = \bTrue\s*->.*\|.*\bFalse\s*->|\bFalse\s*->.*\|.*\bTrue\s*->
env_all = (?<![.\w])[A-Z][A-Za-z0-9_]*\.(env|envOr|getEnv|getenv)\b
coeffect = \|\s*coeffect\b|\bcoeffect\s+[a-z]
proc = \bProc\.(run|runNow|spawn|inheritNow)\b
actor_calls = \bTA\.startWith\b|\b(A|AC|Actor|TypedActor)\.(spawn|spawnWith|spawnLinked)\b|(?<![A-Za-z0-9_.])spawn\s+\(
vec_persist = \bVector\.(get|set)\b
persistent_write = \bVector\.(set|push)\b
vec_lin = \bVector\.Lin\.[A-Za-z]+\b
```

- `rec_list`: top-level functions that appear to call themselves and contain both `::` and `Nil` or `[]`.
- `rec_index`: other self-recursive top-level functions with a self-call on a line containing `+ 1` or `- 1`.
- `hdl_nameMap`: occurrences of `\bnameMap\b` in `hdl/src/sim.fpr`, including its declaration and definition.

## Caveats

- These are **candidate counts**, not a list of changes that should all be made. Rows overlap, so totals should not be added together.
- List patterns cover only `L.` and `List.`. Every recorded top-level import of the list module uses one of those two names.
- `string_pairs` includes ordinary data such as HTTP headers; `wrapper` includes some reasonable specializations; `snoc` includes one-off appends; `json_keys` counts each JSON key, including test fixtures; `sleep` includes one function declaration in Terra II; `map_exports` counts exports of map contents and does not by itself show a rebuild.
- Matches are single-line. Trailing comments and text inside string literals can still match. The recursion scan only groups top-level definitions and can miss local loops or misclassify functions.
- Most apps are pinned to fprisc 0.24.0. Some recommended behavior exists only on current main, and the previous audit found several apps that do not yet compile on main.
