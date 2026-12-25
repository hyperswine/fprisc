{-# LANGUAGE LambdaCase #-}
-- Runtime layout vocabulary shared by native lowering and compatibility APIs.
module Compiler.DataLayout (Kind(..),Layouts(..), builtinCons, fnv32, tidFor, collectCons, collectRawFields, collectFieldStores, collectShapes,tupleTypeId,tupWideBase,wideTup,smallTupleLayouts,FieldStore(..),storeOperation,loadOperation,storeField,loadField,storeFieldsAt,storedFields,constructorStubs) where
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
    -- the fields of each constructor that hold an integer's bits
    -- (collectFieldStores); empty where the image publishes no raw-field
    -- masks, so every field holds an ordinary value
    fieldStores :: M.Map String [(Int, FieldStore)] }

-- How a constructor field holds an integer when its word is not a value.
-- Construction stores the operation's answer and a pattern binds the inverse;
-- the raw-field masks tell every runtime walker the word is not a pointer.
data FieldStore
  -- C6 stage 3c: a field declared I64 holds the box's 64 bits (I64.toField);
  -- a pattern binds a fresh box of them (I64.ofField)
  = I64Bits
  -- Int amendment A10.3: a field declared with a refined Int whose bounds keep
  -- it in the small range holds the integer itself. Every construction is
  -- checked, so what is read back lies between the bounds: the code that uses
  -- it needs no test for a big integer (Codegen.Interval).
  | SmallBits Integer Integer
  deriving (Eq,Show)

-- the operation that makes a field's word of a value, and the one that makes
-- the value of the word, with the constants it takes first (Codegen.Expression)
storeOperation :: FieldStore -> String
storeOperation s=case s of I64Bits->"I64.toField"; SmallBits _ _->"Int.toField"
loadOperation :: FieldStore -> (String,[Integer])
loadOperation s=case s of I64Bits->("I64.ofField",[]); SmallBits lo hi->("Int.ofField",[lo,hi])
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


storeField :: FieldStore -> Core -> Core
storeField=CApp . CVar . storeOperation
loadField :: FieldStore -> Core -> Core
loadField s=let (op,constants)=loadOperation s in CApp (foldl CApp (CVar op) (map CInt constants))
-- the fields of a constructor value, those with a store of their own through it
storeFieldsAt :: [(Int,FieldStore)] -> [Core] -> [Core]
storeFieldsAt [] xs=xs
storeFieldsAt stores xs=[maybe x (`storeField` x) (lookup i stores) | (i,x)<-zip [0..] xs]
-- a constructor's fields with a store of their own, from the layouts
storedFields :: Layouts -> String -> [(Int,FieldStore)]
storedFields layouts c=M.findWithDefault [] c (fieldStores layouts)

-- Runtime constructor entries, with raw fields in their declared positions.
-- Existing definitions take precedence in both local and imported units.
constructorStubs :: M.Map Name (Int,Int,Int) -> M.Map Name [(Int,FieldStore)] -> Prog -> Prog
constructorStubs constructors raw existing =
  M.mapWithKey stub (M.difference constructors existing)
  where
    stub name (tid,variant,arity) =
      let params = ["x" ++ show i | i <- [1..arity]]
          fields = storeFieldsAt (M.findWithDefault [] name raw) (map CVar params)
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
-- C6 stage 3c: given the fields declared with a bounded refined Int
-- (Precond.refinedIntFields), those and the I64 ones are raw as well (a third mask),
-- and holds an integer's bits; collectFieldStores then says how each is made
-- and read. A walker needs no more than the mask: both print as a signed
-- decimal and compare by their bits.
collectRawFields :: Maybe (M.Map Name [(Int, (Integer, Integer))]) -> String -> [STop] -> M.Map (Int, Int) (Integer, Integer, Integer)
collectRawFields refined unitHash tops = M.fromList
  [ ((tidFor unitHash n, v), (floats + integers, mask ["F32"] tys, integers))
  | TType n _ _ cs <- tops, ((c, tys), v) <- zip cs [0 ..]
  , let floats = mask ["F64", "F32"] tys
        integers = sum [ 2 ^ i | (i, _) <- maybe [] (\fields -> integerFields fields c tys) refined ]
  , floats + integers /= 0 ]
  where mask names tys = sum [ 2 ^ i | (i, TCon t []) <- zip [0 :: Int ..] tys, t `elem` names, i < 64 ] :: Integer

-- Each constructor's fields that hold an integer's bits, the ones
-- collectRawFields puts in the third mask. Erasure and desugaring make and read
-- such a field through its operations. Only the declared type counts (Decision
-- 3): a type variable instantiated at I64 or a refined Int holds a value.
collectFieldStores :: M.Map Name [(Int, (Integer, Integer))] -> [STop] -> M.Map Name [(Int, FieldStore)]
collectFieldStores refined tops = M.fromList
  [ (c, stores) | TType _ _ _ cs <- tops, (c, tys) <- cs, let stores = integerFields refined c tys, not (null stores) ]

-- the first 64, as in the masks
integerFields :: M.Map Name [(Int, (Integer, Integer))] -> Name -> [Ty] -> [(Int, FieldStore)]
integerFields refined c tys =
  [ (i, I64Bits) | (i, TCon "I64" []) <- zip [0 ..] tys, i < 64 ]
    ++ [ (i, SmallBits lo hi) | (i, (lo, hi)) <- M.findWithDefault [] c refined, i < 64 ]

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
