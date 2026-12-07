{-# LANGUAGE LambdaCase #-}
-- Runtime layout vocabulary shared by native lowering and compatibility APIs.
module Compiler.DataLayout (Kind(..),Layouts(..), builtinCons, fnv32, tidFor, collectCons, collectRawFields, collectI64Fields, collectShapes,tupleTypeId,tupWideBase,wideTup,smallTupleLayouts,i64Store,i64Load,i64StoreAt,i64Fields,constructorStubs) where
import Data.Char (isDigit,ord)
import Data.Bits (xor)
import Data.List (foldl',intercalate,nub,sort)
import Data.Word (Word32)
import Frontend.Syntax (STop(..), SGuard(..), SPat(..), SStmt(..), Seg(..), SExpr(..), Ty(..))
import Core.Syntax (Core(..),Name,Prog)
import qualified Data.Map.Strict as M

-- The kind of one argument or result in the raw-word ABI of vector
-- kernels: a raw Int, a raw F64, a raw F32, or a boxed (tagged)
-- value. Checked interfaces give them (Core.Opt.ProductParameters
-- checkedKinds); KernelKinds.verifyProjectedComponent checks callback plans under them.
-- Sol's JIT has its own lattice (Sol.JitCore.JTy).
data Kind = KI | KD | KS | KB deriving (Eq,Show)

data Layouts=Layouts
  { constructorLayouts :: M.Map String (Int,Int,Int), shapeLayouts :: M.Map [String] Int,
    -- C6 stage 3c: the fields of each constructor declared I64, stored as the
    -- integer's raw bits (collectI64Fields); empty where the
    -- image publishes no raw-field masks, so every I64 field stays a box
    i64FieldLayouts :: M.Map String [Int] }
tupWideBase :: Int
tupWideBase=0x10000000
-- Runtime tuple constructor IDs (runtime/fpr.h). Single live values travel
-- directly. Callers constructing a tuple always supply at least two fields.
tupleTypeId :: Int -> Int
tupleTypeId n
  | n == 2 = 4
  | n == 3 = 5
  | n >= 4 && n <= 8 = n + 6
  | n > 8 = tupWideBase + n
  | otherwise = error "tuple constructor requires at least two fields"

wideTup :: String -> Maybe (Int,Int,Int)
wideTup c=case c of
  'T':'u':'p':ds | not (null ds),all isDigit ds,n>8->Just (tupleTypeId n,0,n)
    where n=read ds
  _->Nothing


-- The hosted runtime reserves these ids for its two- to eight-field tuples.
smallTupleLayouts :: M.Map String (Int,Int,Int)
smallTupleLayouts=M.fromList [("Tup"++show n,(tupleTypeId n,0,n)) | n<-[2..8]]


-- C6 stage 3c: a constructor field declared I64 holds the integer's bits.
-- Construction stores the box's value (I64.toField, the runtime reads it out
-- of the box); a pattern binds a fresh box of the bits (I64.ofField). The
-- raw-field masks tell every runtime walker that the word is not a pointer.
i64Store :: Core -> Core
i64Store=CApp (CVar "I64.toField")
i64Load :: Core -> Core
i64Load=CApp (CVar "I64.ofField")
-- the fields of a constructor value, the I64 ones (by index) stored raw
i64StoreAt :: [Int] -> [Core] -> [Core]
i64StoreAt [] xs=xs
i64StoreAt is xs=[if i `elem` is then i64Store x else x | (i,x)<-zip [0..] xs]
-- a constructor's fields declared I64 and stored raw, from the layouts
i64Fields :: Layouts -> String -> [Int]
i64Fields layouts c=M.findWithDefault [] c (i64FieldLayouts layouts)

-- Runtime constructor entries, with raw fields in their declared positions.
-- Existing definitions take precedence in both local and imported units.
constructorStubs :: M.Map Name (Int,Int,Int) -> M.Map Name [Int] -> Prog -> Prog
constructorStubs constructors raw existing =
  M.mapWithKey stub (M.difference constructors existing)
  where
    stub name (tid,variant,arity) =
      let params = ["x" ++ show i | i <- [1..arity]]
          fields = i64StoreAt (M.findWithDefault [] name raw) (map CVar params)
      in (params, CMk tid variant fields)

builtinCons :: M.Map Name (Int, Int, Int)
builtinCons =
  M.fromList
    [ ("Unit", (0, 0, 0)),
      ("False", (1, 0, 0)),
      ("True", (1, 1, 0)),
      ("Nil", (2, 0, 0)),
      ("Cons", (2, 1, 2)),
      ("Ok", (3, 0, 1)),
      ("Err", (3, 1, 1)),
      ("None", (7, 0, 0)),
      ("Some", (7, 1, 1))
    ] `M.union` smallTupleLayouts

-- CONTENT-ADDRESSED typeids (separate compilation): a type's id is a
-- function of (owning unit's hash, type name), so the defining unit and
-- every importer -- compiled separately -- assign the same id from the
-- same inputs, with no shared counter.  Ranges (all u32, disjoint from
-- builtins 0..14 (incl. Tup4..Tup8 at 10..14) and runtime 9000..):
--   record shapes : 0x00010000 + fnv32(fields)  mod 0x0FF00000
--   unit types    : 0x20000000 + fnv32(hash.T)  mod 0x5F000000
-- Main checks the merged maps for collisions and aborts loudly.
fnv32 :: String -> Int
fnv32 = fromIntegral . foldl' step (0x811c9dc5 :: Word32)
  where step acc c = (acc `xor` fromIntegral (ord c)) * 0x01000193

tidFor :: String -> Name -> Int
tidFor h n = 0x20000000 + fnv32 (h ++ "." ++ n) `mod` 0x5F000000

collectCons :: String -> [STop] -> M.Map Name (Int, Int, Int)
collectCons unitHash tops = M.union builtinCons (M.fromList user)
  where
    tdecls = [(n, cs) | TType n _ _ cs <- tops]
    user = concat [one (tidFor unitHash n) cs | (n, cs) <- tdecls]
    one tid cs = [(c, (tid, v, length tys)) | ((c, tys), v) <- zip cs [0 ..]]

-- C6 stage 3a: the raw fields of every constructor, by (tid, variant): the
-- mask of fields declared F64 or F32, and the mask of those declared F32. On a
-- 64-bit target a float is its IEEE bit pattern in an ordinary word
-- (tests/float.fpr), so that word is never a pointer, whatever it looks like.
-- Only a field the definition itself names as a float is marked: a type
-- variable instantiated at F64 (the head of a `List F64`) is not, and stays a
-- conservatively walked word. The map is a pure function of the declarations
-- (the unboxing proposal's Decision 3), and a row with no raw field is left
-- out. Fields past the 64th are not marked.
--
-- C6 stage 3c: with `i64` set, a field declared I64 is raw as well (its own
-- third mask), and holds the integer's bits instead of a box; the same
-- declarations then give collectI64Fields' constructor map.
collectRawFields :: Bool -> String -> [STop] -> M.Map (Int, Int) (Integer, Integer, Integer)
collectRawFields i64 unitHash tops = M.fromList
  [ ((tidFor unitHash n, v), (mask (rawNames) tys, mask ["F32"] tys, mask ["I64" | i64] tys))
  | TType n _ _ cs <- tops, ((_, tys), v) <- zip cs [0 ..], mask rawNames tys /= 0 ]
  where
    rawNames = ["F64", "F32"] ++ ["I64" | i64]
    mask names tys = sum [ 2 ^ i | (i, TCon t []) <- zip [0 :: Int ..] tys, t `elem` names, i < 64 ]

-- C6 stage 3c: each constructor's fields declared I64 (the first 64), the
-- ones collectRawFields marks raw when I64 fields are unboxed. Erasure and
-- desugaring store such a field through I64.toField and bind it through
-- I64.ofField. Only the declared type counts (Decision 3): a type variable
-- instantiated at I64 stays a box.
collectI64Fields :: [STop] -> M.Map Name [Int]
collectI64Fields tops = M.fromList
  [ (c, is) | TType _ _ _ cs <- tops, (c, tys) <- cs
  , let is = [ i | (i, TCon "I64" []) <- zip [0 :: Int ..] tys, i < 64 ], not (null is) ]

collectShapes :: [STop] -> M.Map [Name] Int
collectShapes tops = M.fromList [(fs, shapeIdFor fs) | fs <- allShapes]
  where
    shapeIdFor fs = 0x00010000 + fnv32 (intercalate "," fs) `mod` 0x0FF00000
    allShapes = nub (concatMap topShapes tops)
    topShapes (TShape _ fs) = [sort (map fst fs)]
    topShapes (TBind _ ps g b) =
      concatMap patShapes ps
        ++ concatMap gShapes g
        ++ exprShapes b
      where
        gShapes (GBool e) = exprShapes e
        gShapes (GPat p e) = patShapes p ++ exprShapes e
    topShapes _ = []
    patShapes = \case
      PCon _ ps -> concatMap patShapes ps
      PTup ps -> concatMap patShapes ps
      _ -> []
    exprShapes = \case
      SMark _ e -> exprShapes e
      SRec fs -> [sort (map fst fs)] ++ concatMap (exprShapes . snd) fs
      SApp a b -> exprShapes a ++ exprShapes b
      SLam _ e -> exprShapes e
      SBlock ss e -> concatMap stmtShapes ss ++ exprShapes e
      SCase s as -> exprShapes s ++ concatMap (\(p, e) -> patShapes p ++ exprShapes e) as
      SBin _ a b -> exprShapes a ++ exprShapes b
      SUnary _ a -> exprShapes a
      SProj e _ -> exprShapes e
      SUpd m as -> exprShapes m ++ concatMap (exprShapes . snd) as
      STup es -> concatMap exprShapes es
      SList es -> concatMap exprShapes es
      SStrI segs -> concat [exprShapes e | SegExpr e <- segs]
      _ -> []
    stmtShapes (SBind _ _ x) = exprShapes x
    stmtShapes (SBindPat p x) = patShapes p ++ exprShapes x
    stmtShapes (SUnit x) = exprShapes x
