module Main where
import Compiler.Options
import Compiler.CommandLine
import Codegen (tgtName)
import Control.Monad (forM_,unless)

require :: Bool -> String -> IO ()
require ok message=unless ok (error message)
options :: [(String,String)] -> CompilerOptions
options values=either (error . show) id (parseCompilerOptions (`lookup` values))
identity :: [(String,String)] -> String
identity=codegenCacheIdentity . codegenOptions . options
main :: IO ()
main=do
  require (oCallables (parseCompileArguments ["--callables","module.fpr","out.s"])==Just "summary") "callable report flag missing"
  require (oCallables (parseCompileArguments ["module.fpr","out.s"])==Nothing) "callable analysis enabled by default"
  -- A spelling offered as "did you mean" must be one the parser takes: an
  -- option it does not know is left among the files. Catches a suggestion
  -- list that kept a spelling after the parser dropped it.
  forM_ compileOptions $ \spelling -> do
    let arg=if last spelling=='=' then spelling++"x" else spelling
    require (null (oFiles (parseCompileArguments [arg]))) ("suggested option the parser does not take: "++spelling)
  forM_ [([],False),(["--arc"],False),(["--raw"],True),(["--heap-budget=256"],True)] $ \(args,want) -> do
    let parsed=parseCompileArguments args
    require (usesRawAbi parsed==want && oArcFlag parsed==("--arc" `elem` args)) ("ABI selection "++show args)
  let baseline=identity []
      native = [("--system=qos-native", True), ("--system=qos-portable", False), ("--target=rv32", False)]
  -- A plain RV target must never acquire the native hart contract.
  forM_ native $ \(arg,want) ->
    require (nativeQosTarget (parseCompileArguments [arg])==want) ("native ABI gate "++arg)
  forM_ ["--lib","--raw","--heap-budget=256","--target=qx64"] $ \arg ->
    require (not (nativeQosTarget (parseCompileArguments ["--system=qos-native",arg]))) ("unsafe native ABI gate "++arg)
  let trial=[("FPR_QOS_NATIVE_OPT","1")]
  require (identity trial/=baseline && identity trial/=identity (("FPR_NO_QOS_LOOP_MOTION","1"):trial)) "QOS optimization cache collision"
  forM_ [[],[("FPR_TYPED_IR_BACKEND","")],[("FPR_TYPED_IR_BACKEND","mixed")],[("FPR_TYPED_IR_BACKEND","1")],
         [("FPR_NO_TYPED_RETURNS","1")],[("FPR_NO_TYPED_REUSE","1")],
         [("FPR_NO_RECEIVE_TURNS","0")],[("FPR_NO_INLINE","off")],[("FPR_NO_INLINE","")],
         [("FPR_SHARED_MAP","FALSE")],[("FPR_NO_RUN_CACHE","0")],
         [("FPR_TYPED_IR_SELF_LOOPS","1")]] $ \values ->
    require (identity values==baseline) ("default alias changes codegen identity: "++show values)
  forM_ ["legacy","0","off"] $ \value -> require
    (parseCompilerOptions (\n -> if n=="FPR_TYPED_IR_BACKEND" then Just value else Nothing)==Left RetiredBackend)
    ("retired backend accepted: "++value)
  require (parseCompilerOptions (\n -> if n=="FPR_TYPED_IR_BACKEND" then Just "typo" else Nothing)==Left (UnknownBackend "typo")) "unknown backend accepted"
  -- One reading for every switch: the same words switch each of them on or
  -- off, whatever its default is, and any other value is refused by name.
  forM_ ["1","true","YES","on"] $ \word -> do
    require (identity [("FPR_NO_INLINE",word)]==identity [("FPR_NO_INLINE","1")]) ("FPR_NO_INLINE="++word++" does not switch inlining off")
    require (identity [("FPR_SHARED_MAP",word)]==identity [("FPR_SHARED_MAP","1")]) ("FPR_SHARED_MAP="++word++" does not switch shared maps on")
    require (driverNoRunCache (driverOptions (options [("FPR_NO_RUN_CACHE",word)]))) ("FPR_NO_RUN_CACHE="++word++" keeps the run cache")
  forM_ ["0","false","No","off"] $ \word -> do
    require (identity [("FPR_TYPED_IR_SELF_LOOPS",word)]==identity [("FPR_TYPED_IR_SELF_LOOPS","0")]) ("FPR_TYPED_IR_SELF_LOOPS="++word++" leaves self loops on")
    require (not (driverNoRunCache (driverOptions (options [("FPR_NO_RUN_CACHE",word)])))) ("FPR_NO_RUN_CACHE="++word++" drops the run cache")
  require (identity [("FPR_NO_INLINE","1")]/=baseline && identity [("FPR_SHARED_MAP","1")]/=baseline && identity [("FPR_TYPED_IR_SELF_LOOPS","0")]/=baseline) "a switch does not reach the cache identity"
  forM_ [("FPR_NO_INLINE","unexpected"),("FPR_SHARED_MAP","2"),("FPR_TYPED_IR_SELF_LOOPS","nope"),("FPR_NO_RUN_CACHE","maybe")] $ \(name,value) ->
    require (parseCompilerOptions (`lookup` [(name,value)])==Left (BadSwitch name value)) ("accepted "++name++"="++value)
  -- Every code-affecting environment control must distinguish an executable
  -- cache entry. The receive-turn control was absent from Build's old list.
  forM_ ([ ("FPR_NO_"++name,"1") | name<-
    ["ASSUME","BUMP_ALLOC","CALL_REGIONS","CASE_KNOWN","FIELD_WORKERS",
     "INDEXED_MEMORY","INLINE","INTERVAL","KEYED_LIST_FOLD","KNOWN_CALLS",
     "LIST_FUSE","LOCAL_PRODUCTS","LOOP_REGIONS","MAP_LOOKUPS","OWNED_MAP_FOLD",
     "PAIR_RETURNS","PERSISTENT_COPY_OUT","PIPELINE_INLINE","RECEIVE_TURNS","REUSE",
     "SHALLOW_STACK","SNOC_FOLD","SPEC","STR_FAST","TICK_BATCH",
     "TICK_WEIGHT","TRMC","TYPED_CASE","TYPE_SPEC","VEC_FAST",
     "VEC_FUSE","VEC_PEEK","VEC_SIMD","X64_RA","X64_SPLIT","F64_INLINE"]]
    ++ [("FPR_SHARED_MAP","1"),("FPR_ASSUME_CHECK","1"),("FPR_COMPACT_CELLS","0"),("FPR_PERSISTENT_LOOP","walk")]
    ++ [("FPR_TYPED_IR_"++name,value) | (name,value)<-
      [("SELF_LOOPS","0"),("FP_POOL","0"),
       ("SHALLOW_STACK","1"),("FORWARD_PARAMS","1"),("ENTRY_ARGS","1"),
       ("SPLIT_ENTRY","1"),("SHRINK_WRAP","1"),("LINK_PAIRS","0"),("LOOP_MOTION","1"),("FRAMELESS_ENTRY","1"),("EARLY_LOOPS","0"),("STRING_SCAN","0")]]) $ \value ->
    require (identity [value]/=baseline) ("missing cache control: "++show value)
  forM_ ["FPR_TYPED_IR","FPR_RECEIVE_NOTES","FPRC_APPLY","FPR_PRECOND_NOTES",
         "FPR_UNSAFE_SUGGEST","FPR_DUMP_CORE","FPRC_NATIVE_INSNS"] $ \name ->
    require (identity [(name,"1")]==baseline) ("diagnostic alters codegen identity: "++name)
  let defaults=options []
      cg=codegenOptions defaults
  require (identity [("FPR_TYPED_IR_EARLY_LOOPS","1"),("FPR_TYPED_IR_SELF_LOOPS","0")]==identity [("FPR_TYPED_IR_SELF_LOOPS","0")]) "self-loop disable must also disable early formation"
  require (codegenOptionFlags True cg=="mixed-fpregs" && codegenOptionFlags False cg=="mixed") "default unit native tag changed"
  require (identity []=="compiler-options-v2:"++codegenOptionFlags True cg) "cache renderers diverged"
  forM_ ["all",",f,,g,"] $ \setting ->
    require (identity [("FPR_TYPED_IR_STRICT",setting)] == baseline) "retired strict switch split the native cache"
  require (not (cgInline (codegenOptions (disableInlining True defaults)))) "CLI inline disable ignored"
  require (not (cgInline (codegenOptions (disableInlining False (options [("FPR_NO_INLINE","1")]))))) "CLI re-enabled disabled inlining"
  require (driverForeign (driverOptions (options [("FPR_FOREIGN",":one::two:")]))==["one","two"]) "foreign path normalization"
  let cli=parseCompileArguments ["--check-only","--lib","--no-inline","module.fpr","/dev/null"]
  require (oCheckOnly cli && oLib cli && oNoInline cli && oFiles cli==["module.fpr","/dev/null"]) "typed CLI product lost module/check-only/inline flags"
  let editor=parseCompileArguments ["--editor-json","module.fpr","/dev/null"]
  require (oEditorJSON editor && oCheckOnly editor && oFiles editor==["module.fpr","/dev/null"]) "editor report must imply check-only and never become an input file"
  forM_ [("--remarks","hot"),("--remarks=all","all"),("--remarks=json","json")] $ \(flag,mode)->do
    let reported=parseCompileArguments [flag,"module.fpr","out.s"]
    require (oRemarks reported==Just mode && oFiles reported==["module.fpr","out.s"]) "remark flag became an input file"
  -- unix is the posix system's only host (the ESP-IDF host was removed on
  -- 2026-12-20); any other --host= is kept for compileMain to refuse by name
  forM_ [["--host=unix","--system=posix"],["--system=posix","--host=unix"]] $ \args -> do
    let host=parseCompileArguments args
    require (oSystem host==Just "posix" && oHost host==Nothing) "host flags depend on order"
  let other=parseCompileArguments ["--host=esp-idf"]
  require (oSystem other==Just "posix" && oHost other==Just "esp-idf" && tgtName (oTarget other)/="rv32") "an unknown host must be kept for its refusal and choose no target"
  let rv = parseCompileArguments ["--target=rv32","in.fpr","out.s"]
  require (oTargetFlag rv && tgtName (oTarget rv) == "rv32" && oFiles rv == ["in.fpr","out.s"]) "RV32 target spelling"
  -- A spelling that 1.0 dropped stays among the files, where compileMain refuses
  -- it by name; what the refusal says to write instead is understood.
  forM_ retiredOptions $ \(old,now) -> do
    let kept = parseCompileArguments [old,"in.fpr","out.s"]
        taken = parseCompileArguments (map (\w -> if w == "--target=NAME" then "--target=rv64" else w) (words now) ++ ["in.fpr","out.s"])
    require (oFiles kept == [old,"in.fpr","out.s"] && not (oTargetFlag kept) && oSystem kept == Nothing && oProfileFlag kept == Nothing) ("a retired option still works: " ++ old)
    require (oFiles taken == ["in.fpr","out.s"]) ("the replacement of " ++ old ++ " is not an option: " ++ now)
  let cross=parseCompileArguments ["--system=posix","--target=x64mac"]
      explicit=parseCompileArguments ["--host=unix","--target=rv64"]
  require (oBase cross && oX64 cross && oX64Mac cross && oTargetFlag cross) "explicit hosted cross target replaced"
  require (tgtName (oTarget explicit)=="rv64") "host resolution swallowed an explicit target before its diagnostic"
  require (oExports (parseCompileArguments ["--export=f,g:c,,"])==[("f","f"),("g","c")]) "export syntax changed"
  forM_ ["32","0","-1","bad",""] $ \value->do
    let args=parseCompileArguments ["--stack-budget="++value,"module.fpr","out.s"]
    require (oStackBudget args==Just value && oFiles args==["module.fpr","out.s"]) "stack budget must be retained for explicit validation, never an input file"
  require (oStackReport (parseCompileArguments ["--stack-report","module.fpr","out.s"])) "explicit stack report flag"
  require (not (oStackReport (parseCompileArguments ["module.fpr","out.s"]))) "ordinary compile forces a stack report"
  forM_ ["256","0","-1","bad","","18446744073709551616"] $ \value->do
    let args=parseCompileArguments ["--heap-budget="++value,"module.fpr","out.s"]
    require (oHeapBudget args==Just value && oFiles args==["module.fpr","out.s"]) "heap budget must be retained for explicit validation"
  putStrLn "Compiler options: canonical aliases, refusal boundaries, codegen/cache controls, diagnostic independence and CLI precedence passed"
