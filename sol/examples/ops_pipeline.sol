# sol/examples/ops_pipeline.sol -- End-to-end operational pipeline example
# (docs/2026-12-02-EFFECTS-PROPOSAL.md, §18 & §27).
#
# Demonstrates:
#   - Managed workspace provisioning (`with managed (Ops.tempWorkspace ...)`)
#   - Explicit commit stages (`stage "Generate RTL"`, `stage "Synthesis"`, `stage "Publish"`)
#   - Recoverable policy handlers (`Ops.ProcessFailure` seed retry, `Ops.FileConflict`)
#   - Effectful higher-order traversal (`std/effect` `E.traverse`)
#   - Introspection & tooling:
#       ./fpr sol --requirements sol/examples/ops_pipeline.sol
#       ./fpr sol --effects      sol/examples/ops_pipeline.sol
#       ./fpr sol --plan         sol/examples/ops_pipeline.sol
#       ./fpr sol --check        sol/examples/ops_pipeline.sol
#       ./fpr sol --trace        sol/examples/ops_pipeline.sol
#       ./fpr sol                sol/examples/ops_pipeline.sol

profile sol, effects.
Ops = use "sol/lib/ops".
P = use "sol/lib/proc".
E = use "std/effect".

TargetBoard = Coeffect String.

emitModule : String -> Result String String
  | coeffect Ops.Workspace, TargetBoard
  | effect Ops.FileRead, Ops.FileWrite, Ops.FileConflict, Ops.Warning.
emitModule modName =
  board = get TargetBoard;
  outPath = Ops.workspacePath "{modName}.v";
  perform Ops.Warning.report "emitting {modName} for {board}";
  case Ops.writeChecked outPath "module {modName}; endmodule\n" True of
    Ok _ -> Ok outPath
  | Err e -> Err e.

synthesiseDesign : String -> Result ProcessResult String
  | effect Ops.Process, Ops.ProcessFailure.
synthesiseDesign rtlPath =
  Ops.runWithRetry 3 (P.spec ["nextpnr-himbaechel", "--seed", "1", rtlPath]).

> stage "Generate RTL" {
    r = with "tangnano20k" as TargetBoard in {
      with managed (Ops.dryRunWorkspace "/virtual/hdl-ws") as Ops.Workspace in {
        handle
            Ops.FileRead.readText p -> Ops.fixtureRead [] p
          | Ops.FileRead.exists p -> Ops.fixtureExists [] p
          | Ops.FileWrite.writeText p s -> Ops.dryRunWrite p s
          | Ops.FileWrite.remove p -> Ops.dryRunRemove p
          | Ops.FileConflict.resolve info -> Ops.defaultConflictPolicy info
          | Ops.Warning.report msg -> Ops.ignoreWarning msg
        in {
          E.traverse emitModule ["top", "uart"]
        }
      }
    };
    print "rtl:{r}"
  }.

> stage "Synthesis" {
    r = handle
        Ops.Process.run (ProcessSpec argv _ _ _ _) ->
          (case argv of
            "nextpnr-himbaechel" :: "--seed" :: "1" :: _ -> Ok (ProcessResult 1 "" "timing miss on seed 1")
          | "nextpnr-himbaechel" :: "--seed" :: "2" :: _ -> Ok (ProcessResult 0 "routed 27MHz" "")
          | _ -> Err "unexpected tool")
      | Ops.ProcessFailure.resolve info ->
          if info.attempt < 3 then Ops.RetryWith (P.spec ["nextpnr-himbaechel", "--seed", "2", "/virtual/hdl-ws/top.v"])
          else Ops.Abandon
    in {
      synthesiseDesign "/virtual/hdl-ws/top.v"
    };
    print "synth:{r}"
  }.

> stage "Publish" {
    print "publish:ok"
  }.
