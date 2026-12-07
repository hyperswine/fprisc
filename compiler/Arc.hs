{-# LANGUAGE LambdaCase #-}
-- Conservative, first-order ownership lowering. Input is lambda-lifted Core.
-- Managed local bindings own a reference; evaluating one produces a retained
-- reference. Calls/constructors consume their arguments and return owned values.
-- Cleanup is sequenced before tail transfers, never after them.
module Arc
  ( lowerArc,
    lowerArcWith,
    lowerArcWithOptions,
    lowerArcWithLayouts,
    lowerArcWithEvidence,
    lowerArcWithProductEvidence,
    lowerRawWithEvidence,
    lowerRawWithProductEvidence,
    lowerRawWithLayouts,
    arcExterns,
    arcRev,
    primitiveContracts,
  ) where

import Control.Monad (unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Interrupt (checkInterruptWithProducts, checkRawUnitWithProducts, checkLoweredProducts, rawRoots)
import Representation (representWithProductLayouts)
import qualified Arc.Products as Products
import qualified Arc.Uniform as Uniform
import Representation.Types
import Core.Syntax (Core(..), Prog, spineOf)

-- Closed set of audited borrowed-input primitives with owned-result adapters.
-- The third component names the generated C adapter, not the original ABI.
primitiveContracts :: [(String, Int, String)]
primitiveContracts =
  [("+",2,"add"),("-",2,"sub"),("*",2,"mul"),("/",2,"div"),
   ("==",2,"eq"),("!=",2,"ne"),("<",2,"lt"),(">",2,"gt"),
   ("<=",2,"le"),(">=",2,"ge"),("print",1,"print"),("str",1,"str"),
   ("strcat",2,"strcat"),("String.len",1,"strlen"),("error",1,"error"),
   ("intMax",1,"intMax"),("intMin",1,"intMin"),
   ("$trmc.setTail",2,"trmcSetTail")]
  ++ [("$uniform."++direction++kind,1,"uniform"++capital++kind)
      | (direction,capital)<-[("box","Box"),("unbox","Unbox")],kind<-["Word","Addr","F64","F32"]]
  ++ [("$uniform."++direction++kind,arity,"uniform"++capital++kind)
      | (direction,capital)<-[("box","Box"),("unbox","Unbox")],(kind,arity)<-[("Aggregate",3),("Managed",1)]]
  ++ [("$uniform.unbox"++kind,arity,"uniformUnbox"++kind)
      | (kind,arity)<-[("Tagged",1),("Text",1),("Data",2)]]
  ++ [("$uniform.project",2,"uniformProject"),("$uniform.tagEq",3,"uniformTagEq")]
  ++ [("Addr." ++ n,a,"addr" ++ n) | (n,a) <-
       [("ofI64",1),("toI64",1),("add",2),("null",1),("eq",2)]]
  ++ [("Mem." ++ n,a,"mem" ++ n) | (n,a) <-
       [("read8",1),("read16",1),("read32",1),("read64",1),
        ("write8",2),("write16",2),("write32",2),("write64",2),
        ("atomicExchange",2),("compareExchange",3),("alloc",1),("realloc",2),("free",1),("fence",1),("liveAllocations",1)]]

  ++ [("CPU." ++ n,a,"cpu" ++ n) | (n,a) <-
       [("csrRead",1),("csrWrite",2),("irqSave",1),("irqRestore",1),
        ("irqEnable",1),("wait",1),("instructionFence",1)]]

  ++ [("F64.+",2,"F64add"),
      ("F64.-",2,"F64sub"),
      ("F64.*",2,"F64mul"),
      ("F64./",2,"F64div"),
      ("F64.<",2,"F64lt"),
      ("F64.>",2,"F64gt"),
      ("F64.<=",2,"F64le"),
      ("F64.>=",2,"F64ge"),
      ("F64.==",2,"F64eq"),
      ("F64.!=",2,"F64ne"),
      ("F64.sqrt",1,"F64sqrt"),
      ("F64.ofInt",1,"F64ofInt"),
      ("F64.toInt",1,"F64toInt"),
      ("F64.str",1,"F64str"),
      ("F64.log",1,"F64log"),
      ("F64.log2",1,"F64log2"),
      ("F64.exp",1,"F64exp"),
      ("F64.pow",2,"F64pow"),
      ("F64.sin",1,"F64sin"),
      ("F64.cos",1,"F64cos"),
      ("F64.tan",1,"F64tan"),
      ("F64.asin",1,"F64asin"),
      ("F64.acos",1,"F64acos"),
      ("F64.atan",1,"F64atan"),
      ("F64.atan2",2,"F64atan2"),
      ("F32.+",2,"F32add"),
      ("F32.-",2,"F32sub"),
      ("F32.*",2,"F32mul"),
      ("F32./",2,"F32div"),
      ("F32.<",2,"F32lt"),
      ("F32.>",2,"F32gt"),
      ("F32.<=",2,"F32le"),
      ("F32.>=",2,"F32ge"),
      ("F32.==",2,"F32eq"),
      ("F32.!=",2,"F32ne"),
      ("F32.sqrt",1,"F32sqrt"),
      ("F32.ofInt",1,"F32ofInt"),
      ("F32.toInt",1,"F32toInt"),
      ("F32.str",1,"F32str"),
      ("F32.log",1,"F32log"),
      ("F32.log2",1,"F32log2"),
      ("F32.exp",1,"F32exp"),
      ("F32.pow",2,"F32pow"),
      ("F32.sin",1,"F32sin"),
      ("F32.cos",1,"F32cos"),
      ("F32.tan",1,"F32tan"),
      ("F32.asin",1,"F32asin"),
      ("F32.acos",1,"F32acos"),
      ("F32.atan",1,"F32atan"),
      ("F32.atan2",2,"F32atan2"),
      ("f64frombits",2,"f64frombits"),
      ("f32frombits",1,"f32frombits"),
      ("F64.ofF32",1,"F64ofF32"),
      ("F32.ofF64",1,"F32ofF64")]
  ++ [("I32." ++ n,a,"I32" ++ adapter) | (n,a,adapter) <-
       [("+",2,"add"),("-",2,"sub"),("*",2,"mul"),("/",2,"div"),
        ("<",2,"lt"),(">",2,"gt"),("<=",2,"le"),(">=",2,"ge"),("==",2,"eq"),("!=",2,"ne"),
        ("rem",2,"rem"),("divU",2,"divU"),("remU",2,"remU"),
        ("ltU",2,"ltU"),("gtU",2,"gtU"),("leU",2,"leU"),("geU",2,"geU"),
        ("and",2,"and"),("or",2,"or"),("xor",2,"xor"),("not",1,"not"),("neg",1,"neg"),
        ("shl",2,"shl"),("shr",2,"shr"),("sar",2,"sar"),("rotl",2,"rotl"),("rotr",2,"rotr"),
        ("setBit",2,"setBit"),("clearBit",2,"clearBit"),("testBit",2,"testBit"),("mask",2,"mask"),
        ("clz",1,"clz"),("ctz",1,"ctz"),("popcnt",1,"popcnt"),
        ("ofInt",1,"ofInt"),("ofIntU",1,"ofIntU"),("trunc",1,"trunc"),("toInt",1,"toInt"),("toIntU",1,"toIntU"),
        ("ofI64",1,"ofI64"),("toI64",1,"toI64"),("toI64U",1,"toI64U"),
        ("str",1,"str"),("strU",1,"strU"),("hex",1,"hex"),("parse",1,"parse")]]
  ++ [("I64." ++ n,a,"I64" ++ adapter) | (n,a,adapter) <-
       [("+",2,"add"),("-",2,"sub"),("*",2,"mul"),("/",2,"div"),
        ("mod",2,"mod"),("quot",2,"quot"),("rem",2,"rem"),("divU",2,"divU"),("remU",2,"remU"),
        ("<",2,"lt"),(">",2,"gt"),("<=",2,"le"),(">=",2,"ge"),("==",2,"eq"),("!=",2,"ne"),
        ("ltU",2,"ltU"),("gtU",2,"gtU"),("leU",2,"leU"),("geU",2,"geU"),
        ("and",2,"and"),("or",2,"or"),("xor",2,"xor"),("not",1,"not"),("neg",1,"neg"),
        ("shl",2,"shl"),("shr",2,"shr"),("sar",2,"sar"),("rotl",2,"rotl"),("rotr",2,"rotr"),
        ("setBit",2,"setBit"),("clearBit",2,"clearBit"),("testBit",2,"testBit"),("mask",2,"mask"),
        ("clz",1,"clz"),("ctz",1,"ctz"),("popcnt",1,"popcnt"),
        ("ofInt",1,"ofInt"),("ofIntU",1,"ofIntU"),("trunc",1,"trunc"),("toInt",1,"toInt"),
        ("str",1,"str"),("strU",1,"strU"),("hex",1,"hex"),("parse",1,"parse")]]

arcExterns :: M.Map String Int
arcExterns = M.fromList $ [("$arc.retain",1),("$arc.release",1),("$arc.setLayout",2),("$arc.rawEq",2),("$arc.rawNe",2),("$arc.wordStr",1),("$arc.wordPrint",1)] ++
  [("$arc.F64print",1),("$arc.F32print",1)] ++
  [("$arc." ++ adapter,arity) | (_,arity,adapter) <- primitiveContracts]

-- Bump when ownership lowering or its runtime ABI changes: keys unit caches.
arcRev :: Int
arcRev = 28

lowerArc :: M.Map String Int -> Prog -> Either String Prog
lowerArc = lowerArcWith M.empty

lowerArcWith :: M.Map String CallSignature -> M.Map String Int -> Prog -> Either String Prog
lowerArcWith declarations external input =
  fst <$> lowerArcWithOptions True S.empty declarations external input

lowerArcWithOptions :: Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerArcWithOptions = lowerArcWithLayouts M.empty

lowerArcWithLayouts :: LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerArcWithLayouts=lowerArcWithEvidence M.empty

lowerArcWithEvidence :: M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerArcWithEvidence=lowerArcWithProductEvidence 0

lowerArcWithProductEvidence :: Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerArcWithProductEvidence = lowerUnit OwnedUnit

-- a raw unit: representation kinds as under --arc (Word/Addr/floats
-- unboxed, prims through the raw adapters), the allocation-free contract
-- on every function (Interrupt.checkRawUnit), and NO ownership
-- instrumentation -- nothing here owns anything
lowerRawWithLayouts :: LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerRawWithLayouts=lowerRawWithEvidence M.empty

lowerRawWithEvidence :: M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerRawWithEvidence=lowerRawWithProductEvidence 0

lowerRawWithProductEvidence :: Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerRawWithProductEvidence = lowerUnit RawUnit

data UnitMode = OwnedUnit | RawUnit deriving Eq

lowerUnit :: UnitMode -> Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerUnit mode capacity evidence layouts typeSpec pinned declarations _external input = do
  let shapes = productLayouts capacity layouts
      exposed = exposeConstructors shapes evidence layouts input
      instrument = mode == OwnedUnit
  (signatures, entries) <- case mode of
    OwnedUnit -> Uniform.entriesWithLayouts layouts pinned declarations exposed
    RawUnit -> pure (declarations, exposed)
  ((prog,ann,paramKinds,immortals,immortalArgs,scalars,decls),products) <-
    representWithProductLayouts shapes evidence layouts typeSpec pinned signatures entries
  let values = productValues products
  case mode of
    OwnedUnit -> checkInterruptWithProducts scalars values prog
    RawUnit -> checkRawUnitWithProducts scalars values pinned prog
  result <- Products.lowerProducts instrument pinned prog ann paramKinds immortals immortalArgs scalars products primitiveContracts
  unless (M.null values) $ do
    let roots = case mode of
          OwnedUnit -> ["machineInterrupt" | M.member "machineInterrupt" result]
          RawUnit -> map (Products.productEntryName pinned products) (rawRoots pinned prog)
    checkLoweredProducts instrument primitiveContracts roots result
  let managedMain = instrument && maybe True ((== Managed) . (ann M.!)) (snd <$> M.lookup "main" prog)
  pure (M.insert "$arc.mainManaged" ([],CInt (if managedMain then 1 else 0)) result, decls)

-- Only the builtin pipeline, after scheduling decisions, may expose these
-- exact constructor bodies. No effect, entry tick or boundary adapter is
-- copied or dropped. The checked definition establishes eligible nominal ids;
-- the solver still selects each instantiated layout (including boxed ones).
exposeConstructors :: M.Map String ProductShape -> M.Map String Rep -> LayoutTable -> Prog -> Prog
exposeConstructors shapes evidence layouts input=M.map (\(ps,b)->(ps,walk (S.fromList ps) b)) input
  where
    eligible=S.fromList ([(tid,v) | ScalarLayoutDef tid v _<-M.elems layouts]
      ++ [(tid,v) | shape<-M.elems shapes,let (tid,v,_)=productParts shape])
    stubs=M.mapMaybe (\(ps,b)->case strip b of
      CMk tid v fs | S.member (tid,v) eligible,map strip fs==map CVar ps->Just (tid,v,length ps)
      _->Nothing) input
    strip (CApp (CVar marker) value) | M.member marker evidence=strip value
    strip value=value
    walk bound e=case e of
      CApp f x->case spineOf e of
        (CVar n,args) | S.notMember n bound,Just (tid,v,arity)<-M.lookup n stubs,arity==length args->
          CMk tid v (map (walk bound) args)
        _->CApp (walk bound f) (walk bound x)
      CLet n a b->CLet n (walk bound a) (walk (S.insert n bound) b)
      CIf c a b->CIf (walk bound c) (walk bound a) (walk bound b)
      CMk t v fs->CMk t v (map (walk bound) fs)
      CProj i x->CProj i (walk bound x)
      CTagEq t v x->CTagEq t v (walk bound x)
      CLam ps b->CLam ps (walk (bound `S.union` S.fromList ps) b)
      _->e
