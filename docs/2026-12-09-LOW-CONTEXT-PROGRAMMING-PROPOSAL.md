# Pre-v1.0 proposal: low-context functional programming in FP-RISC

Status: proposed · 9 December 2026.

**Proposed v1.0 deliverable:** adopt a short contributor convention and demonstrate it in two places people are likely to learn from: `examples/inventory.fpr` for applications written in FP-RISC, and `compiler/Compile.hs` for the Haskell implementation. Use the effects subsystem as the first test of whether the convention transfers to a third area.

**Low-context programming** means a reader can open a source file with ordinary knowledge of the subject and establish what it owns, what goes in and out, and where to look next. The reference-book analogy gives us a practical standard. A reader opening an encyclopedia at *type inference* can reasonably be expected to know what a type is. They should be able to tell from the page whether this compiler infers types before or after inserting precondition checks. Following a reference should deepen their understanding of a pass they have already identified.

The baseline for this proposal is `hyperswine/fprisc` at `d992545`. The “before” sketches abbreviate that source. The “after” sketches are proposed designs with illustrative names and omitted implementation details. They have not been compiled. [Reviewed revision](https://github.com/hyperswine/fprisc/commit/d992545670eb7a52f75724278763ecb07370d268)

## 1. Give each kind of module a familiar shape

| When I open a… | I should encounter… | The question it should answer locally |
|---|---|---|
| Stateful application | Model and messages, assembled app, update, then feature handlers | “What happens when this message arrives, and when can the user see the result?” |
| Compiler driver | Entry point, operating modes, ordered stages, output boundary | “Which checks does this invocation run, and where can it stop?” |
| Compiler pass | Input and output, entry function, rule or traversal, grouped helpers | “What does this transformation assume, and what does it preserve?” |

Choose names at the scope where someone will encounter them. `update`, `view`, `parse` and `infer` are excellent when the module and types supply their objects. A callback named `accepted` deserves more detail when its type is `[(Name, String)] -> IO ()` and its actual job is to receive the checked public interface. Likewise, a prime is convenient within a three-line transformation. Two primed versions of the root crossing a module boundary deserve names that say which transformations have happened.

Keep intent and consequential history close to the decision. `Frontend.OwnedMapFold` is already a reference pass: its header gives a before-and-after program, explains why ownership permits the rewrite, identifies the phase, and records the observable distinction between map equality and tree shape. `std/mvu.fpr` gives a different good example: the explanation of selective receive tells a maintainer exactly how an update that talks to a service could consume the render worker’s reply. Both comments carry knowledge that is expensive to reconstruct from the implementation. [Owned map fold](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Frontend/OwnedMapFold.hs#L1-L49) · [MVU driver](https://github.com/hyperswine/fprisc/blob/d992545/std/mvu.fpr#L2-L39)

## 2. Inventory app — make a save traceable from the entry file

**Before.** The current app already has a clear organizing idea. A validated change becomes a journal line. Live updates and boot replay use the same interpreter. The difficulty is that a reader must assemble the application from landmarks spread through the file.

```text
examples/inventory.fpr

  84   Msg                       What can arrive from a browser?
 156   apply                     What does a journal line mean?
 185   commit                    Apply a line and queue it for disk.
 245   flush area                Append pending lines, oldest first.
 276   update → step → pMsg       Dispatch, flush, and measure the turn.
 394   save                      Validate a draft and construct the change.
 633   session projection        What may this browser see?
 712   view                      How is that projection rendered?
1053   Live.serveProjectedBody    Here, finally, is the assembled app.
```

There are two particularly valuable details here. `commit` queues the write; `flush` is the durability boundary. And `save` distinguishes an invalid draft from an item deleted during editing: the latter also clears the session’s editing ID. A cleaner-looking rewrite that collapsed those failures into a generic validation error would lose behaviour. [Journal and replay](https://github.com/hyperswine/fprisc/blob/d992545/examples/inventory.fpr#L153-L185) · [Flush and update](https://github.com/hyperswine/fprisc/blob/d992545/examples/inventory.fpr#L224-L303) · [Save handler](https://github.com/hyperswine/fprisc/blob/d992545/examples/inventory.fpr#L394-L414)

**After.** Keep `examples/inventory.fpr` as the file a user runs and the first page a contributor reads. Organize its opening as the message and model declarations, the assembled application, then the update driver. Start with a reorder and a few renames. Extract journal interpretation and session rendering once their dependencies are visible.

```fpr
# One household shares an inventory. Each browser has its own session.
# Every saved change is a journal line. Boot replays those same lines.
# A browser receives the result of an update only after pending writes succeed.

# Msg, Client and the model declarations appear here.

inventoryApp openedLog storePath pageSize cacheSize =
  { init    = boot openedLog storePath,
    update  = update openedLog.journal,
    subs    = subs,
    fields  = Nil,
    codec   = @Msg,
    project = projectSession pageSize cacheSize,
    same    = (fn previous current -> previous == current),
    view    = renderSession cacheSize,
    cache   = (G.cacheEmpty Unit, noRender),
    css     = cssAll }.

update journal event model =
  started = Sys.timeUs Unit;
  (changed, commands) = handleEvent event model;
  handled = Sys.timeUs Unit;
  hasWrites = not (List.isEmpty changed.pend);
  persisted = flushPendingLines journal changed;
  finished = Sys.timeUs Unit;
  (recordUpdateTiming event hasWrites started handled finished persisted, commands).
```

This exposes an important distinction: `projectSession` decides what one browser can see, and `renderSession` draws that projection. The update driver makes it equally clear where persistence sits relative to returning browser commands. `main` can still own configuration, import mode, member-management mode and opening the journal. Its serving branch supplies `inventoryApp` to the existing `Live.serveProjectedBody`. [Current application assembly](https://github.com/hyperswine/fprisc/blob/d992545/examples/inventory.fpr#L1021-L1056)

One level down, give the save handler a shape that preserves the reason for each branch:

```fpr
saveItem model sessionId session =
  case validateItemDraft session.d of
    Err why -> refuse model sessionId why
  | Ok draft -> saveValidatedDraft model sessionId session draft.

saveValidatedDraft model sessionId session draft =
  case session.editing <= 0 of
    True -> addItemFromDraft model sessionId session draft
  | False -> case findItem model.items session.editing of
      Option.None -> refuseDeletedEdit model sessionId session
    | Option.Some previous -> reviseItemFromDraft model sessionId session previous draft.
```

Keep these functions adjacent. The first answers whether the submitted fields are usable. The second answers whether the requested edit still makes sense against the **current** household inventory. `refuseDeletedEdit` owns the editing-ID reset. Both successful paths use the same item-line constructor and the same apply-and-queue operation. The one remaining nested `case` is appropriate: looking up a previous item only makes sense for an edit.

The first two extraction candidates are `examples/inventory/journal.fpr`, owning line interpretation, replay and pending writes, and `examples/inventory/sessionview.fpr`, owning session projection and rendering. Keep the message dispatcher in the entry file. This gives a reader opening at either end a short route back to the app. Migrate the current console and theme checks alongside these moves; both currently rename `main` and append test source to reach definitions in the file. [Console test harness](https://github.com/hyperswine/fprisc/blob/d992545/tests/check_inventory_console.cjs#L52) · [Theme test harness](https://github.com/hyperswine/fprisc/blob/d992545/tests/check_theme_autocomplete.cjs#L98)

## 3. Compiler driver — make phase order executable documentation

**Before.** `compileWithReport` starts at line 101. Profile resolution, root rewrites and import loading are visible near the top. Much of the remaining compilation sits inside the successful `LoadResult` branch. A reader following check-only mode must continue past type inference, typed Core, safety, specialization and resource analysis to find the final emission guard. The shape below abbreviates that control flow. [Driver entry and loading](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L101-L246) · [Type inference and safety](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L452-L505) · [Interface and emission](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L680-L750)

```haskell
compileWithReport opts0 accepted report = do
  -- Validate invocation, parse root, resolve profile, load prelude.
  -- Apply eligible root rewrites.
  lr <- timed "load-imports" (loadProgram preludeTops inp rootTopsLoaded)
  case lr of
    Left e -> ...
    Right (LoadResult tops0RL exports notes units0L root0L ...) -> do
      -- Layer gate, surface checks and rewrites, effects, preconditions.
      -- Inference, typed Core, safety, specialization, resource checks.
      ...
      accepted ...
      Editor.types report notes
      unless checkOnly $ emitNative EmitInputs { ... }
```

**After.** Keep the present public entry point and existing pass implementations. Give the normal compilation path its own driver, immediately below the mode dispatch. The proposed names describe milestones a compiler reader can recognize.

```haskell
compileWithReport arguments publishCheckedInterface report = do
  invocation <- validateInvocation arguments
  case invocation of
    StdCheck sourceFile -> runStdProofCheck sourceFile
    Compile request     -> compileProgram request publishCheckedInterface report

compileProgram request publishCheckedInterface report = do
  root    <- readRootAndPrelude request report
  imports <- loadImports request report (rewriteRootForProfile request root)

  -- An unused import is still subject to its profile's layer rules.
  checkImportLayers request (importGraph imports)

  surface <- expandAndCheckSurface request report imports
  typed   <- inferTypesAndBuildTypedCore request report surface
  checked <- checkSafetyAndResourceBounds request report surface typed

  publishCheckedInterface (publicInterface checked)
  reportEditorInformation request report checked

  case requestedOutput request of
    CheckOnly         -> pure ()
    Native outputFile -> emitNative (nativeInputs outputFile checked)
```

Two details determine whether that sketch actually earns its names. First, `expandAndCheckSurface` needs a readable driver of its own: resolve paths and expand declarations, check and lower effects, then insert precondition checks. The compiler infers types **after** insertion so generated checks receive the same treatment as source expressions. Second, `checkSafetyAndResourceBounds` must show the existing intervening specialization and whole-program analyses in their current order. If that name hides too much once extracted, expose those stages directly in `compileProgram`. Each stage should do enough coherent work to justify opening its definition. [Surface processing through inference](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L260-L461) · [Safety through resource analysis](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L495-L690)

Use types where they save the reader a lookup. `CompileArguments` describes what the caller supplied. A proposed `CompileRequest` describes an invocation whose flags and file arguments have passed validation. A proposed `CheckedProgram` should expose the facts its consumers need, including the interface and emission inputs. Build those records from actual producer-consumer boundaries during extraction. In particular, inspect the producers of `eiRoot'` and `eiRoot''` before naming either field. Putting the current locals into one larger environment would leave the reader with the same reconstruction work. [Current emission inputs](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Compile.hs#L712-L750)

## 4. Land it in reviewable phases

| Priority | Change | Acceptance evidence |
|---|---|---|
| **P0 · Inventory reference app** | Reorder the entry file, name the app assembly, clarify the save and flush paths, then extract journal and session-view code in separate changes. | Trace a valid save, an edit of a deleted item, and an append failure. Replay a journal containing historical entries. Verify that two sessions receive their own projections and that existing console and theme checks still exercise the assembled app. |
| **P0 · Compiler reference driver** | Extract root preparation and import loading first. Extract shared checking and reporting next. Review a driver-only diff after each move so phase reordering is visible. | Compare check-only, editor JSON, library-interface and native invocations on the same fixtures. Include an unused forbidden import and a failed declared resource bound. Check diagnostic order, exit status, interface contents and native output where applicable. |
| **P1 · Publish the convention** | Add a short contributor page linking to the two landed examples and `Frontend.OwnedMapFold`. Include one annotated module per archetype and a source-tree map that points to the real entry functions. | A contributor can answer the walkthrough questions below using the tree and the source. Revise any name or boundary that requires an oral explanation. |
| **P1 · Apply it to effects** | Keep the `Effects` import surface. Extract report formatting first, then contract inference together with the explanations of inferred obligations. Schedule handler lowering separately because its argument ordering, forwarding and cleanup rules warrant their own review. | Starting at `Effects`, locate where an obligation is inferred, explained and lowered. Verify existing diagnostics and handler behaviour after each extraction. [Checker and inference](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Effects.hs#L324-L390) · [Lowering contracts](https://github.com/hyperswine/fprisc/blob/d992545/compiler/Effects.hs#L20-L35) |

**The v1.0 acceptance test is a cold read from two directions.** Give a contributor `examples/inventory.fpr` and ask, “If a save reaches memory but the disk append fails, can the browser see success? Show me where that is decided.” Then start them in the middle of the compiler, at precondition insertion, and ask, “Who typechecks the generated expression, and does an editor check still enforce a declared resource bound?” The first exercise tests whether the driver tells the story. The second tests the stronger reference-book property: whether someone opening the code halfway through can recover their bearings.
