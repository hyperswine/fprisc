# Intent: exercise the real RV32 linker gate. The IR tests run the pass
# directly and would still pass if the driver skipped it on 32-bit targets.
H = use "helpers".
check root work mode flags =
  file = "{work}/{mode}.s";
  compiler = H.envOr "FPRC" "{root}/fpr";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")] + flags;
  ProcessResult rc out err = H.call [compiler,"compile","--system=bare-metal","--profile=base","--target=rv32",
    "--prelude={root}/core/prelude.fpr","{root}/tests/rv32/field_workers.fpr",file] env 90000;
  if rc != 0 then error "RV32 {mode}: {out}{err}" else readPath file.

>! root = H.root Unit;
  work = tempDir "fpr-rv32-fields";
  enabled = check root work "default" [];
  disabled = check root work "disabled" [("FPR_NO_FIELD_WORKERS","1")];
  worker = "# fn $worker.fields.loop (arity 4)";
  _ = (if String.contains worker disabled then error "RV32 field-worker opt-out ignored" else Unit);
  case String.split 35 enabled of
    [] -> error "empty RV32 output"
  | chunks -> (case List.filter (fn s -> String.startsWith " fn $worker.fields.loop (arity 4)" s) chunks of
        [body] -> if String.contains "call fpr_alloc" body then error "RV32 worker still allocates" else print "RV32 field worker and opt-out PASS"
      | _ -> error "expected one RV32 worker taking counter and three fields").
