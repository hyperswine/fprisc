{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE PatternSynonyms #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Intent: The VM's values (`Value`), and the store behind its linear Vector
-- (`pushVec`, `getVec`, `setVec`): growable, and laid out in columns by itself so that
-- the JIT and GPU tiers (Sol.VM.Vector) can read numbers in place. The layout is only
-- about speed. A program sees the elements it put in, as in a native build, so every
-- value of the element type has to be storable whatever came first.
--
-- The first push chooses the layout:
--   * VInt              --> scalar layout, one unboxed i64 column
--   * product (record / tuple / a type's first constructor, with fields) --> SoA:
--     one column per field, Int fields unboxed (i64, malloc'd — JIT-ready),
--     everything else boxed
--   * anything else     --> scalar boxed column
-- A later value that does not fit moves the store to a wider layout (`fitRow`).
--
-- push is std::vector push_back: amortized O(1), doubling realloc + copy
-- when full. get is O(1) and RECONSTRUCTS the product from the columns —
-- the deliberately-slower escape hatch; the recursion schemes are the fast
-- path and (when JITted) read the unboxed columns in place, zero
-- marshalling.
--
-- LINEARITY IS WHAT MAKES THIS SOUND: the Vector type is declared linear
-- in the prelude, so the checker guarantees a single owner. That is the
-- licence for in-place mutation (push/set mutate and hand the same store
-- back as the "new" vector) and for lending raw column pointers to native
-- code — nobody else can observe the buffer mid-operation.

module Sol.Val where

import Control.Monad (zipWithM)
import qualified Data.Array as A
import Data.Unique (Unique)
import qualified Sol.FMath as FMath
import Sol.Lang (ConstructorDisplay)
import Compiler.DataLayout (tupleTypeId)
import qualified Data.Map.Strict as M
import Sol.Effects (DeferredRef)
import qualified Sol.Cap as Cap
import qualified Sol.Digest as Digest
import Data.Array.IO (IOArray, newArray_, readArray, writeArray)
import Data.IORef
import Data.Int (Int64)
import Data.Word (Word64, Word8)
import qualified Data.IntMap.Strict as IM
import Data.List (intercalate)
import System.IO.Unsafe (unsafePerformIO)
import Foreign.ForeignPtr (ForeignPtr, castForeignPtr, mallocForeignPtrArray, withForeignPtr)
import Foreign.Marshal.Array (withArray)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (Ptr, nullPtr, castPtr)
import Foreign.Storable (peekElemOff, pokeElemOff)
import qualified Data.ByteString as BS
import qualified Data.ByteString.UTF8 as BSU

boolT, listT :: Int
boolT = 1
listT = 2

data Value
  = VInt !Integer
  | VNum !Double -- an F64 (or F32): literals, Num.div, Num.sqrt etc.
  -- Preserve the String-facing pattern while sharing an optional index of the
  -- string's UTF-8 BYTES: lengths and positions count bytes, as in native
  -- (v1.0 semantics §5, decided 26 Nov 2026). Printing/sequential operations
  -- do not force the array. The first indexed access costs O(n); subsequent
  -- length/access cost O(1). A byte that is not part of valid UTF-8 (from
  -- `chr 233`, or a slice inside a character) is held as the lone surrogate
  -- U+DC00+byte and written back as that byte (encodeRoundTrip, and the
  -- UTF-8//ROUNDTRIP handle encoding Sol.Main sets).
  | VString String Int (A.Array Int Word8)
  | VBytes BS.ByteString -- immutable exact octets, never encoded via String
  | VByteReader Unique Int -- attempt-owned, unforgeable stream capability
  | VByteWriter Unique Int
  | VProcessJob Unique Int
  | VCap Cap.Cap -- a capability token: made only by Sol.Cap, copyable, read only
  | VSha256 Digest.Context
  | VData !Int !Int [Value]
  | VPap String [Value] !Int -- global or HAL symbol, collected args, remaining
  | VVec (IORef VecStore) -- the linear SoA vector
  | VPVec !(A.Array Int Value) -- the persistent Vector: immutable; a write copies (native: runtime/vec.c p_*)
  | VMapLin (IORef MapLinStore) -- the linear hash table (Sol.MapLin; native: runtime/vec.c)
  | VDeferred Unique DeferredRef -- opaque transaction-local result reference
  | VLater Unique Int -- the result of `Defer.run`: work that runs after the statement commits (Sol.VM)
  | VMod FilePath String -- content-addressed file module: path + AST hash

pattern VStr :: String -> Value
pattern VStr s <- VString s _ _ where
  VStr s0 =
    -- escapes that together form valid UTF-8 (two halves of a character
    -- joined back) become that character, so one text has one spelling and
    -- compares, sorts and hashes the same however it was built
    let s = if any isEscape s0 then decodeRoundTrip (encodeRoundTrip s0) else s0
        bs = encodeRoundTrip s
        n = length bs
     in VString s n (A.listArray (1, n) bs)
    where isEscape c = c >= '\xDC80' && c <= '\xDCFF'

-- a string's bytes: UTF-8, with each escape U+DC80..U+DCFF as its raw byte
encodeRoundTrip :: String -> [Word8]
encodeRoundTrip = concatMap enc
  where
    enc c
      | o >= 0xDC80 && o <= 0xDCFF = [fromIntegral (o - 0xDC00)]
      | o < 0x80 = [fromIntegral o]
      | o < 0x800 = [0xC0 + hi 6, cont 0]
      | o < 0x10000 = [0xE0 + hi 12, cont 6, cont 0]
      | otherwise = [0xF0 + hi 18, cont 12, cont 6, cont 0]
      where
        o = fromEnum c
        hi k = fromIntegral (o `div` (2 ^ (k :: Int)))
        cont k = fromIntegral (0x80 + (o `div` (2 ^ (k :: Int))) `mod` 64)

-- bytes back to a string: valid UTF-8 sequences become characters, any
-- other byte the escape U+DC00+byte
decodeRoundTrip :: [Word8] -> String
decodeRoundTrip [] = []
decodeRoundTrip (b : rest)
  | b < 0x80 = toEnum (fromIntegral b) : decodeRoundTrip rest
  | b >= 0xC2 && b <= 0xDF, c1 : r <- rest, isCont c1 = ch (fromIntegral (b - 0xC0) * 64 + contV c1) : decodeRoundTrip r
  | b >= 0xE0 && b <= 0xEF, c1 : c2 : r <- rest, isCont c1, isCont c2
  , let v = fromIntegral (b - 0xE0) * 4096 + contV c1 * 64 + contV c2
  , v >= 0x800, v < 0xD800 || v > 0xDFFF = ch v : decodeRoundTrip r
  | b >= 0xF0 && b <= 0xF4, c1 : c2 : c3 : r <- rest, isCont c1, isCont c2, isCont c3
  , let v = fromIntegral (b - 0xF0) * 262144 + contV c1 * 4096 + contV c2 * 64 + contV c3
  , v >= 0x10000, v <= 0x10FFFF = ch v : decodeRoundTrip r
  | otherwise = toEnum (0xDC00 + fromIntegral b) : decodeRoundTrip rest
  where
    isCont c = c >= 0x80 && c < 0xC0
    contV c = fromIntegral (c - 0x80) :: Int
    ch = toEnum

-- The array holds the UTF-8 bytes, not code points or grapheme clusters.
stringIndex :: Value -> Maybe (A.Array Int Word8)
stringIndex (VString _ _ a) = Just a
stringIndex _ = Nothing

stringLength :: Value -> Maybe Int
stringLength (VString _ n _) = Just n
stringLength _ = Nothing

instance Show Value where
  show = render

vUnit, vTrue, vFalse :: Value
vUnit = VData 0 0 []
vTrue = VData boolT 1 []
vFalse = VData boolT 0 []

vBool :: Bool -> Value
vBool b = if b then vTrue else vFalse

veq :: Value -> Value -> Bool
veq (VInt a) (VInt b) = a == b
veq (VNum a) (VNum b) = a == b
veq (VInt a) (VNum b) = intToDouble a == b -- Numeric: 1 == 1.0
veq (VNum a) (VInt b) = a == intToDouble b
veq (VStr a) (VStr b) = a == b
veq (VBytes a) (VBytes b) = a == b
veq (VData t v fs) (VData t' v' fs') =
  t == t' && v == v' && length fs == length fs' && and (zipWith veq fs fs')
veq (VPVec a) (VPVec b) = length a == length b && and (zipWith veq (A.elems a) (A.elems b))
veq _ _ = False

-- Constructor names, so a value prints the way it is written (`Some 3`, not
-- `<20.1 3>`) -- the same rule the compiled runtime follows (runtime.c
-- fpr_contab).  Main fills this once, from the program's type declarations;
-- `render` is pure everywhere it is used, so the table is read through
-- unsafePerformIO rather than threaded through every caller.
{-# NOINLINE conNames #-}
conNames :: IORef ConstructorDisplay
conNames = unsafePerformIO (newIORef [])

-- Intent: records have per-program shape IDs. Install their field names
-- together with constructors on fresh, cached and interactive runs.
{-# NOINLINE recordNames #-}
recordNames :: IORef (IM.IntMap [String])
recordNames = unsafePerformIO (newIORef IM.empty)

installDisplay :: M.Map [String] Int -> ConstructorDisplay -> IO ()
installDisplay shapes display = do
  writeIORef conNames display
  writeIORef recordNames (IM.fromList [(i,fs) | (fs,i) <- M.toList shapes])

{-# NOINLINE fieldsFor #-}
fieldsFor :: Int -> Maybe [String]
fieldsFor tid = unsafePerformIO (IM.lookup tid <$> readIORef recordNames)

renderField :: Int -> Value -> String
renderField digits (VNum d) | digits > 0 =
  let s = FMath.dtoa d digits
   in case s of
        '-' : _ -> "(" ++ s ++ ")"
        _ -> s
renderField _ x = renderArgument x

renderArgument :: Value -> String
-- an argument that is itself an application (or a negative number) is parenthesized
renderArgument x = case x of
  VInt i | i < 0 -> "(" ++ render x ++ ")"
  VData 3 _ [_] -> "(" ++ render x ++ ")"
  VData 7 1 [_] -> "(" ++ render x ++ ")"
  VData t' v' fs' | not (null fs'), Just _ <- lookup (t', v', length fs') (unsafePerformIO (readIORef conNames)) -> "(" ++ render x ++ ")"
  _ -> render x
render :: Value -> String
render (VInt i) = show i
render (VNum d) = renderNum d
render (VStr s) = s
render (VBytes bs) = "BytesOf " ++ decodeRoundTrip (BS.unpack bs)
render (VByteReader _ _) = "<byte reader>"
render (VByteWriter _ _) = "<byte writer>"
render (VProcessJob _ _) = "<process job>"
render (VCap c) = Cap.render c
render (VSha256 _) = "<SHA-256 context>"
render v@(VData t 1 [_, _]) | t == listT = "[" ++ intercalate ", " (renderList v) ++ "]"
  where
    renderList (VData _ 1 [y, r]) = render y : renderList r
    renderList _ = []
render (VData t 0 []) | t == listT = "[]"
render (VData 1 0 []) = "False"
render (VData 1 1 []) = "True"
render (VData 0 0 []) = "()"
-- Result (tid 3): the Ok/Err default pattern renders by name
render (VData 3 0 [x]) = "Ok " ++ renderArgument x
render (VData 3 1 [x]) = "Err " ++ renderArgument x
render (VData 7 0 []) = "None"
render (VData 7 1 [x]) = "Some " ++ renderArgument x
render (VData 9005 0 [_]) = "<9005.0>"
render (VData t 0 fs) | length fs >= 2, t == tupleTypeId (length fs) = "(" ++ intercalate ", " (map render fs) ++ ")"
render (VData t v fs)
  | v == length fs, Just names <- fieldsFor t, length names == v =
      "{" ++ intercalate ", " (zipWith (\name x -> name ++ " = " ++ render x) names fs) ++ "}"
render (VData t v fs)
  | Just (n, digits) <- lookup (t, v, length fs) (unsafePerformIO (readIORef conNames)) =
      unwords (n : zipWith renderField digits fs)
render (VData t v fs) = "<" ++ show t ++ "." ++ show v ++ (if null fs then "" else " " ++ unwords (map render fs)) ++ ">"
render (VPap _ _ _) = "<fn>"
render (VDeferred _ _) = "<deferred>"
render (VLater _ _) = "<deferred>"
render (VVec _) = "<vector>"
render (VMapLin _) = "<map 1>"
render (VPVec a) = "Vector [" ++ intercalate ", " (map render (A.elems a)) ++ "]"
render (VMod p h) = "<module " ++ p ++ "#" ++ take 8 h ++ "...>"

-- ---- the SoA store ----------------------------------------------------------

-- ---- the mutable byte buffer for VBStr -----------------------------------
-- A simple gap-free buffer: [Char] is the encoding layer (UTF-8 <-> codepoints),
-- ByteString is the storage (contiguous bytes, no pointer indirection per char).
-- Append is amortised O(1) by doubling. Random codepoint access is O(1) for
-- ASCII-only content and O(i) worst-case for fully multibyte, with a fast path
-- that checks whether the i-th byte is a leading byte before doing the full
-- decode walk. Content interrogation always re-encodes to String for API
-- compatibility; the hot path avoids that via the direct BS ops (bsLen, bsAt,
-- bsAppend).

data BStrStore = BStrStore
  { bsCap  :: !Int          -- allocated bytes
  , bsUsed :: !Int          -- used bytes (NOT codepoints)
  , bsBuf  :: !BS.ByteString -- the content (first bsUsed bytes are live)
  }

initialBsCap :: Int
initialBsCap = 64

-- decode back to Haskell String for API compat; O(n) but rarely needed
bsContent :: IORef BStrStore -> IO String
bsContent ref = do
  st <- readIORef ref
  pure (BSU.toString (BS.take (bsUsed st) (bsBuf st)))

-- number of UTF-8 codepoints; O(n) but cached at the Sol level via BStr.len
bsCpLen :: IORef BStrStore -> IO Int
bsCpLen ref = do
  st <- readIORef ref
  pure (BSU.length (BS.take (bsUsed st) (bsBuf st)))

-- 0-based codepoint access; O(i) worst-case, O(1) for ASCII
bsCpAt :: IORef BStrStore -> Int -> IO Int
bsCpAt ref i = do
  st <- readIORef ref
  let live = BS.take (bsUsed st) (bsBuf st)
  case BSU.decode (BS.drop (cpOffset live i) live) of
    Just (c, _) -> pure (fromEnum c)
    Nothing     -> ioError (userError ("BStr.at: index " ++ show i ++ " out of range"))
  where
    -- skip i codepoints from the start of bs; pure byte offset
    cpOffset bs 0 = 0
    cpOffset bs n = case BSU.decode bs of
      Just (_, k) -> k + cpOffset (BS.drop k bs) (n - 1)
      Nothing     -> BS.length bs -- exhausted

-- amortised O(1) append of a Haskell String
bsAppendStr :: IORef BStrStore -> String -> IO ()
bsAppendStr ref s = do
  let new = BSU.fromString s
      nlen = BS.length new
  st <- readIORef ref
  let need = bsUsed st + nlen
  st' <- if need > bsCap st
           then do
             let cap' = max (bsCap st * 2) need
                 buf' = BS.take (bsUsed st) (bsBuf st)
                     <> new
                     <> BS.replicate (cap' - need) 0
             pure st { bsCap = cap', bsUsed = need, bsBuf = buf' }
           else do
             let buf' = BS.take (bsUsed st) (bsBuf st)
                     <> new
                     <> BS.drop need (bsBuf st)
             pure st { bsUsed = need, bsBuf = buf' }
  writeIORef ref st'

-- (bsConcat and the VBStr constructors are gone with the dead variant)

-- extract a Haskell String from a string value
vsStr :: Value -> IO String
vsStr (VStr s) = pure s
vsStr v = ioError (userError ("string op: not a string: " ++ render v))

data ColKind = KInt | KNum | KBox deriving (Eq)

data Col
  = CI !Int (ForeignPtr Int64) -- capacity, unboxed i64 column
  | CD !Int (ForeignPtr Double) -- capacity, unboxed f64 column (Numeric)
  | CB !Int (IOArray Int Value) -- capacity, boxed column

data VecRep
  = RUnset
  | RScalar ColKind
  | RSoA !Int [ColKind] -- element tid, per-field kinds
  deriving (Eq)

-- std/map's Map 1 table in the sketch tier: the SAME open addressing as the
-- native runtime (linear probing over a power-of-two slot count, at most
-- 3/4 full, backward-shift removal, growth by doubling), slot by slot, so
-- fold and toList visit entries in the order a 64-bit native build does.
-- Slots are a sparse IntMap: slot -> (stored hash, key, value).
data MapLinStore = MapLinStore
  { mmStrKeys :: !Bool,
    mmCap :: !Int,
    mmCount :: !Int,
    mmSlots :: !(IM.IntMap (Word64, Value, Value)),
    -- a FixedMap's entry limit (std/fixedmap): never grows, refuses a new
    -- key once it holds this many; Nothing for a growable MapLin
    mmLimit :: !(Maybe Int)
  }

data VecStore = VecStore
  { vLen :: !Int,
    vCols :: [Col],
    vRep :: VecRep
  }

initialCap :: Int
initialCap = 8

newVec :: IO Value
newVec = VVec <$> newIORef (VecStore 0 [] RUnset)

fitsI64Val :: Integer -> Bool
fitsI64Val x = x >= toInteger (minBound :: Int64) && x <= toInteger (maxBound :: Int64)

-- An Int has no largest value, and `fromInteger` keeps only the low 64 bits of
-- one: a position 2^64 became position 0. Nothing here is as long as a machine
-- word counts, so for a position, a length or a time the end of the word's range
-- means the same as any number past it.
nearInt :: Integer -> Int
nearInt = fromInteger . max (toInteger (minBound :: Int)) . min (toInteger (maxBound :: Int))

-- a number in a refusal, as native writes it (runtime/prims.inc put_int): the end
-- of a very long one is left out
shownInt :: Integer -> String
shownInt i = let s = show i in if length s <= 48 then s else take 45 s ++ "..."

-- the F64 nearest an Int, ties to even: rounded once. `fromInteger` rounds a
-- number past 64 bits a word at a time, which can answer its neighbour.
intToDouble :: Integer -> Double
intToDouble x = if fitsI64Val x then fromIntegral (fromInteger x :: Int64) else fromRational (fromInteger x)

intToFloat :: Integer -> Float
intToFloat x = if fitsI64Val x then fromIntegral (fromInteger x :: Int64) else fromRational (fromInteger x)

kindOf :: Value -> ColKind
kindOf (VInt x) = if fitsI64Val x then KInt else KBox
kindOf (VNum _) = KNum
kindOf _ = KBox

newCol :: ColKind -> Int -> IO Col
newCol KInt cap = CI cap <$> mallocForeignPtrArray cap
newCol KNum cap = CD cap <$> mallocForeignPtrArray cap
newCol KBox cap = CB cap <$> newArray_ (0, cap - 1)

colCap :: Col -> Int
colCap (CI c _) = c
colCap (CD c _) = c
colCap (CB c _) = c

-- `fitRow` has made the column fit the value: the two panics are for a caller that
-- did not ask it.
writeCol :: Col -> Int -> Value -> IO ()
writeCol (CI _ fp) i (VInt x) = withForeignPtr fp $ \p -> pokeElemOff p i (fromIntegral x)
writeCol (CI _ _) _ v = ioError (userError ("*** SOL PANIC: Vec: Int column got " ++ render v ++ " ***"))
writeCol (CD _ fp) i (VNum x) = withForeignPtr fp $ \p -> pokeElemOff p i x
-- numeric contagion: an exact int pushed into an inexact column promotes
-- on contact, exactly as `+` would ([1.5, 2] is a Numeric column)
writeCol (CD _ fp) i (VInt x) = withForeignPtr fp $ \p -> pokeElemOff p i (intToDouble x)
writeCol (CD _ _) _ v = ioError (userError ("*** SOL PANIC: Vec: Numeric column got " ++ render v ++ " ***"))
writeCol (CB _ a) i v = writeArray a i v

readCol :: Col -> Int -> IO Value
readCol (CI _ fp) i = withForeignPtr fp $ \p -> VInt . fromIntegral <$> peekElemOff p i
readCol (CD _ fp) i = withForeignPtr fp $ \p -> VNum <$> peekElemOff p i
readCol (CB _ a) i = readArray a i

growCol :: Int -> Col -> IO Col
growCol len (CI cap fp) = do
  let cap' = cap * 2
  fp' <- mallocForeignPtrArray cap'
  withForeignPtr fp $ \src -> withForeignPtr fp' $ \dst ->
    mapM_ (\i -> peekElemOff src i >>= pokeElemOff dst i) [0 .. len - 1]
  pure (CI cap' fp')
growCol len (CD cap fp) = do
  let cap2 = cap * 2
  fp2 <- mallocForeignPtrArray cap2
  withForeignPtr fp $ \src -> withForeignPtr fp2 $ \dst ->
    mapM_ (\i -> peekElemOff src i >>= pokeElemOff dst i) [0 .. len - 1]
  pure (CD cap2 fp2)
growCol len (CB cap a) = do
  let cap' = cap * 2
  a' <- newArray_ (0, cap' - 1)
  mapM_ (\i -> readArray a i >>= writeArray a' i) [0 .. len - 1]
  pure (CB cap' a')

-- record shape ids start here (Lang.collectShapes numbers them [100..];
-- union Type tids run [10..]).  A RECORD value carries var == its field
-- count, a union variant carries var == its constructor index -- the tid
-- range is what tells them apart at the store boundary.
recT0 :: Int
recT0 = 100

-- the var a reconstructed SoA element must carry: records re-carry their
-- field count, var-0 products stay 0
soaVar :: Int -> [k] -> Int
soaVar tid ks = if tid >= recT0 then length ks else 0

-- decide the layout from the first pushed value.  var-0 products AND
-- records (var == field count, tid >= recT0) both take one column per
-- field -- the record case is what puts {x1,x2,y}-style ML rows into
-- unboxed f64 columns instead of a boxed scalar column.
repFor :: Value -> VecRep
repFor (VData t 0 fs) | not (null fs), t /= listT = RSoA t (map kindOf fs)
repFor (VData t v fs) | t >= recT0, v == length fs, not (null fs) = RSoA t (map kindOf fs)
repFor v = RScalar (kindOf v)

-- The store made fit for `v`, and what `v` puts into each column.
--
-- The layout is a guess from one value, which says neither what other constructors its
-- type has nor what else a field may hold: `Err "x"` comes after `Ok 1`, an Int outside
-- i64 after a small one and, with `C = Type (Show x | Stop).`, a String after an Int in
-- the same field. Where the guess turns out wrong the store gives it up, a column at a
-- time for a field and all rows at once for another constructor. Each column is copied
-- for this at most once, since a boxed one holds anything.
fitRow :: VecStore -> Value -> IO (VecStore, [Value])
fitRow st v = case fields of
  Just fs | and (zipWith holds (vCols st) fs) -> pure (st, fs)
  Just fs | RSoA tid _ <- vRep st -> do
    cols <- zipWithM (\c f -> if holds c f then pure c else boxed (colCap c) (readCol c)) (vCols st) fs
    pure (st {vCols = cols, vRep = RSoA tid (map colKind cols)}, fs)
  _ -> do
    rows <- boxed (maximum (1 : map colCap (vCols st))) (readRow st)
    pure (st {vCols = [rows], vRep = RScalar KBox}, [v])
  where
    fields = case (vRep st, v) of
      (RSoA tid ks, VData t var fs) | t == tid, var == soaVar tid ks, length fs == length ks -> Just fs
      (RSoA _ _, _) -> Nothing
      _ -> Just [v]
    -- an Int fits an F64 column: writeCol stores it as the F64
    holds (CI _ _) f = case f of VInt x -> fitsI64Val x; _ -> False
    holds (CD _ _) f = case f of VNum _ -> True; VInt _ -> True; _ -> False
    holds (CB _ _) _ = True
    colKind CI {} = KInt
    colKind CD {} = KNum
    colKind CB {} = KBox
    boxed :: Int -> (Int -> IO Value) -> IO Col
    boxed cap at = do
      a <- newArray_ (0, cap - 1)
      mapM_ (\i -> at i >>= writeArray a i) [0 .. vLen st - 1]
      pure (CB cap a)

pushVec :: IORef VecStore -> Value -> IO ()
pushVec ref v = do
  st <- readIORef ref
  st1 <- case vRep st of
    RUnset -> do
      let rep = repFor v
          kinds = case rep of RScalar k -> [k]; RSoA _ ks -> ks; _ -> []
      cols <- mapM (`newCol` initialCap) kinds
      pure st {vCols = cols, vRep = rep}
    _ -> pure st
  st2 <-
    if vLen st1 >= minimum (map colCap (vCols st1))
      then do cols' <- mapM (growCol (vLen st1)) (vCols st1); pure st1 {vCols = cols'}
      else pure st1
  (st3, fs) <- fitRow st2 v
  mapM_ (\(c, f) -> writeCol c (vLen st3) f) (zip (vCols st3) fs)
  writeIORef ref st3 {vLen = vLen st3 + 1}

-- O(1) access, 0-indexed internally; RECONSTRUCTS the product from columns
getVec :: IORef VecStore -> Int -> IO Value
getVec ref i = do
  st <- readIORef ref
  if i < 0 || i >= vLen st
    then ioError (userError ("*** SOL PANIC: precondition violated: Vector.Lin.get requires (i >= 0 and i < " ++ show (vLen st) ++ "), got i=" ++ show i ++ " ***"))
    else readRow st i

-- the element at an index that is in range
readRow :: VecStore -> Int -> IO Value
readRow st i = do
  fs <- mapM (`readCol` i) (vCols st)
  pure $ case (vRep st, fs) of
    (RScalar _, f0 : _) -> f0
    (RSoA tid ks, _) -> VData tid (soaVar tid ks) fs
    _ -> vUnit

setVec :: IORef VecStore -> Int -> Value -> IO ()
setVec ref i v = do
  st <- readIORef ref
  if i < 0 || i >= vLen st
    then ioError (userError ("*** SOL PANIC: precondition violated: Vector.Lin.set requires (i >= 0 and i < " ++ show (vLen st) ++ "), got i=" ++ show i ++ " ***"))
    else do
      (st', fs) <- fitRow st v
      mapM_ (\(c, f) -> writeCol c i f) (zip (vCols st') fs)
      writeIORef ref st'

lenVec :: IORef VecStore -> IO Int
lenVec ref = vLen <$> readIORef ref

toListVec :: IORef VecStore -> IO [Value]
toListVec ref = do
  n <- lenVec ref
  mapM (getVec ref) [0 .. n - 1]

-- Vector.range lo hi: bulk construction at native speed -- one unboxed
-- KInt column, no per-element interpretation.  `Vector.range 1 n |>
-- Vector.map f` is the fast spelling of "generate n samples": the fill is
-- this loop, the shaping is the JIT/GPU tier's map.
-- `lo`, `lo + 1`, ... : n Ints, all of which fit the column
vecRange :: Int64 -> Int -> IO Value
vecRange lo n = do
  fp <- mallocForeignPtrArray (max 1 n)
  withForeignPtr fp $ \p -> mapM_ (\i -> pokeElemOff p i (lo + fromIntegral i)) [0 .. n - 1]
  VVec <$> newIORef (VecStore n [CI (max 1 n) fp] (RScalar KInt))

-- build a fresh scalar-int vector from native results (JIT map output)
vecFromInts :: [Int64] -> IO Value
vecFromInts xs = do
  let n = max 1 (length xs)
  fp <- mallocForeignPtrArray n
  withForeignPtr fp $ \p -> mapM_ (\(i, x) -> pokeElemOff p i x) (zip [0 ..] xs)
  VVec <$> newIORef (VecStore (length xs) [CI n fp] (RScalar KInt))

-- gather rows by index into a fresh same-layout vector (JIT filter output)
gatherRows :: IORef VecStore -> [Int] -> IO Value
gatherRows ref idxs = do
  st <- readIORef ref
  let n = length idxs
      kinds = case vRep st of RScalar k -> [k]; RSoA _ ks -> ks; RUnset -> []
  cols' <- mapM (`newCol` max initialCap n) kinds
  mapM_
    ( \(j, i) ->
        mapM_ (\(c, c') -> readCol c i >>= writeCol c' j) (zip (vCols st) cols')
    )
    (zip [0 ..] idxs)
  VVec <$> newIORef (VecStore n cols' (vRep st))

-- the JIT lend: raw pointers to the unboxed columns (boxed slots are null;
-- the jittability guard proves they are never dereferenced). Sound only
-- because the vector is linear — no other owner can touch the store while
-- native code holds these.
withColPtrs :: VecStore -> (Ptr (Ptr Int64) -> IO a) -> IO a
withColPtrs st k = go (vCols st) []
  where
    go [] acc = withArray (reverse acc) k
    go (CI _ fp : r) acc = withForeignPtr fp $ \p -> go r (p : acc)
    go (CD _ fp : r) acc = withForeignPtr fp $ \p -> go r (castPtr p : acc)
    go (CB _ _ : r) acc = go r (nullPtr : acc)

-- which columns are unboxed ints, and is the layout scalar?
layoutInfo :: VecStore -> Maybe (Bool, [ColKind], String)
layoutInfo st = case vRep st of
  RScalar k -> Just (True, [k], "s:" ++ [kChar k])
  RSoA tid ks -> Just (False, ks, "r" ++ show tid ++ ":" ++ map kChar ks)
  RUnset -> Nothing
  where
    kChar KInt = 'i'
    kChar KNum = 'd'
    kChar KBox = 'b'

-- inexact Numeric rendering: integral values print bare ("2" not "2.0") so
-- a computation that lands back on an integer renders like one; everything
-- else prints the shortest Double form
renderNum :: Double -> String
renderNum d
  | isNaN d = "nan"
  | isInfinite d = if d > 0 then "inf" else "-inf"
  | d == fromIntegral r = show r
  | otherwise = show d
  where
    r = round d :: Integer

-- vecmapr's landing pad: allocate k native columns, hand their raw base
-- pointers to the filler (the JIT driver writes every row), then
-- assemble the SoA store AROUND them -- zero copy, no boxing (but for a
-- Bool field), the constructed vector is column-native from its first instant
vecFromColsM :: Int -> Int -> [ColKind] -> ([Ptr Int64] -> IO ()) -> IO Value
vecFromColsM n tid ks fill = do
  fps <- mapM (const (mallocForeignPtrArray (max 1 n))) ks
  withMany withForeignPtr fps fill
  cols <- zipWithM (nativeCol n) ks fps
  VVec <$> newIORef (VecStore n cols (RSoA tid ks))

-- a column around the n raw words native code wrote. The only boxed values a
-- kernel answers are Bools, written as 0 or 1.
nativeCol :: Int -> ColKind -> ForeignPtr Int64 -> IO Col
nativeCol n KInt fp = pure (CI (max 1 n) fp)
nativeCol n KNum fp = pure (CD (max 1 n) (castForeignPtr fp))
nativeCol n KBox fp = withForeignPtr fp $ \p -> do
  a <- newArray_ (0, max 1 n - 1)
  mapM_ (\i -> peekElemOff p i >>= \w -> writeArray a i $! vBool (w /= 0)) [0 .. n - 1]
  pure (CB (max 1 n) a)

-- fresh scalar KNum vector from JITted map output
vecFromNums :: [Double] -> IO Value
vecFromNums xs = do
  let n = max 1 (length xs)
  fp <- mallocForeignPtrArray n
  withForeignPtr fp $ \p -> mapM_ (\(i, x) -> pokeElemOff p i x) (zip [0 ..] xs)
  VVec <$> newIORef (VecStore (length xs) [CD n fp] (RScalar KNum))
