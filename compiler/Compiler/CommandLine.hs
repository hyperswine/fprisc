-- Command-line syntax and host/target resolution. Environment modes have a
-- separate typed owner in Compiler.Options; Compile consumes both products.
module Compiler.CommandLine (CompileArguments(..), usesRawAbi, nativeQosTarget, parseCompileArguments, retiredOptions, compileOptions) where
import Codegen (Target,rv32,rv64,tgtName)
import Core.Syntax (Name)
import Data.List (isPrefixOf)
import Data.Map.Strict (Map)
import Frontend.Paths (CostText)
import Frontend.ProjectProfile (parseProfileString)
import qualified System.Info

data CompileArguments = CompileArguments
  { oTarget :: Target,
    oTargetFlag :: Bool, -- a --target= was given (so a host may not quietly replace it)
    oBuiltin :: Bool,
    oBase :: Bool, -- the posix SYSTEM: a hosted executable on this machine (machine/posix); the ISA is the build host's
    oSystem :: Maybe String, -- --system=bare-metal|qos-native|qos-portable|posix (docs/2026-09-19-PROFILES.md)
    oHost :: Maybe String, -- the posix system's HOST (--host=): Nothing is this machine (unix), the only host; any other name is refused
    oProfileFlag :: Maybe String, -- --profile=builtin|base|extbase|sol, when the file does not say
    oFeaturesFlag :: [String], -- --profile=base,effects: the features after the profile name
    -- the raw ABI (profile builtin, RV64). Not a flag since the ARC amendment
    -- (25 Nov 2026, Jack's option C on 8 Dec): `--raw` selects it, and a
    -- `--heap-budget` library unit selects it with the internal ownership
    -- pass (oRaw False). See usesRawAbi.
    oArcFlag :: Bool, -- `--arc` was given: refused, it was removed for 1.0
    oWordABI :: Bool, -- checked one-XLEN library, selected by --raw-word-v1
    oRaw :: Bool, -- a RAW unit: allocation-free, no ownership instrumentation (Arc.lowerRaw)
    oLib :: Bool, -- a LIBRARY unit: the file is compiled as an imported module (names qualified), no main, weak shared stubs
    oExports :: [(String, String)], -- C-callable trampolines: (fpr function, C symbol)
    oHardFloat :: Bool, -- exports follow the lp64d ABI (floats in fa0..); default lp64, soft
    oA64 :: Bool, -- select the direct typed AArch64 backend
    oA64Mac :: Bool, -- AArch64 with Mach-O syntax (macOS): _sym, @PAGE, TLV
    oX64 :: Bool, -- select the direct typed x86-64 backend (SysV)
    oX64Mac :: Bool, -- x86-64 with Mach-O syntax (macOS): _sym, L locals, TLV cells
    oQosApp :: Bool, -- qx64: QOS-x86_64 app image (plain-global cells, no TLS)
    oQosSingle :: Bool, -- qa64single: global hart cell for hosts without TP-relative TLS
    oPlugin :: Bool, -- emit root binds in fpr_modtab for a loadable plugin
    oRvv :: Bool,
    oStdCheck :: Bool, -- run the std proof pass (StdBridge + StdCheck) and stop
    oSol :: Bool, -- the HostedBytecode/sol VIEW of the one grammar: `>` top-level eval accepted (auto-on for .sol input)
    oPrelude :: Maybe FilePath,
    oNoSafety :: Bool,
    oFiles :: [FilePath],
    oForeign :: [FilePath], -- --foreign=FILE: the SYSTEM's primitive declarations (signatures only)
    oNoInline :: Bool, -- --no-inline / FPR_NO_INLINE=1: base code keeps every call (debugging, WCET comparison)
    oCallables :: Maybe String, -- analysis-only checked callable census (--callables)
    oCost :: Bool, -- --cost: print every root function's work/alloc equations (Cost.hs), then continue
    oEditorJSON :: Bool, -- versioned editor report, never executes or emits code
    oCheckOnly :: Bool, -- check libraries/modules without an executable entry point
    oQuiet :: Bool, -- --quiet: refusals and warnings only, without the checker's notes (`fpr build`, `fpr check`)
    oCommitted :: Bool, -- set by `fpr commit`, not a flag: the root's own bounds must hold for every Int, not only small ones
    oCosts :: Maybe (Map Name CostText), -- not a flag: what the first pass found for the program's `@f.cost` literals (Compile.compileWithReport)
    oDepfile :: Maybe FilePath, -- native assembly dependencies in Make format
    oManifest :: Maybe FilePath, -- --manifest=FILE: judge the root functions against a target manifest (Manifest.hs)
    oStackReport :: Bool, -- --stack-report: emit physical native stack facts
    oWcetFacts :: Maybe FilePath, -- --wcet-facts=FILE: what `fpr wcet` needs to know of the emitted code (Wcet.Facts)
    oHeapBudget :: Maybe String, -- --heap-budget=BYTES: builtin C heap admission
    oStackBudget :: Maybe String, -- --stack-budget=BYTES: checked public C-entry stack admission
    oTraceFn :: Maybe String,
    oRemarks :: Maybe String -- advisory reporting; validated separately, never a codegen/cache option
  }

-- Spellings that 1.0 no longer takes, and what to write instead. For the refusal
-- only: none of them does anything (docs/2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md N3).
retiredOptions :: [(String, String)]
retiredOptions =
  [ ("--profile=bare-metal", "--system=bare-metal"),
    ("--profile=bare-metal-builtin", "--system=bare-metal --profile=builtin"),
    ("--profile=qos-native", "--system=qos-native"),
    ("--profile=qos-portable", "--system=qos-portable"),
    ("--target=riscv32imc", "--target=rv32"),
    ("--target", "--target=NAME")
  ]

-- The spellings `fpr compile` takes, for the "did you mean" of a mistyped
-- one (Diagnostic.Suggest.closestOption); one that ends in `=` takes a value.
-- The parser below does not read this list, so a spelling missing here only
-- loses its suggestion. tests/CompilerOptions.hs checks the other direction:
-- everything listed is taken by the parser.
compileOptions :: [String]
compileOptions =
  [ "--system=posix", "--system=bare-metal", "--system=qos-native", "--system=qos-portable", "--host=",
    "--profile=builtin", "--profile=base", "--profile=extbase", "--profile=sol",
    "--target=rv32", "--target=rv64", "--target=a64", "--target=a64mac", "--target=x64", "--target=x64mac",
    "--target=qx64", "--target=qrv64", "--target=qa64", "--target=qa64single", "--target=qa64mac",
    "--float-abi=hard", "--float-abi=soft",
    "--arc", "--callables", "--callables=", "--cost", "--trace-fn", "--trace-fn=", "--remarks", "--remarks=",
    "--lib", "--raw", "--raw-word-v1", "--stdcheck", "--editor-json", "--check-only", "--quiet", "--sol", "--plugin", "--rvv",
    "--stack-report", "--no-safety", "--no-inline",
    "--prelude=", "--depfile=", "--wcet-facts=", "--manifest=", "--heap-budget=", "--stack-budget=",
    "--foreign=", "--export="
  ]

parseCompileArguments :: [String] -> CompileArguments
parseCompileArguments = resolveHost . foldl step defaults . targetArgs
  where
    targetArgs ("--trace-fn" : name : rest) = ("--trace-fn=" ++ name) : targetArgs rest
    targetArgs (arg : rest) = arg : targetArgs rest
    targetArgs [] = []
    defaults = CompileArguments
      { oTarget=rv64, oTargetFlag=False, oBuiltin=False, oBase=False,
        oSystem=Nothing, oHost=Nothing, oProfileFlag=Nothing, oFeaturesFlag=[],
        oArcFlag=False, oRaw=False, oWordABI=False, oLib=False, oExports=[], oHardFloat=False,
        oA64=False, oA64Mac=False, oX64=False, oX64Mac=False,
        oQosApp=False, oQosSingle=False, oPlugin=False, oRvv=False,
        oStdCheck=False, oSol=False, oPrelude=Nothing, oNoSafety=False,
        oFiles=[], oForeign=[], oNoInline=False, oCallables=Nothing, oCost=False,
        oEditorJSON=False, oCheckOnly=False, oQuiet=False, oCommitted=False, oCosts=Nothing, oDepfile=Nothing, oManifest=Nothing, oStackBudget=Nothing, oHeapBudget=Nothing, oStackReport=False, oWcetFacts=Nothing, oTraceFn=Nothing, oRemarks=Nothing }
    -- the SYSTEM: where the program runs (docs/2026-09-19-PROFILES.md).  bare-metal
    -- and qos-native are rv64 (QEMU virt, the board); qos-portable is
    -- an x86-64 QOS app image; posix is an executable for the host this
    -- compiler was built on; native selection uses that host's ISA.
    step o "--stack-report" = o {oStackReport=True}
    step o "--system=bare-metal" = o {oTarget = rv64, oSystem = Just "bare-metal"}
    step o "--system=qos-native" = o {oTarget = rv64, oSystem = Just "qos-native"}
    step o "--system=qos-portable" = o {oTarget = rv64, oX64 = if oTargetFlag o then oX64 o else True, oQosApp = True, oSystem = Just "qos-portable"}
    -- posix runs on one HOST, this machine (--host=unix, the default: the ISA
    -- is the build host's; docs/2026-09-19-PROFILES.md).  The ESP-IDF host
    -- was removed (docs/2026-12-20-ESP-IDF-REMOVED.md).  The host decides the
    -- ISA and the lowering, so it is resolved once every flag is read
    -- (resolveHost): --system= and --host= may come in either order.
    step o "--system=posix" = o {oSystem = Just "posix"}
    -- the PROFILE: what the program is written against.  The file says
    -- it (`profile base.`); the flag is for files that do not.
    step o "--profile=builtin" = o {oProfileFlag = Just "builtin"}
    step o "--profile=base" = o {oProfileFlag = Just "base"}
    step o "--profile=extbase" = o {oProfileFlag = Just "extbase"}
    step o "--profile=sol" = o {oProfileFlag = Just "sol"}
    -- the profile, then features: --profile=base,effects
    -- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §1)
    step o ('-' : '-' : 'p' : 'r' : 'o' : 'f' : 'i' : 'l' : 'e' : '=' : v)
      | ',' `elem` v, Right (lang, features) <- parseProfileString v = o {oProfileFlag = Just lang, oFeaturesFlag = features}
    step o "--arc" = o {oArcFlag = True}
    step o "--callables" = o {oCallables=Just "summary"}
    step o a | "--callables=" `isPrefixOf` a = o {oCallables=Just (drop (length "--callables=") a)}
    step o "--cost" = o {oCost = True}
    step o "--trace-fn" = o {oTraceFn = Just ""}
    step o a | "--trace-fn=" `isPrefixOf` a = o {oTraceFn = Just (drop 11 a)}
    step o "--remarks" = o {oRemarks = Just "hot"}
    step o a | "--remarks=" `isPrefixOf` a = o {oRemarks = Just (drop (length "--remarks=") a)}
    step o "--lib" = o {oLib = True}
    step o "--raw" = o {oRaw = True}
    step o "--raw-word-v1" = o {oRaw = True, oWordABI = True}
    step o "--float-abi=hard" = o {oHardFloat = True}
    step o "--float-abi=soft" = o {oHardFloat = False}
    step o "--stdcheck" = o {oStdCheck = True}
    step o "--editor-json" = o {oEditorJSON = True, oCheckOnly = True}
    step o "--check-only" = o {oCheckOnly = True}
    step o "--quiet" = o {oQuiet = True}
    step o "--sol" = o {oSol = True}
    step o "--target=rv32" = o {oTarget = rv32, oTargetFlag = True}
    step o "--target=rv64" = o {oTarget = rv64, oTargetFlag = True}
    step o "--target=a64" = o {oTarget = rv64, oA64 = True, oTargetFlag = True} -- direct typed ELF output
    step o "--target=a64mac" = o {oTarget = rv64, oA64 = True, oA64Mac = True, oTargetFlag = True} -- direct typed Mach-O output
    step o "--target=x64" = o {oTarget = rv64, oX64 = True, oX64Mac = False, oTargetFlag = True} -- likewise
    step o "--target=x64mac" = o {oTarget = rv64, oX64 = True, oX64Mac = True, oTargetFlag = True} -- Mach-O x86-64 (an Intel Mac, or Rosetta)
    step o "--target=qx64" = o {oTarget = rv64, oX64 = True, oX64Mac = False, oQosApp = True, oTargetFlag = True} -- QOS-x86_64
    step o "--target=qrv64" = o {oTarget = rv64, oA64 = False, oA64Mac = False, oX64 = False, oQosApp = True, oTargetFlag = True} -- Linux QOS-RISC-V
    step o "--target=qa64" = o {oTarget = rv64, oA64 = True, oQosApp = True, oTargetFlag = True} -- QOS-aarch64
    step o "--target=qa64single" = o {oTarget = rv64, oA64 = True, oQosApp = True, oQosSingle = True, oTargetFlag = True} -- QOS-aarch64, global hart cell
    step o "--target=qa64mac" = o {oTarget = rv64, oA64 = True, oA64Mac = True, oQosApp = True, oTargetFlag = True} -- QOS app, Apple Silicon
    step o "--plugin" = o {oPlugin = True}
    step o "--rvv" = o {oRvv = True}
    step o a
      | "--prelude=" `isPrefixOf` a = o {oPrelude = Just (drop (length "--prelude=") a)}
      | "--depfile=" `isPrefixOf` a = o {oDepfile = Just (drop (length "--depfile=") a)}
      | "--wcet-facts=" `isPrefixOf` a = o {oWcetFacts = Just (drop (length "--wcet-facts=") a)}
      | "--manifest=" `isPrefixOf` a = o {oManifest = Just (drop (length "--manifest=") a), oCost = True}
      | "--heap-budget=" `isPrefixOf` a = o {oHeapBudget = Just (drop (length "--heap-budget=") a)}
      | "--stack-budget=" `isPrefixOf` a = o {oStackBudget = Just (drop (length "--stack-budget=") a)}
      | "--foreign=" `isPrefixOf` a = o {oForeign = oForeign o ++ [drop (length "--foreign=") a]}
      | "--host=" `isPrefixOf` a = let h = drop (length "--host=") a in o {oHost = if h == "unix" then Nothing else Just h}
      | "--export=" `isPrefixOf` a = o {oExports = oExports o ++ exportSpecs (drop (length "--export=") a)}
      | a == "--no-safety" = o {oNoSafety = True}
      | a == "--no-inline" = o {oNoInline = True}
      | otherwise = o {oFiles = oFiles o ++ [a]}

-- the posix system's host decides the ISA and the lowering: this machine's
-- native x64/a64/rv64 selection.  A --host= with no --system= means posix; a
-- host the tree does not have, or one asked for with another system, is
-- refused in compileMain.
resolveHost :: CompileArguments -> CompileArguments
resolveHost o
  | oSystem o == Nothing && oHost o /= Nothing = resolveHost o {oSystem = Just "posix"}
  | oSystem o /= Just "posix" = o
  | oHost o /= Nothing = o
  -- an explicit hosted target (--target=a64 | x64) is a CROSS build: it wins over
  -- this machine's lowering, so a Mac can emit ELF for a Linux server
  | oTargetFlag o && (oA64 o || oX64 o || tgtName (oTarget o) == "rv64") =
      o {oBase = True, oHardFloat = oHardFloat o || not (oA64 o || oX64 o)}
  | oTargetFlag o = o
  | otherwise = case (System.Info.os, System.Info.arch) of
      ("darwin", "aarch64") -> o {oTarget = rv64, oBase = True, oA64 = True, oA64Mac = True}
      (_, "aarch64") -> o {oTarget = rv64, oBase = True, oA64 = True}
      ("darwin", "x86_64") -> o {oTarget = rv64, oBase = True, oX64 = True, oX64Mac = True}
      (_, "x86_64") -> o {oTarget = rv64, oBase = True, oX64 = True}
      ("linux", "riscv64") -> o {oTarget = rv64, oBase = True, oHardFloat = True}
      (os', arch') -> error ("--system=posix: no hosted lowering for " ++ os' ++ "/" ++ arch' ++ " (x86_64, aarch64 and Linux riscv64 are supported)")

-- Intent: only kernels and native processes explicitly targeting QOS may
-- assume its hart layout. Keep portable, raw and separately loaded code out.
nativeQosTarget :: CompileArguments -> Bool
nativeQosTarget o = oSystem o == Just "qos-native" &&
  not (oQosApp o || usesRawAbi o || oBuiltin o || oLib o ||
       oPlugin o || oSol o || oA64 o || oX64 o || oBase o)

-- The raw ABI: `--raw` units, and `--heap-budget` units, which keep the
-- ownership pass internally (option C, 8 Dec 2026). Nothing else reaches it.
usesRawAbi :: CompileArguments -> Bool
usesRawAbi o = oRaw o || oHeapBudget o /= Nothing

-- `--export=name,name:c_symbol,...`: an fpr function and the C symbol it
-- is callable as (default: the same name)
exportSpecs :: String -> [(String, String)]
exportSpecs = map one . filter (not . null) . splitOn ','
  where
    one spec = case break (== ':') spec of
      (n, ':' : c) -> (n, c)
      (n, _) -> (n, n)
    splitOn c str = case break (== c) str of
      (a, _ : rest) -> a : splitOn c rest
      (a, []) -> [a]

