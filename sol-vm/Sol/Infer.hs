-- Sol/Infer.hs — the HostedBytecode profile's inference SURFACE.
--
-- The engine is Infer.hs (inferTopsWith) — one unifier, one row
-- machinery, one operator-site resolver for every profile.  This
-- module is only what genuinely differs for sol:
--
--   * the primitive table below (the Txn Io doors `read`/`write` are
--     maximally generic here where the AOT tiers type them as MMIO;
--     Num.* is sol's numeric spelling; the float-literal splices
--     f64frombits/f32frombits land on Int -- tInt IS Numeric, so the
--     engine's width sites resolve to plain ops and every float
--     literal spells "the inexact side, please".  Vec/BStr/Handle are
--     typed by the injected prelude's signatures, not this table.)
--   * the profile flags: `> expr.` tops are inferred and rewritten
--     here (the AOT driver owns TEval itself); @paths type as URL
--     strings (the AOT tiers expand them structurally first); the
--     Mat4/Vec4 `*` elaboration stays off (sol's prelude has no
--     mulMM/mulMV).
--
-- This file was a ~1,000-line fork of Infer.hs; the un-forking is
-- docs/2026-08-29-MEMORY-V2-PLAN.md's "de-fork the frontend" item made real.
module Sol.Infer (inferResult, inferSession, builtinNames, solBuiltins) where

import Infer (IProf (..), TEnv, InferenceResult, inferTopsResult, inferTopsSession, mono, scheme, sv)
import Infer.Handles (typedHandles)
import Infer.Session (CheckedDefinitions)
import Type.Syntax (Scheme(..), Type(..), tBool, tF32, tF64, tInt, tFixedMap, tList, tMapLin, tStr, tUnit, tcon)
import qualified Data.Map.Strict as M
import Core.Syntax (Name)
import Frontend.Syntax (STop)
import Struct (Sigs, Structs)

solProf :: IProf
solProf =
  IProf
    { ipBuiltins = solBuiltins,
      ipTopEvals = True,
      ipPathStr = True,
      ipVectorLayouts = False,
      ipMat4 = False,
      ipScoped = Nothing
    }

-- Keep inferred ownership alongside the rewritten program. Unannotated
-- bindings need the same ownership checks as explicitly signed bindings.
inferResult :: Maybe (Name -> Bool) -> Sigs -> Structs -> [STop] -> InferenceResult
inferResult = inferTopsResult Nothing . typedProf

-- With a predicate, typed actor handles (Infer.Handles) in every definition
-- but those it names, as native has them; Nothing is the Int table alone.
typedProf :: Maybe (Name -> Bool) -> IProf
typedProf keepsInt = solProf {ipScoped = fmap (\keeps -> (not . keeps, verbs)) keepsInt}
  where verbs = M.intersection typedHandles solBuiltins

-- Session snapshots are opt-in and only supported by this profile.
inferSession :: Maybe (Name -> Bool) -> Maybe CheckedDefinitions -> Sigs -> Structs -> [STop] -> (InferenceResult, Maybe CheckedDefinitions, Int)
inferSession keepsInt old = inferTopsSession True old Nothing (typedProf keepsInt)

-- names the checker types without the prelude (Sol.Slice keeps any
-- prelude definition that would shadow one)
builtinNames :: [Name]
builtinNames = M.keys solBuiltins

-- native's float types (Infer.hs's builtins), over the old table
-- F64 as native has it (docs/2026-11-27-SOL-F64.md): float literals are F64,
-- Num.* takes and answers F64, and the F64.*/F32.* surface exists. Since
-- step 2 this is the only table: mixing Int and F64 is a type error.
solBuiltins :: TEnv
solBuiltins = M.union strict legacyTable
  where
    f1 = mono (TFn tF64 tF64)
    f2 = mono (TFn tF64 (TFn tF64 tF64))
    g1 = mono (TFn tF32 tF32)
    g2 = mono (TFn tF32 (TFn tF32 tF32))
    unary = ["sqrt", "sin", "cos", "tan", "asin", "acos", "atan", "exp", "log", "log2"]
    strict = M.fromList $
      [ ("f64frombits", mono (TFn tInt (TFn tInt tF64))),
        ("f32frombits", mono (TFn tInt tF32)),
        ("Num.floor", mono (TFn tF64 tInt)),
        ("Num.round", mono (TFn tF64 tInt)),
        ("Num.div", mono (TFn tInt (TFn tInt tF64))), -- true division; F64 has its own /
        ("Num.pow", f2),
        ("Num.atan2", f2),
        ("Num.bits", mono (TFn tF64 tInt)),
        ("F64.atan2", f2), ("F64.pow", f2),
        ("F64.ofInt", mono (TFn tInt tF64)), ("F64.toInt", mono (TFn tF64 (tcon "Option" [tInt]))),
        ("F64.ofF32", mono (TFn tF32 tF64)), ("F64.str", mono (TFn tF64 tStr)),
        ("F32.atan2", g2), ("F32.pow", g2),
        ("F32.ofInt", mono (TFn tInt tF32)), ("F32.toInt", mono (TFn tF32 (tcon "Option" [tInt]))),
        ("F32.ofF64", mono (TFn tF64 tF32)), ("F32.str", mono (TFn tF32 tStr)),
        ("Try.parseF64", mono (TFn tStr (tcon "Result" [tF64, tStr]))),
        ("Enum.toInt", scheme [0] (TFn (sv 0) tInt)),
        ("Enum.ofInt", scheme [0] (TFn tInt (tcon "Option" [sv 0]))),
        ("Enum.all", scheme [0] (tList (sv 0))),
        ("Enum.count", scheme [0] (TFn (sv 0) tInt)),
        ("Enum.succ", scheme [0] (TFn (sv 0) (tcon "Option" [sv 0]))),
        ("Enum.pred", scheme [0] (TFn (sv 0) (tcon "Option" [sv 0])))
      ]
      ++ [("Num." ++ f, f1) | f <- unary]
      ++ [("F64." ++ f, f1) | f <- unary]
      ++ [("F32." ++ f, g1) | f <- unary]

legacyTable :: TEnv
legacyTable =
  M.fromList
    [ ("str", scheme [0] (TFn (sv 0) tStr)),
      ("strcat", mono (TFn tStr (TFn tStr tStr))),
      ("strlen", mono (TFn tStr tInt)),
      ("String.len", mono (TFn tStr tInt)),
      ("error", scheme [0] (TFn tStr (sv 0))),
      -- the Ok/Err tier: fallible primitives return Result, chained
      -- with |>?; the panicking spellings (parseInt, readPath) are
      -- PRELUDE sugar over these and type by inference
      ("Try.parseInt", mono (TFn tStr (tcon "Result" [tInt, tStr]))),
      ("Try.parseNum", mono (TFn tStr (tcon "Result" [tInt, tStr]))),
      ("Try.readPath", mono (TFn tStr (tcon "Result" [tStr, tStr]))),
      -- the names FP-RISC's Base gives these (compiler/Infer/Builtins.hs), so
      -- one std source reads a file and the environment on both sides
      -- (std/hostfs.fpr); a missing file is Ok None
      ("fileReadIfPresent", mono (TFn tStr (tcon "Result" [tcon "Option" [tStr], tStr]))),
      ("Sys.env", mono (TFn tStr (tcon "Result" [tStr, tStr]))),
      -- the typed filesystem tier: Err is the structured FsError, so the
      -- reason is pattern-matched, never parsed out of a message
      ("Try.ls", mono (TFn tStr (tcon "Result" [tList tStr, tcon "FsError" []]))),
      ("Try.stat", mono (TFn tStr (tcon "Result" [TTupT [tInt, tInt], tcon "FsError" []]))),
      ("Try.exists", mono (TFn tStr (tcon "Result" [tBool, tcon "FsError" []]))),
      ("Try.lstat", mono (TFn tStr (tcon "Result" [tcon "FsKind" [], tcon "FsError" []]))),
      ("Try.statKind", mono (TFn tStr (tcon "Result" [tcon "FsKind" [], tcon "FsError" []]))),
      ("Try.walk", mono (TFn tStr (TFn tInt (TFn tInt (TFn tBool (tcon "Result" [tList (tcon "WalkEntry" []), tcon "FsError" []])))))),
      ("Try.tempDir", mono (TFn tStr (tcon "Result" [tStr, tcon "FsError" []]))),
      ("Try.tempFile", mono (TFn tStr (tcon "Result" [tStr, tcon "FsError" []]))),
      -- sh's honest tier: Ok stdout, Err (ShError cmd code stdout stderr)
      ("Try.sh", mono (TFn tStr (tcon "Result" [tStr, tcon "ShError" []]))),
      ("charAt", mono (TFn tStr (TFn tInt tInt))), -- returns the char CODE
      ("substr", mono (TFn tStr (TFn tInt (TFn tInt tStr)))),
      -- the O(n) string tier (VM.hs): what Str.split / indexOf / replace /
      -- upper / lower / trim / join dispatch to -- the preamble versions
      -- re-sliced the rest of the string per separator, which made
      -- Str.lines of a 100 KB file a minute's work
      ("strSplit", mono (TFn tInt (TFn tStr (tList tStr)))),
      ("strCompare", mono (TFn tStr (TFn tStr tInt))),
      -- std/string's byte scans (runtime.c g_strFindByte/g_strFindSpace/g_strDigits)
      ("strFindByte", mono (TFn tStr (TFn tInt (TFn tInt (TFn tInt tInt))))),
      ("strFindSpace", mono (TFn tStr (TFn tInt (TFn tInt tInt)))),
      ("strDigits", mono (TFn tStr (TFn tInt (TFn tInt tInt)))),
      ("strIndexOf", mono (TFn tStr (TFn tStr tInt))),
      ("strIndexFrom", mono (TFn tStr (TFn tStr (TFn tInt tInt)))), -- the compiled runtime's fourth string primitive (runtime.c)
      ("strReplace", mono (TFn tStr (TFn tStr (TFn tStr tStr)))),
      ("strUpper", mono (TFn tStr tStr)),
      ("strLower", mono (TFn tStr tStr)),
      ("strTrim", mono (TFn tStr tStr)),
      ("strJoin", mono (TFn tStr (TFn (tList tStr) tStr))),
      ("sortListWith", scheme [0, 1] (TFn (TFn (sv 0) (TFn (sv 0) (sv 1))) (TFn (tList (sv 0)) (tList (sv 0))))),
      ("strHash", mono (TFn tStr tInt)),
      ("intHash", mono (TFn tInt tInt)),
      ("mapLinStrings", scheme [0] (TFn tInt (tMapLin tStr (sv 0)))),
      ("mapLinInts", scheme [0] (TFn tInt (tMapLin tInt (sv 0)))),
      ("mapLinReserve", scheme [0, 1] (TFn tInt (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1))))),
      ("mapLinInsert", scheme [0, 1] (TFn (sv 0) (TFn (sv 1) (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1)))))),
      ("mapLinInsertWith", scheme [0, 1] (TFn (TFn (sv 1) (TFn (sv 1) (sv 1))) (TFn (sv 0) (TFn (sv 1) (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1))))))),
      ("mapLinSlot", scheme [0, 1] (TFn (sv 0) (TFn (tMapLin (sv 0) (sv 1)) (TTupT [tInt, tMapLin (sv 0) (sv 1)])))),
      ("mapLinValueAt", scheme [0, 1] (TFn tInt (TFn (tMapLin (sv 0) (sv 1)) (TTupT [sv 1, tMapLin (sv 0) (sv 1)])))),
      ("mapLinSetAt", scheme [0, 1] (TFn tInt (TFn (sv 1) (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1)))))),
      ("mapLinRemoveAt", scheme [0, 1] (TFn tInt (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1))))),
      ("mapLinRemove", scheme [0, 1] (TFn (sv 0) (TFn (tMapLin (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1))))),
      ("mapLinSize", scheme [0, 1] (TFn (tMapLin (sv 0) (sv 1)) (TTupT [tInt, tMapLin (sv 0) (sv 1)]))),
      ("mapLinCapacity", scheme [0, 1] (TFn (tMapLin (sv 0) (sv 1)) (TTupT [tInt, tMapLin (sv 0) (sv 1)]))),
      ("mapLinFold", scheme [0, 1, 2] (TFn (TFn (sv 2) (TFn (sv 0) (TFn (sv 1) (sv 2)))) (TFn (sv 2) (TFn (tMapLin (sv 0) (sv 1)) (TTupT [sv 2, tMapLin (sv 0) (sv 1)]))))),
      ("mapLinToList", scheme [0, 1] (TFn (tMapLin (sv 0) (sv 1)) (TTupT [tList (TTupT [sv 0, sv 1]), tMapLin (sv 0) (sv 1)]))),
      ("mapLinFree", scheme [0, 1] (TFn (tMapLin (sv 0) (sv 1)) tUnit)),
      -- std/map's trie node by field number (the compiler's Infer/Builtins.hs)
      ("nodeGet", scheme [0] (TFn tInt (TFn (sv 0) (sv 0)))),
      ("nodeWith", scheme [0] (TFn tInt (TFn tInt (TFn (sv 0) (TFn (sv 0) (sv 0)))))),
      ("nodeSet", scheme [0] (TFn tInt (TFn (sv 0) (TFn (sv 0) (sv 0))))),
      ("fixedmapStrings", scheme [0] (TFn tInt (tFixedMap tStr (sv 0)))),
      ("fixedmapInts", scheme [0] (TFn tInt (tFixedMap tInt (sv 0)))),
      ("fixedmapInsert", scheme [0, 1] (TFn (sv 0) (TFn (sv 1) (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tInt, tFixedMap (sv 0) (sv 1)]))))),
      ("fixedmapInsertWith", scheme [0, 1] (TFn (TFn (sv 1) (TFn (sv 1) (sv 1))) (TFn (sv 0) (TFn (sv 1) (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tInt, tFixedMap (sv 0) (sv 1)])))))),
      ("fixedmapCapacity", scheme [0, 1] (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tInt, tFixedMap (sv 0) (sv 1)]))),
      ("fixedmapGrowable", scheme [0, 1] (TFn (tFixedMap (sv 0) (sv 1)) (tMapLin (sv 0) (sv 1)))),
      ("fixedmapSlot", scheme [0, 1] (TFn (sv 0) (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tInt, tFixedMap (sv 0) (sv 1)])))),
      ("fixedmapValueAt", scheme [0, 1] (TFn tInt (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [sv 1, tFixedMap (sv 0) (sv 1)])))),
      ("fixedmapSetAt", scheme [0, 1] (TFn tInt (TFn (sv 1) (TFn (tFixedMap (sv 0) (sv 1)) (tFixedMap (sv 0) (sv 1)))))),
      ("fixedmapRemoveAt", scheme [0, 1] (TFn tInt (TFn (tFixedMap (sv 0) (sv 1)) (tFixedMap (sv 0) (sv 1))))),
      ("fixedmapRemove", scheme [0, 1] (TFn (sv 0) (TFn (tFixedMap (sv 0) (sv 1)) (tFixedMap (sv 0) (sv 1))))),
      ("fixedmapSize", scheme [0, 1] (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tInt, tFixedMap (sv 0) (sv 1)]))),
      ("fixedmapFold", scheme [0, 1, 2] (TFn (TFn (sv 2) (TFn (sv 0) (TFn (sv 1) (sv 2)))) (TFn (sv 2) (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [sv 2, tFixedMap (sv 0) (sv 1)]))))),
      ("fixedmapToList", scheme [0, 1] (TFn (tFixedMap (sv 0) (sv 1)) (TTupT [tList (TTupT [sv 0, sv 1]), tFixedMap (sv 0) (sv 1)]))),
      ("fixedmapFree", scheme [0, 1] (TFn (tFixedMap (sv 0) (sv 1)) tUnit)),
      ("strCmp", mono (TFn tStr (TFn tStr tInt))),
      ("strCodes", mono (TFn tStr (tList tInt))),
      ("chr", mono (TFn tInt tStr)),
      -- read/write: THE two HAL doors. What comes back (read) or is
      -- accepted (write) depends on the path/query value the HAL decodes,
      -- so both are maximally generic — the same stance `stat` already took.
      ("read", scheme [0, 1] (TFn (sv 0) (sv 1))),
      ("write", scheme [0, 1] (TFn (sv 0) (TFn (sv 1) tUnit))),
      -- the actor shim (VM.hs): same schemes as the AOT tier's table
      ("send", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      ("sendLinear", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      ("sendFrozen", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      ("receive", scheme [0] (TFn tInt (sv 0))),
      ("receiveFrom", scheme [0] (TFn tInt (TFn tInt (sv 0)))),
      ("receiveFromRes", scheme [0] (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr])))),
      ("receiveFromNow", scheme [0] (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr])))),
      ("receiveUntil", scheme [0] (TFn tInt (TFn tInt (tcon "Option" [sv 0])))),
      ("receiveFromUntil", scheme [0] (TFn tInt (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr]))))),
      ("Sys.nextId", mono (TFn tUnit tInt)),
      ("spawn", scheme [0] (TFn (TFn tInt (sv 0)) tInt)),
      -- the mailbox policy (spawnCap) and placement are accepted and
      -- ignored here: the shim's actors are Haskell threads with
      -- unbounded queues (docs/2026-09-07-MAILBOX.md)
      ("spawnCap", scheme [0] (TFn tInt (TFn tInt (TFn (TFn tInt (sv 0)) tInt)))),
      ("spawnCapOn", scheme [0] (TFn tInt (TFn tInt (TFn tInt (TFn (TFn tInt (sv 0)) tInt))))),
      ("spawnOn", scheme [0] (TFn tInt (TFn (TFn tInt (sv 0)) tInt))),
      ("spawnHeap", scheme [0] (TFn tInt (TFn (TFn tInt (sv 0)) (tcon "Result" [tInt, tStr])))), -- grant always Ok, not enforced (VM.hs)
      ("Sys.spawnApp", scheme [0] (TFn (TFn tInt (sv 0)) tInt)),
      ("timeNow", scheme [0] (TFn (sv 0) tInt)),
      -- `x = > e.`: the committed result of a statement (Frontend.Parser.resultDecl)
      ("Stmt.result", scheme [0] (TFn tInt (TFn (TFn tUnit (sv 0)) (sv 0)))),
      ("Sys.memInfo", mono (TFn tInt (tList tInt))),
      ("myself", mono (TFn tInt tInt)),
      -- Typed actor handles (std/typedactor; docs/2026-12-02-TYPED-ACTORS-PROPOSAL.md).
      -- A handle is the Int the runtime gives out and a `Reply` is the pair
      -- (caller, request id): these change the type only and are the
      -- identity (VM/Actors.hs). `to*` is the library's word that the
      -- mailbox holds that type; programs use std/typedactor instead.
      ("Handle.toActor", scheme [0] (TFn tInt (tcon "Actor" [sv 0]))),
      ("Handle.ofActor", scheme [0] (TFn (tcon "Actor" [sv 0]) tInt)),
      ("Handle.toSelf", scheme [0] (TFn tInt (tcon "Self" [sv 0]))),
      ("Handle.ofSelf", scheme [0] (TFn (tcon "Self" [sv 0]) tInt)),
      ("Handle.toMe", mono (TFn tInt (tcon "Me" []))),
      ("Handle.ofMe", mono (TFn (tcon "Me" []) tInt)),
      ("Handle.toAny", mono (TFn tInt (tcon "AnyActor" []))),
      ("Handle.ofAny", mono (TFn (tcon "AnyActor" []) tInt)),
      ("Handle.toReply", scheme [0] (TFn (TTupT [tInt, tInt, tInt]) (tcon "Reply" [sv 0]))),
      -- a message that owes an answer, from here on plain data (Frontend.Linearity)
      ("Handle.message", scheme [0] (TFn (sv 0) (sv 0))),
      ("Handle.ofReply", scheme [0] (TFn (tcon "Reply" [sv 0]) (TTupT [tInt, tInt, tInt]))),
      ("yield", scheme [0] (TFn tInt (sv 0))),
      ("kill", mono (TFn tInt tUnit)),
      ("drop", scheme [0] (TFn (sv 0) tUnit)),
      ("keep", scheme [0] (TFn (sv 0) (sv 0))),
      ("device", scheme [0] (TFn tStr (sv 0))),
      ("reg32", scheme [0, 1] (TFn (sv 0) (TFn tInt (sv 1)))),
      -- an actor's pool is the AOT runtime's; Sol has a garbage collector
      -- and no pool, so heapUsed is an honest zero -- std/actor's `tidy`
      -- then simply never decides it is time to reset one
      ("heapUsed", mono (TFn tUnit tInt)),
      ("Sys.poolReset", scheme [0] (TFn tInt (sv 0))),
      ("Sys.mtime", mono (TFn tUnit tInt)),
      ("Sys.uptimeMs", mono (TFn tUnit tInt)),
      ("Sys.sleepUs", mono (TFn tInt tUnit)),
      ("Sys.logAt", scheme [0] (TFn tInt (TFn tStr tUnit))),
      ("Sys.memStats", scheme [0] (TFn tInt (sv 0))),
      ("Sys.loop", scheme [0] (TFn (sv 0) (TFn (TFn (sv 0) (TTupT [tBool, sv 0])) (sv 0)))),
      ("Num.sqrt", mono (TFn tInt tInt)),
      ("Num.floor", mono (TFn tInt tInt)),
      ("Num.floorDiv", mono (TFn tInt (TFn tInt tInt))),
      ("Num.trunc", mono (TFn tInt tInt)),
      ("Num.round", mono (TFn tInt tInt)),
      -- the native runtime's transcendentals, bit for bit (Sol.FMath)
      ("Num.sin", mono (TFn tInt tInt)),
      ("Num.cos", mono (TFn tInt tInt)),
      ("Num.tan", mono (TFn tInt tInt)),
      ("Num.asin", mono (TFn tInt tInt)),
      ("Num.acos", mono (TFn tInt tInt)),
      ("Num.atan", mono (TFn tInt tInt)),
      ("Num.exp", mono (TFn tInt tInt)),
      ("Num.log", mono (TFn tInt tInt)),
      ("Num.log2", mono (TFn tInt tInt)),
      ("Num.pow", mono (TFn tInt (TFn tInt tInt))),
      ("Num.atan2", mono (TFn tInt (TFn tInt tInt))),
      -- the IEEE bits of a float as a signed 64-bit Int (native: I64.ofF64Bits)
      ("Num.bits", mono (TFn tInt tInt)),
      -- native's bit operations, the same results (Sol.Hal bitOp)
      ("band", mono (TFn tInt (TFn tInt tInt))),
      ("bor", mono (TFn tInt (TFn tInt tInt))),
      ("bxor", mono (TFn tInt (TFn tInt tInt))),
      ("BITSET", mono (TFn tInt (TFn tInt tInt))),
      ("BITCLEAR", mono (TFn tInt (TFn tInt tInt))),
      ("BITMASK", mono (TFn tInt (TFn tInt tInt))),
      ("BITSHIFTL", mono (TFn tInt (TFn tInt tInt))),
      ("BITSHIFTR", mono (TFn tInt (TFn tInt tInt))),
      ("BITTEST", mono (TFn tInt (TFn tInt tBool))),
      -- the float-literal splices: Int-is-Numeric, no width vocabulary
      ("f64frombits", mono (TFn tInt (TFn tInt tInt))),
      ("f32frombits", mono (TFn tInt tInt)),
      ("!", scheme [0] (TFn (tList (sv 0)) (TFn tInt (sv 0)))), -- list indexing; vectors use the ownership-threading Vector.get
      ("map", scheme [0, 1] (TFn (TFn (sv 0) (sv 1)) (TFn (tList (sv 0)) (tList (sv 1))))),
      ("filter", scheme [0] (TFn (TFn (sv 0) tBool) (TFn (tList (sv 0)) (tList (sv 0))))),
      ("foldl", scheme [0, 1] (TFn (TFn (sv 1) (TFn (sv 0) (sv 1))) (TFn (sv 1) (TFn (tList (sv 0)) (sv 1)))))
    ]
