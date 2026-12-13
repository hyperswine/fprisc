{-# LANGUAGE LambdaCase #-}

-- Infer.Builtins — built-in primitive/constructor type schemes and linearity shapes.
module Infer.Builtins
  ( mono,
    scheme,
    sv,
    builtinEnv,
    builtinCons',
    aotProf,
    builtinLinShapes,
    builtinLinShapesFor,
    receiveLinShapes,
  )
where

import qualified Data.Map.Strict as M
import Core.Syntax (Name)
import Data.List (isPrefixOf)
import Infer.Handles (typedHandles)
import Ownership.Shape
import Ownership.TypeShape
import Type.Syntax
import Infer.State

mono :: Type -> Scheme
mono = Forall [] []


-- ---- builtin schemes --------------------------------------------------------

sv :: Int -> Type
sv = TV

scheme :: [Int] -> Type -> Scheme
scheme vs = Forall vs []

-- The FP-RISC HAL/runtime contract: low-level primitives the compiler
-- emits directly (arith/cmp/str) or calls as fpr_g_ externs (MMIO,
-- actors, Vec, Sys). These keep their bare names; the typed stdlib
-- (Arith/Str/VList structures in the prelude) is layered ON TOP and
-- resolves down to these. Message-passing prims are polymorphic —
-- messages carry any payload.
builtinEnv :: TEnv
builtinEnv =
  M.fromList
    [ ("Addr.ofI64", mono (TFn tI64 (TC "Addr"))),
      ("Addr.toI64", mono (TFn (TC "Addr") tI64)),
      ("Addr.add", mono (TFn (TC "Addr") (TFn tInt (TC "Addr")))),
      ("Addr.null", mono (TFn tUnit (TC "Addr"))),
      ("Addr.eq", mono (TFn (TC "Addr") (TFn (TC "Addr") tBool))),
      -- a link-time address: the argument must be a string LITERAL naming a
      -- linker symbol (the builtin profile's `extern char sym[]`); Compile
      -- rewrites it before ownership lowering, so it never runs as a call
      ("Addr.symbol", mono (TFn tStr (TC "Addr"))),
      ("Mem.read8", mono (TFn (TC "Addr") tInt)),
      ("Mem.write8", mono (TFn (TC "Addr") (TFn tInt tUnit))),
      ("Mem.read16", mono (TFn (TC "Addr") tInt)),
      ("Mem.write16", mono (TFn (TC "Addr") (TFn tInt tUnit))),
      ("Mem.read32", mono (TFn (TC "Addr") tI32)),
      ("Mem.write32", mono (TFn (TC "Addr") (TFn tI32 tUnit))),
      ("Mem.read64", mono (TFn (TC "Addr") tI64)),
      ("Mem.write64", mono (TFn (TC "Addr") (TFn tI64 tUnit))),
      ("Mem.liveAllocations", mono (TFn tUnit tInt)),
      ("Mem.alloc", mono (TFn tInt (TC "Addr"))),
      ("Mem.realloc", mono (TFn (TC "Addr") (TFn tInt (TC "Addr")))),
      ("Mem.free", mono (TFn (TC "Addr") tUnit)),
      ("CPU.csrRead", mono (TFn tInt tI64)),
      ("CPU.csrWrite", mono (TFn tInt (TFn tI64 tUnit))),
      ("CPU.irqSave", mono (TFn tUnit tInt)),
      ("CPU.irqRestore", mono (TFn tInt tUnit)),
      ("CPU.irqEnable", mono (TFn tUnit tUnit)),
      ("CPU.wait", mono (TFn tUnit tUnit)),
      ("CPU.instructionFence", mono (TFn tUnit tUnit)),
      ("Mem.atomicExchange", mono (TFn (TC "Addr") (TFn tI64 tI64))),
      ("Mem.compareExchange", mono (TFn (TC "Addr") (TFn tI64 (TFn tI64 tI64)))),
      ("Mem.fence", mono (TFn tUnit tUnit)),
      -- NOT HERE: the primitives an operating system implements.  This table
      -- typed QOS's devices and system calls (glRender, blkRead, Pin.*,
      -- Sys.caps, Apps.*) until 2026-09-19; QOS declares them itself now, in
      -- a --foreign= file of signatures (its core/foreign.fpr).  What stays
      -- is what THIS tree implements: the language, the runtime (actors,
      -- Mod.*, the logs, irq and timer routing) and the machine layer
      -- (register access).  docs/2026-09-19-HAL.md.
      -- the cast between Addr and a Layout's nominal type (FPRISC.expandLayout).
      -- `$` is not an identifier character, so no program can write it; Compile
      -- erases it to the identity before Core reaches a backend.
      ("$cast", scheme [0, 1] (TFn (sv 0) (sv 1))),
      -- string / conversion prims (compiler-emitted or fpr_g_)
      ("str", scheme [0] (TFn (sv 0) tStr)),
      ("strcat", mono (TFn tStr (TFn tStr tStr))),
      ("strlen", mono (TFn tStr tInt)),
      ("String.len", mono (TFn tStr tInt)),
      ("charAt", mono (TFn tStr (TFn tInt tInt))), -- returns the char CODE
      ("chr", mono (TFn tInt tStr)),
      ("fileRead", mono (TFn tStr tStr)),
      -- the Base environment (machine/posix/base.c; docs/2026-09-18-BASE.md)
      ("fileWrite", mono (TFn tStr (TFn tStr (tcon "Result" [tUnit, tStr])))),
      ("fileAppend", mono (TFn tStr (TFn tStr (tcon "Result" [tUnit, tStr])))),
      ("fileExists", mono (TFn tStr tBool)),
      -- Ok None when nothing is at the path, so "missing" and "unreadable"
      -- stay apart with no stat-then-read gap (std/hostfs.fpr; Sol has it too)
      ("fileReadIfPresent", mono (TFn tStr (tcon "Result" [tcon "Option" [tStr], tStr]))),
      ("Sys.args", mono (TFn tUnit (tList tStr))),
      ("Sys.name", mono (TFn tUnit tStr)),
      ("Sys.exit", scheme [0] (TFn tInt (sv 0))),
      ("Sys.env", mono (TFn tStr (tcon "Result" [tStr, tStr]))),
      ("Sys.readLine", mono (TFn tUnit (tcon "Result" [tStr, tStr]))),
      ("Sys.stderr", mono (TFn tStr tUnit)),
      ("Sys.timeUs", mono (TFn tUnit tInt)),
      ("print", scheme [0] (TFn (sv 0) tUnit)),
      ("error", scheme [0] (TFn tStr (sv 0))),
      -- raw MMIO (registers are Ints): read/write a device word
      ("read", mono (TFn tInt tInt)),
      ("write", mono (TFn tInt (TFn tInt tUnit))),
      -- SMP actors: messages are polymorphic; an actor id is an Int.
      -- send : Actor -> msg -> Unit ; receive : Actor -> msg
      ("send", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      ("sendLinear", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      -- sendFrozen shares a deeply immutable message (ARC amendment 25 Nov
      -- 2026; across processes it copies). Its old name sendArc is gone
      -- (Infer.removedBuiltins says what to write instead).
      ("sendFrozen", scheme [0] (TFn tInt (TFn (sv 0) (tcon "Result" [tUnit, tStr])))),
      ("receive", scheme [0] (TFn tInt (sv 0))),
      ("receiveRes", scheme [0, 1] (TFn tInt (tcon "Result" [sv 0, sv 1]))),
      -- without waiting: Ok message | Err "empty" (the Err is static: asking allocates nothing)
      ("receiveNow", scheme [0] (TFn tInt (tcon "Result" [sv 0, tStr]))),
      ("receiveFromRes", scheme [0] (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr])))),
      ("receiveFromNow", scheme [0] (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr])))),
      -- the deadline-aware blocking receive (runtime/actors.c): park until a
      -- message or the deadline (absolute Sys.uptimeMs milliseconds)
      ("receiveUntil", scheme [0] (TFn tInt (TFn tInt (tcon "Option" [sv 0])))),
      ("receiveFromUntil", scheme [0] (TFn tInt (TFn tInt (TFn tInt (tcon "Result" [sv 0, tStr]))))),
      ("spawnHeap", scheme [0] (TFn tInt (TFn (TFn tInt (sv 0)) (tcon "Result" [tInt, tStr])))),
      ("spawn", scheme [0] (TFn (TFn tInt (sv 0)) tInt)),
      ("spawnCap", scheme [0] (TFn tInt (TFn tInt (TFn (TFn tInt (sv 0)) tInt)))),
      ("spawnCapOn", scheme [0] (TFn tInt (TFn tInt (TFn tInt (TFn (TFn tInt (sv 0)) tInt))))),
      ("spawnOn", scheme [0] (TFn tInt (TFn (TFn tInt (sv 0)) tInt))),
      ("myself", mono (TFn tInt tInt)),
      -- Typed actor handles (std/typedactor; docs/2026-12-02-TYPED-ACTORS-PROPOSAL.md).
      -- A handle is the Int the runtime gives out and a `Reply` is the pair
      -- (caller, request id): these change the type only and compile to nothing
      -- (Core.Typed.Layout.isLayoutCast). `to*` is the library's word that the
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
      -- List indexing preserves its element type; vectors use at/get.
      ("!", scheme [0] (TFn (tList (sv 0)) (TFn tInt (sv 0)))),
      -- Linear vectors carry their element type through every operation.
      ("Vector.Lin.new", scheme [0] (TFn tUnit (tVector (sv 0)))),
      ("Enum.toInt", scheme [0] (TFn (sv 0) tInt)),
      ("Enum.ofInt", scheme [0] (TFn tInt (tcon "Option" [sv 0]))),
      ("Enum.all", scheme [0] (tList (sv 0))),
      ("Enum.count", scheme [0] (TFn (sv 0) tInt)),
      ("Enum.succ", scheme [0] (TFn (sv 0) (tcon "Option" [sv 0]))),
      ("Enum.pred", scheme [0] (TFn (sv 0) (tcon "Option" [sv 0]))),
      ("Vector.Lin.newAs", scheme [0] (TFn tStr (tVector (sv 0)))),
      ("Vector.Lin.range", mono (TFn tInt (TFn tInt (tVector tInt)))),
      ("Vector.Lin.push", scheme [0] (TFn (sv 0) (TFn (tVector (sv 0)) (tVector (sv 0))))),
      ("Vector.Lin.len", scheme [0] (TFn (tVector (sv 0)) (TTupT [tInt, tVector (sv 0)]))),
      ("Vector.Lin.get", scheme [0] (TFn tInt (TFn (tVector (sv 0)) (TTupT [sv 0, tVector (sv 0)])))),
      ("Vector.Lin.set", scheme [0] (TFn tInt (TFn (sv 0) (TFn (tVector (sv 0)) (tVector (sv 0)))))),
      ("Vector.Lin.at", scheme [0] (TFn tInt (TFn (tVector (sv 0)) (TTupT [sv 0, tVector (sv 0)])))),
      ("Vector.Lin.put", scheme [0] (TFn tInt (TFn (sv 0) (TFn (tVector (sv 0)) (tVector (sv 0)))))),
      ("Vector.Lin.pack", mono (TFn tInt (TFn tInt (TFn (tVector tInt) (TTupT [tStr, tVector tInt]))))),
      ("Vector.Lin.map", scheme [0, 1] (TFn (TFn (sv 0) (sv 1)) (TFn (tVector (sv 0)) (tVector (sv 1))))),
      ("Vector.Lin.mapSame", scheme [0] (TFn (TFn (sv 0) (sv 0)) (TFn (tVector (sv 0)) (tVector (sv 0))))),
      ("Vector.Lin.filter", scheme [0] (TFn (TFn (sv 0) tBool) (TFn (tVector (sv 0)) (tVector (sv 0))))),
      ("Vector.Lin.fold", scheme [0, 1] (TFn (TFn (sv 1) (TFn (sv 0) (sv 1))) (TFn (sv 1) (TFn (tVector (sv 0)) (TTupT [sv 1, tVector (sv 0)]))))),
      ("Vector.Lin.fromList", scheme [0] (TFn (tList (sv 0)) (tVector (sv 0)))),
      ("Vector.Lin.toList", scheme [0] (TFn (tVector (sv 0)) (tList (sv 0)))),
      ("Vector.Lin.free", scheme [0] (TFn (tVector (sv 0)) tUnit)),
      -- the persistent Vector (runtime/vec.c p_*): writes copy, nothing threads
      ("Vector.fromList", scheme [0] (TFn (tList (sv 0)) (tcon "Vector" [sv 0]))),
      ("Vector.toList", scheme [0] (TFn (tcon "Vector" [sv 0]) (tList (sv 0)))),
      ("Vector.len", scheme [0] (TFn (tcon "Vector" [sv 0]) tInt)),
      ("Vector.get", scheme [0] (TFn tInt (TFn (tcon "Vector" [sv 0]) (sv 0)))),
      ("Vector.set", scheme [0] (TFn tInt (TFn (sv 0) (TFn (tcon "Vector" [sv 0]) (tcon "Vector" [sv 0]))))),
      ("Vector.push", scheme [0] (TFn (sv 0) (TFn (tcon "Vector" [sv 0]) (tcon "Vector" [sv 0])))),
      ("Vector.map", scheme [0, 1] (TFn (TFn (sv 0) (sv 1)) (TFn (tcon "Vector" [sv 0]) (tcon "Vector" [sv 1])))),
      ("Vector.fold", scheme [0, 1] (TFn (TFn (sv 1) (TFn (sv 0) (sv 1))) (TFn (sv 1) (TFn (tcon "Vector" [sv 0]) (sv 1))))),
      ("Vector.filter", scheme [0] (TFn (TFn (sv 0) tBool) (TFn (tcon "Vector" [sv 0]) (tcon "Vector" [sv 0])))),
      ("Vector.Lin.freeze", scheme [0] (TFn (tVector (sv 0)) (tcon "Vector" [sv 0]))),
      ("Vector.Lin.split", scheme [0] (TFn tInt (TFn (tVector (sv 0)) (TTupT [tVector (sv 0), tVector (sv 0)])))),
      -- std/vector's sortWith engine: in place, stable, by std/order's Ordering
      -- (vec.c h_sortWith; a free result type for the same reason as
      -- sortListWith).  std/vector is the caller.
      ("sortVecWith", scheme [0, 1] (TFn (TFn (sv 0) (TFn (sv 0) (sv 1))) (TFn (tVector (sv 0)) (tVector (sv 0))))),
      ("Vector.Lin.dup", scheme [0] (TFn (tVector (sv 0)) (TTupT [tVector (sv 0), tVector (sv 0)]))),
      ("Vector.Lin.copyInto", scheme [0] (TFn (tVector (sv 0)) (TFn (tVector (sv 0)) (TTupT [tVector (sv 0), tVector (sv 0)])))),
      -- std/map's Map 1 engine (runtime/vec.c, the MapLin section): a linear
      -- hash table keyed by Int or String.  Every operation consumes the map
      -- and hands it back; reads answer (result, map).  std/map.fpr's Map.Lin is
      -- the caller (docs/2026-11-10-MUTMAP.md).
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
      -- std/fixedmap's engine: the same table with an entry limit; a new
      -- key past it is refused (0), never grown into (docs/2026-11-10-MUTMAP.md)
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
      ("Vector.Lin.iota", mono (TFn tInt (tVector tInt))),
      ("Vector.Lin.axpb", mono (TFn tInt (TFn tInt (TFn (tVector tInt) (tVector tInt))))),
      ("Vector.Lin.shr", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.minS", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.maxS", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.ges", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipAdd", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.dot", mono (TFn (tVector tInt) (TFn (tVector tInt) tInt))),
      ("Vector.Lin.scale", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipMul", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipMin", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipLt", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipDiv", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.gather", mono (TFn (tVector tInt) (TFn (tVector tInt) (TTupT [tVector tInt, tVector tInt])))),
      ("Vector.Lin.blend", mono (TFn (tVector tInt) (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt))))),
      ("Vector.Lin.slice", mono (TFn tInt (TFn tInt (TFn (tVector tInt) (TTupT [(tVector tInt), (tVector tInt)]))))),
      ("Vector.Lin.burst", mono (TFn tInt (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt))))),
      ("Vector.Lin.zipSub", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipEq", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.zipMax", mono (TFn (tVector tInt) (TFn (tVector tInt) (tVector tInt)))),
      ("Vector.Lin.absv", mono (TFn (tVector tInt) (tVector tInt))),
      ("Vector.Lin.eqS", mono (TFn tInt (TFn (tVector tInt) (tVector tInt)))),
      -- floats (raw-bits payloads; see runtime.c's float essay)
      ("f64frombits", mono (TFn tInt (TFn tInt tF64))),
      ("f32frombits", mono (TFn tInt tF32)),
      ("myPid", mono (TFn tInt tInt)),
      ("F64.sqrt", mono (TFn tF64 tF64)),
      ("F64.log", mono (TFn tF64 tF64)),
      ("F64.log2", mono (TFn tF64 tF64)),
      ("F64.exp", mono (TFn tF64 tF64)),
      ("F64.sin", mono (TFn tF64 tF64)),
      ("F64.cos", mono (TFn tF64 tF64)),
      ("F64.tan", mono (TFn tF64 tF64)),
      ("F64.asin", mono (TFn tF64 tF64)),
      ("F64.acos", mono (TFn tF64 tF64)),
      ("F64.atan", mono (TFn tF64 tF64)),
      ("F64.atan2", mono (TFn tF64 (TFn tF64 tF64))),
      ("F64.pow", mono (TFn tF64 (TFn tF64 tF64))),
      ("F64.ofInt", mono (TFn tInt tF64)),
      ("F64.toInt", mono (TFn tF64 (tcon "Option" [tInt]))),
      ("F64.ofF32", mono (TFn tF32 tF64)),
      ("F64.str", mono (TFn tF64 tStr)),
      ("F32.sqrt", mono (TFn tF32 tF32)),
      ("F32.log", mono (TFn tF32 tF32)),
      ("F32.log2", mono (TFn tF32 tF32)),
      ("F32.exp", mono (TFn tF32 tF32)),
      ("F32.sin", mono (TFn tF32 tF32)),
      ("F32.cos", mono (TFn tF32 tF32)),
      ("F32.tan", mono (TFn tF32 tF32)),
      ("F32.asin", mono (TFn tF32 tF32)),
      ("F32.acos", mono (TFn tF32 tF32)),
      ("F32.atan", mono (TFn tF32 tF32)),
      ("F32.atan2", mono (TFn tF32 (TFn tF32 tF32))),
      ("F32.pow", mono (TFn tF32 (TFn tF32 tF32))),
      ("F32.ofInt", mono (TFn tInt tF32)),
      ("F32.toInt", mono (TFn tF32 (tcon "Option" [tInt]))),
      ("F32.ofF64", mono (TFn tF64 tF32)),
      ("F32.str", mono (TFn tF32 tStr)),
      -- I32: exact wrapping 32-bit arithmetic. Distinct from Int even
      -- where its runtime representation is a tagged integer (RV64).
      ("I32.+", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.-", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.*", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32./", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.<", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.>", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.<=", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.>=", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.==", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.!=", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.ofInt", mono (TFn tInt (tcon "Option" [tI32]))),
      ("I32.ofIntU", mono (TFn tInt (tcon "Option" [tI32]))),
      ("I32.truncN", mono (TFn tInt tI32)),
      ("I32.toInt", mono (TFn tI32 (tcon "Result" [tInt, tStr]))),
      ("I32.toIntU", mono (TFn tI32 (tcon "Result" [tInt, tStr]))),
      ("I32.truncNI64", mono (TFn tI64 tI32)),
      ("I32.toI64", mono (TFn tI32 tI64)),
      ("I32.toI64U", mono (TFn tI32 tI64)),
      ("I32.toF32", mono (TFn tI32 tF32)),
      ("I32.toF32U", mono (TFn tI32 tF32)),
      ("I32.toF64", mono (TFn tI32 tF64)),
      ("I32.toF64U", mono (TFn tI32 tF64)),
      ("I32.ofF32", mono (TFn tF32 (tcon "Result" [tI32, tStr]))),
      ("I32.ofF32U", mono (TFn tF32 (tcon "Result" [tI32, tStr]))),
      ("I32.ofF64", mono (TFn tF64 (tcon "Result" [tI32, tStr]))),
      ("I32.ofF64U", mono (TFn tF64 (tcon "Result" [tI32, tStr]))),
      ("I32.ofF32Bits", mono (TFn tF32 tI32)),
      ("I32.toF32Bits", mono (TFn tI32 tF32)),
      ("I32.str", mono (TFn tI32 tStr)),
      ("I32.strU", mono (TFn tI32 tStr)),
      ("I32.hex", mono (TFn tI32 tStr)),
      ("I32.parse", mono (TFn tStr (tcon "Result" [tI32, tStr]))),
      ("I32.mod", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.quot", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.rem", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.divU", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.remU", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.ltU", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.gtU", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.leU", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.geU", mono (TFn tI32 (TFn tI32 tBool))),
      ("I32.and", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.or", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.xor", mono (TFn tI32 (TFn tI32 tI32))),
      ("I32.not", mono (TFn tI32 tI32)),
      ("I32.neg", mono (TFn tI32 tI32)),
      ("I32.shl", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.shrU", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.shr", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.rotl", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.rotr", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.setBit", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.clearBit", mono (TFn tI32 (TFn tInt tI32))),
      ("I32.testBit", mono (TFn tI32 (TFn tInt tBool))),
      ("I32.mask", mono (TFn tInt (TFn tInt tI32))),
      ("I32.clz", mono (TFn tI32 tInt)),
      ("I32.ctz", mono (TFn tI32 tInt)),
      ("I32.popcnt", mono (TFn tI32 tInt)),
      -- I64 (raw 64-bit; wraps).  Operators come from the site resolution.
      ("I64.ofInt", mono (TFn tInt (tcon "Option" [tI64]))),
      ("I64.ofIntU", mono (TFn tInt (tcon "Option" [tI64]))),
      ("I64.truncN", mono (TFn tInt tI64)),
      ("I64.toInt", mono (TFn tI64 tInt)),
      ("I64.fromParts", mono (TFn tInt (TFn tInt tI64))),
      ("I64.hi", mono (TFn tI64 tInt)),
      ("I64.lo", mono (TFn tI64 tInt)),
      ("I64.fromI32s", mono (TFn tI32 (TFn tI32 tI64))),
      ("I64.hi32", mono (TFn tI64 tI32)),
      ("I64.lo32", mono (TFn tI64 tI32)),
      ("I64.toF64", mono (TFn tI64 tF64)),
      ("I64.toF64U", mono (TFn tI64 tF64)),
      ("I64.ofF64", mono (TFn tF64 (tcon "Result" [tI64, tStr]))),
      ("I64.ofF64U", mono (TFn tF64 (tcon "Result" [tI64, tStr]))),
      ("I64.ofF64Bits", mono (TFn tF64 tI64)),
      ("I64.toF64Bits", mono (TFn tI64 tF64)),
      ("I64.str", mono (TFn tI64 tStr)),
      ("I64.strU", mono (TFn tI64 tStr)),
      ("I64.hex", mono (TFn tI64 tStr)),
      ("I64.parse", mono (TFn tStr (tcon "Result" [tI64, tStr]))),
      ("I64.mod", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.quot", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.rem", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.divU", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.remU", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.ltU", mono (TFn tI64 (TFn tI64 tBool))),
      ("I64.gtU", mono (TFn tI64 (TFn tI64 tBool))),
      ("I64.leU", mono (TFn tI64 (TFn tI64 tBool))),
      ("I64.geU", mono (TFn tI64 (TFn tI64 tBool))),
      ("I64.and", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.or", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.xor", mono (TFn tI64 (TFn tI64 tI64))),
      ("I64.not", mono (TFn tI64 tI64)),
      ("I64.neg", mono (TFn tI64 tI64)),
      ("I64.shl", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.shrU", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.shr", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.rotl", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.rotr", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.setBit", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.clearBit", mono (TFn tI64 (TFn tInt tI64))),
      ("I64.testBit", mono (TFn tI64 (TFn tInt tBool))),
      ("I64.mask", mono (TFn tInt (TFn tInt tI64))),
      ("I64.clz", mono (TFn tI64 tInt)),
      ("I64.ctz", mono (TFn tI64 tInt)),
      ("I64.popcnt", mono (TFn tI64 tInt)),
      -- process / system seam (fpr_g_ HAL)
      ("Sys.sleepUs", mono (TFn tInt tUnit)),
      ("Sys.arena", scheme [0] (TFn (TFn tUnit (sv 0)) (sv 0))),
      -- A value-state loop: each step has a scratch arena; only the next
      -- state survives. Mutable buffers use loopWith's explicit ownership.
      ("Sys.loop", scheme [0] (TFn (sv 0) (TFn (TFn (sv 0) (TTupT [tBool, sv 0])) (sv 0)))),
      -- a loop whose every step is an arena (runtime.c): the state is
      -- copied out step to step, the one linear Vector threads through
      -- by identity; memory is the live state however long it runs
      ("Sys.loopWith", scheme [0, 1] (TFn (tVector (sv 1)) (TFn (sv 0) (TFn (TFn (sv 0) (TFn (tVector (sv 1)) (TTupT [tBool, sv 0, tVector (sv 1)]))) (TTupT [sv 0, tVector (sv 1)]))))),
      ("heapUsed", mono (TFn tUnit tInt)),
      -- bit ops: band/bor/bxor are Int->Int->Int; BITTEST returns Bool
      ("band", mono (TFn tInt (TFn tInt tInt))),
      ("bor", mono (TFn tInt (TFn tInt tInt))),
      ("bxor", mono (TFn tInt (TFn tInt tInt))),
      ("BITSET", mono (TFn tInt (TFn tInt tInt))),
      ("BITCLEAR", mono (TFn tInt (TFn tInt tInt))),
      ("BITTEST", mono (TFn tInt (TFn tInt tBool))),
      ("BITMASK", mono (TFn tInt (TFn tInt tInt))),
      ("BITSHIFTL", mono (TFn tInt (TFn tInt tInt))),
      ("BITSHIFTR", mono (TFn tInt (TFn tInt tInt))),
      -- device / register access: device : String -> Device (opaque)
      ("device", scheme [0] (TFn tStr (sv 0))),
      ("reg8", scheme [0, 1] (TFn (sv 0) (TFn tInt (sv 1)))),
      ("reg32", scheme [0, 1] (TFn (sv 0) (TFn tInt (sv 1)))),
      -- ARC / process introspection + control
      -- debug/test only (ARC amendment A4): the runtime's live message-lifetime
      -- entries, which Base does not specify; fpr commit refuses it
      ("Debug.arcLive", scheme [0] (TFn (sv 0) tInt)),
      ("drop", scheme [0] (TFn (sv 0) tUnit)),
      ("keep", scheme [0] (TFn (sv 0) (sv 0))),
      ("kill", mono (TFn tInt tUnit)),
      ("hartId", mono (TFn tInt tInt)),
      -- device interrupts -> actor messages (actors.c irq bridge):
      -- bind a PLIC source to an actor (deliveries arrive as plain
      -- Int messages); ack re-arms the claimed-and-masked source
      -- interrupt routing: the table and Sys.irqBind/irqUnbind are FP-RISC
      -- (core/prelude.fpr); these are the mechanism under them (actors.c)
      ("Sys.irqInstall", mono (TFn tInt tBool)),
      ("Sys.irqRouter", mono (TFn tUnit tInt)),
      ("Sys.irqOpen", mono (TFn tInt tUnit)),
      ("Sys.irqDeliver", mono (TFn tInt (TFn tInt (tcon "Result" [tUnit, tStr])))),
      ("Sys.irqTarget", mono (TFn tInt tUnit)),
      ("Sys.irqAck", mono (TFn tInt tUnit)),
      -- the CLINT timer bridge (actors.c tmr_drain): bind Timer.qa's
      -- actor (answers 1 = hardware timer present, 0 = host fallback);
      -- arm the ONE deadline, a DELTA in CLINT ticks -- once due, a
      -- bare Int lands in the bound actor's mailbox
      ("Sys.timerBind", mono (TFn tInt tInt)),
      ("Sys.timerArm", mono (TFn tInt tUnit)),
      ("schedTau", mono (TFn tInt tInt)),
      ("schedSetTau", mono (TFn tInt tUnit)),
      ("schedMaxWait", mono (TFn tInt tInt)),
      ("schedSteals", mono (TFn tInt tInt)),
      ("harts", mono (TFn tInt tInt)),
      ("fuelPreempts", mono (TFn tInt tInt)),
      ("fuelQuantum", mono (TFn tInt tInt)),
      ("receiveFrom", scheme [0] (TFn tInt (TFn tInt (sv 0)))),
      ("substr", mono (TFn tStr (TFn tInt (TFn tInt tStr)))),
      -- Sol's names and contracts (Sol/Infer.hs): byte strings, 0-based, -1 = not found
      ("strJoin", mono (TFn tStr (TFn (TAp (TC "List") tStr) tStr))),
      ("strCompare", mono (TFn tStr (TFn tStr tInt))), -- byte order, -1/0/1 (runtime.c g_strCompare)
      -- std/string's byte scans (runtime.c g_strFindByte/g_strFindSpace/g_strDigits):
      -- charFrom s c i n, wordEnd s pos n, digitsGo s i n 0, answered and trapped as
      -- their FP-RISC loops were
      ("strFindByte", mono (TFn tStr (TFn tInt (TFn tInt (TFn tInt tInt))))),
      ("strFindSpace", mono (TFn tStr (TFn tInt (TFn tInt tInt)))),
      ("strDigits", mono (TFn tStr (TFn tInt (TFn tInt tInt)))),
      -- a constructor cell by field number (runtime.c g_nodeGet; std/map's
      -- trie node): a node whose fields are all of its own type, so a child
      -- read or stored is typed as the node is.  std only.
      ("nodeGet", scheme [0] (TFn tInt (TFn (sv 0) (sv 0)))),
      ("nodeWith", scheme [0] (TFn tInt (TFn tInt (TFn (sv 0) (TFn (sv 0) (sv 0)))))),
      ("nodeSet", scheme [0] (TFn tInt (TFn (sv 0) (TFn (sv 0) (sv 0))))),
      -- List.sortWith's engine (runtime.c): a stable merge sort in C calling the
      -- comparator; its answer is std/order's Ordering, which
      -- this table cannot name, hence the free result type.  std/list is the caller.
      ("sortListWith", scheme [0, 1] (TFn (TFn (sv 0) (TFn (sv 0) (sv 1))) (TFn (TAp (TC "List") (sv 0)) (TAp (TC "List") (sv 0))))),
      -- block device + net (bytes/words; loosely typed payloads)
      -- GPU tier (runtime/posix/gfx.c: scene-driven render function)
      -- Mod runtime resolution (remote calling).  runtime/mod.c is the
      -- registry and a row reader (table -1 = the image's own); the lookup
      -- and compatibility policy (Mod.find, findAt, resolve, has, compatAt)
      -- is core/prelude.fpr
      ("Mod.fn", scheme [0] (TFn tStr (TFn tStr (sv 0)))),
      ("Mod.rows", mono (TFn tInt tInt)),
      ("Mod.rowHash", mono (TFn tInt (TFn tInt tStr))),
      ("Mod.rowName", mono (TFn tInt (TFn tInt tStr))),
      ("Mod.rowIface", mono (TFn tInt (TFn tInt tStr))),
      ("Mod.rowFn", scheme [0] (TFn tInt (TFn tInt (sv 0)))),
      ("Mod.rowArity", mono (TFn tInt (TFn tInt tInt))),
      ("Mod.plugs", scheme [0] (TFn tInt tInt)),
      ("Sys.mtime", mono (TFn tUnit tInt)),
      ("Sys.uptimeMs", mono (TFn tUnit tInt)),
      ("Mod.hashAt", mono (TFn tInt tStr)),
      ("Sys.actLive", scheme [0] (TFn tInt tInt)),
      ("Sys.nextId", mono (TFn tUnit tInt)),
      ("Sys.actInfo", scheme [0] (TFn tInt (sv 0))),
      -- the logs: the rings, echo and Sys.logAt/logSeq/logSnap/logKeep and
      -- log/logWarn/logErr are a log actor in core/prelude.fpr; these are
      -- C's staged lines (panics, failures, host threads) and its slot
      ("Sys.logStage", mono (TFn tInt (TFn tStr tUnit))),
      ("Sys.logStaged", mono (TFn tUnit (TTupT [tInt, tList (TTupT [tInt, tStr])]))),
      ("Sys.logInstall", mono (TFn tInt tBool)),
      ("Sys.logger", mono (TFn tUnit tInt)),
      ("Sys.memStats", scheme [0] (TFn tInt (sv 0))),
      ("Sys.memInfo", mono (TFn tInt (tList tInt))),
      ("Sys.spawnApp", scheme [0] (TFn (TFn tInt (sv 0)) tInt)),
      ("Sys.stkStats", scheme [0] (TFn tInt (sv 0))),
      ("Sys.growLog", scheme [0] (TFn tInt (sv 0))),
      ("Sys.poolReset", scheme [0] (TFn tInt (sv 0))),
      ("Mod.detachLast", mono (TFn tUnit tUnit)),
      ("Sys.harts", mono (TFn tUnit tInt))
    ]

builtinCons' :: TEnv
builtinCons' =
  M.fromList
    [ ("Unit", mono tUnit),
      ("True", mono tBool),
      ("False", mono tBool),
      ("Nil", scheme [0] (tList (sv 0))),
      ("Cons", scheme [0] (TFn (sv 0) (TFn (tList (sv 0)) (tList (sv 0))))),
      ("Ok", scheme [0, 1] (TFn (sv 0) (tcon "Result" [sv 0, sv 1]))),
      ("Err", scheme [0, 1] (TFn (sv 1) (tcon "Result" [sv 0, sv 1]))),
      ("None", scheme [0] (tcon "Option" [sv 0])),
      ("Some", scheme [0] (TFn (sv 0) (tcon "Option" [sv 0]))),
      ("Tup2", scheme [0, 1] (TFn (sv 0) (TFn (sv 1) (TTupT [sv 0, sv 1])))),
      ("Tup3", scheme [0, 1, 2] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TTupT [sv 0, sv 1, sv 2]))))),
      ("Tup4", scheme [0, 1, 2, 3] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TFn (sv 3) (TTupT [sv 0, sv 1, sv 2, sv 3])))))),
      ("Tup5", scheme [0, 1, 2, 3, 4] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TFn (sv 3) (TFn (sv 4) (TTupT [sv 0, sv 1, sv 2, sv 3, sv 4]))))))),
      ("Tup6", scheme [0, 1, 2, 3, 4, 5] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TFn (sv 3) (TFn (sv 4) (TFn (sv 5) (TTupT [sv 0, sv 1, sv 2, sv 3, sv 4, sv 5])))))))),
      ("Tup7", scheme [0, 1, 2, 3, 4, 5, 6] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TFn (sv 3) (TFn (sv 4) (TFn (sv 5) (TFn (sv 6) (TTupT [sv 0, sv 1, sv 2, sv 3, sv 4, sv 5, sv 6]))))))))),
      ("Tup8", scheme [0, 1, 2, 3, 4, 5, 6, 7] (TFn (sv 0) (TFn (sv 1) (TFn (sv 2) (TFn (sv 3) (TFn (sv 4) (TFn (sv 5) (TFn (sv 6) (TFn (sv 7) (TTupT [sv 0, sv 1, sv 2, sv 3, sv 4, sv 5, sv 6, sv 7]))))))))))
    ]

-- ---- profile parameterization ----------------------------------------------
-- ONE inference engine, per-profile surfaces (the un-forking of
-- Sol/Infer.hs): everything that genuinely differs between the AOT
-- tiers and HostedBytecode rides here.  The float story needs no flag
-- -- float literals splice to f64frombits/f32frombits calls, and the
-- PROFILE'S TABLE types those (F64/F32 for AOT, Int-is-Numeric for
-- sol), so the width sites resolve to plain ops under sol's table and
-- the rewritten AST comes out exactly as sol's old engine produced.
aotProf :: IProf
aotProf = IProf builtinEnv False False True True Nothing


-- the BUILTIN prims' linearity shapes, derived from builtinEnv itself
-- so this table can never drift from the types: Vector.push consumes and
-- returns a Vector because its type says so, and any prim added later
-- participates automatically.  Full-spine peel: prims are first-order
-- at the top level. Higher-order arguments remain TFn/shape LU; this does
-- not yet express whether a callback carries a single-use capture.
builtinLinShapes :: [Name] -> M.Map Name ([LShape], LShape)
builtinLinShapes = builtinLinShapesFor builtinEnv

-- What a typed mailbox answers is owned when its messages are: the receive
-- verbs keep their type variable (Infer.Handles), so a Vector taken from a
-- `Self (Vector 1 Int)` is used once. An Int handle says nothing about it.
receiveLinShapes :: [Name] -> [Name] -> M.Map Name ([LShape], LShape)
receiveLinShapes answers linNs = M.fromList
  [ (n, (map (sourceShapeT answers linNs) ps, sourceShapeT answers linNs r))
    | (n, Forall _ _ t) <- M.toList typedHandles, "receive" `isPrefixOf` n, let (ps, r) = peel t ]
  where
    peel (TFn a b) = let (as, r) = peel b in (a : as, r)
    peel t = ([], t)

-- the same derivation over another frontend's primitive table (Sol's
-- list schemes `map` / `filter` / `foldl` are not native primitives)
builtinLinShapesFor :: TEnv -> [Name] -> M.Map Name ([LShape], LShape)
builtinLinShapesFor env linNs =
  -- sendLinear MOVES its payload: the polymorphic type would derive LU
  -- under the current coarse treatment of quantified vars, but move semantics is the
  -- verb's whole meaning, so the consume is declared here explicitly --
  -- passing a linear value consumes it exactly like Vector.free does.
  -- A primitive has no body to derive constraints from, so its type
  -- variables stay unrestricted (eraseVars): `print t` consumes the owner
  -- as before, and `keep` keeps its deliberate-escape meaning.
  M.insert "sendLinear" ([LU, LL], LU) $
  M.fromList
    [ (n, (zipWith (param n) [0 ..] ps, eraseVars (linShapeT linNs r)))
      | (n, Forall _ _ t) <- M.toList env,
        let (ps, r) = peelFn t
    ]
  where
    -- a primitive that runs its callback repeatedly keeps the callback
    -- symbolic; the checker seeds "must be unrestricted" for it
    param n i p = case p of
      TFn _ _ | n `elem` repeatedCallbackPrims -> fnParamShape i (arrows p)
      _ -> eraseVars (linShapeT linNs p)
    arrows (TFn _ b) = 1 + arrows b
    arrows _ = 0 :: Int
    peelFn (TFn a b) = let (as, r) = peelFn b in (a : as, r)
    peelFn t = ([], t)

