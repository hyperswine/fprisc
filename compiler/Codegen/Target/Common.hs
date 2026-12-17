{-# LANGUAGE LambdaCase #-}
-- Shared native output and symbol identity, independent of instruction set.
module Codegen.Target.Common
  ( ObjectFormat (..), NativeFn (..), PathFacts (..), RareCause (..), noPathFacts, usesTick, usesBump, BumpCell (..), bumpCellFor, bumpSlabCell, bumpBucketsCell, bumpRegionCell, pendStackCell, pendEntryWords, bumpSlabOwner, bumpSlabHp, bumpSlabEnd, bumpPoolAllocated, mangleName, halObjectSymbol, halCallSymbol, halCallee, functionSymbol, calleeCodeSymbol,
    immediateNullary,
    stringLabel, stringObjectWidth, rodataDirective, shallowEntry, shallowFrameLimit,
    forwardEntry, entrySlot, utf8Bytes, shrinkWrap, Tune (..), noTune, dataSyntax,
    boxedFloatLabel, boxedFloatObject, bigIntLabel, bigIntObject, BumpRefills, planBumpRefills, bumpRefill,
    nativeStackFrame, measureNativeBody, assemblyCost, tickWeightOf,
    SymbolPolicy,symbolPolicy,publicSymbols,symbolNames,
    Visibility(..),WeakSpelling(..),visibilityFor,visibilityLines ) where
import Codegen.Bounds (Report, Tok(..), Flow(..), analyse, tickWeights)
import qualified Codegen.Stack as Stack
import Codegen.IR (Name)
import qualified Codegen.IR as IR
import Codegen.Placement (isEntryCheck)
import Codegen.Frame
import Codegen.Policy (StackPolicy (..), Policy (..))
import qualified Codegen.Opcode as Opcode
import Codegen.Call (RuntimeEntry(..),runtimeSymbol)
import Codegen.Protocol (splitEntryChecks, embedded, chargesFuel)
import qualified Codegen.ControlFlow as CFG
import Codegen.Liveness (SBlock(..),selectedBlocks,selectedFlow)
import Codegen.Selected
import Data.Bits (shiftR, xor, (.&.))
import Data.Char (isAlphaNum, isAscii, isDigit, ord)
import Data.Maybe (isJust)
import Data.List (intercalate, isPrefixOf, stripPrefix)
import Data.Word (Word64)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Numeric (showHex)

-- A forwarding wrapper has no computation between its entry and tail
-- transfer. Re-declare each parameter at the selected entry pseudo: its
-- expansion preserves these registers around slow calls using private
-- frame objects. Allocation can then keep parameters in argument registers
-- on the common path. This is deliberately limited to register arities and
-- excludes self recursion, TLS argument cells, and arbitrary function bodies.
--
-- `general` (FPR_TYPED_IR_ENTRY_ARGS, docs/2026-10-22-TYPED-IR-FIB.md)
-- applies the same preservation to every function whose parameters all
-- arrive in registers: on the common path the entry's runtime calls do not
-- happen, so nothing forces a parameter into a callee-saved register just
-- to survive them; only the slow paths park and reload.
forwardEntry :: Bool -> Bool -> [Phys] -> IR.Fn -> SFn -> (SFn, [FrameObj])
forwardEntry enabled general regs fn sf
  | wrapper || general,
    not (null (sfParams sf)), length (sfParams sf) <= length regs,
    (b : _) <- [blk | blk <- IR.fnBlocks fn, IR.bId blk == IR.fnEntry fn] =
      let ps = zip (sfParams sf) regs
          operands = [OV v (Fix p) | (v, p) <- ps]
          preserve (I i) | siOpcode i == Opcode.Common Opcode.EntryCheckTick = I i
            {siDefs = operands, siUses = operands,
             siClobbers = filter (`notElem` map snd ps) (siClobbers i)}
          preserve it = it
          slots = [frameObj (entrySlot n) 8 8 Temporary (ty == IR.TVal)
                  | (n, (_, ty)) <- zip [0..] (IR.bParams b)]
       in (sf {sfBody = map preserve (sfBody sf)}, slots)
  | otherwise = (sf, [])
  where
    wrapper = enabled && case IR.fnBlocks fn of
      [b] | IR.TTailCall callee _ <- IR.bTerm b ->
        IR.calleeName callee /= IR.fnName fn
          && all (\(IR.Instr _ op) -> isEntryCheck op) (IR.bInstrs b)
      _ -> False

-- Separate from allocation's nonnegative spill IDs and saved-register IDs.
entrySlot :: Int -> Int
entrySlot n = -2000 - n

-- The hosted runtime reserves headroom for one small entry. A small frame
-- which cannot deepen the generated call chain may use that reserve.
--
-- The bound (x86-64, the hosted default; docs/perf/2026-11-17-REGALLOC-DESIGN.md).
-- A checked entry runs its check after the frame is allocated:
--   1. The check passes only when rsp + 8 >= stk_lo (= segment base +
--      FPR_STACK_HEADROOM), so the checked caller is at rsp >= stk_lo - 8.
--   2. Its call pads 8 bytes and pushes the 8-byte return address.
--   3. The shallow leaf allocates its frame, lyBytes <= 1024.
--   4. So no generated code in a shallow leaf runs below stk_lo - 1048
--      (the reserve: 8 + 16 + shallowFrameLimit).
-- What reaches a shallow leaf:
--   * A shallow leaf calls no generated function (deepens), so only a
--     checked caller or a tail transfer reaches it.
--   * A tail transfer first restores the frame it leaves, so the next entry
--     is at the same rsp.
--   * C never enters one: nativeSelect keeps the check in every function
--     whose PAP is taken, every linkable symbol, and main.
-- What C gets: a runtime call from a leaf starts at stk_lo - 1048 at the
-- lowest, 1040 bytes below a checked function's stk_lo - 8. With unix's
-- 64 KiB headroom that leaves at least 64 KiB - 1048 (minus that call's own
-- pushes). runtime/actors.c
-- asserts the headroom exceeds the reserve (FPR_SHALLOW_RESERVE).
-- Decide after allocation/layout (and self-loop formation), never from an
-- estimated frame or assembly text. Tail exits discard this frame first.
-- Unknown/generic calls are safepoints too and conservatively keep checks.
-- The remaining tick declares the tick protocol's clobbers (none: its slow
-- path saves every allocatable register); allocation assumed the entry's
-- larger set, which is safe.
shallowFrameLimit :: Int
shallowFrameLimit = 1024

shallowEntry :: StackPolicy -> Int -> [Item] -> (Bool, [Item])
shallowEntry policy bytes items
  | policy == StackCheckShallow, bytes <= shallowFrameLimit,
    not (any deepens items) = (True, concatMap strip items)
  | otherwise = (False, items)
  where
    entry = isJust . splitEntryChecks
    deepens (I i) = not (entry i) && siControl i /= Return
      && any (\c -> callSafepoint c || callTarget c == runtimeSymbol ApplyEntry) (siCalls i)
    deepens _ = False
    strip (I i) | Just (_, fuel) <- splitEntryChecks i = map I fuel
    strip i = [i]

data ObjectFormat = MachO | ELF deriving (Eq, Ord, Show)

-- Source exports and linkable implementation symbols have different
-- visibility. A private implementation entry is strong and hidden even in a
-- weak library unit. Its code and static PAP must use the same policy.
data SymbolPolicy=SymbolPolicy (S.Set Name) (S.Set Name) deriving (Eq,Show)
data Visibility=UnitLocal | PublicSymbol | WeakSymbol | HiddenSymbol deriving (Eq,Show)
data WeakSpelling=WeakDirective | WeakDefinitionDirective deriving (Eq,Show)

symbolPolicy :: S.Set Name -> S.Set Name -> Either String SymbolPolicy
symbolPolicy public private
  | S.null (public `S.intersection` private)=Right (SymbolPolicy public private)
  | otherwise=Left "symbol policy: public/private export overlap"
publicSymbols :: S.Set Name -> SymbolPolicy
publicSymbols ns=SymbolPolicy ns S.empty
symbolNames :: SymbolPolicy -> S.Set Name
symbolNames (SymbolPolicy a b)=a<>b
visibilityFor :: Bool -> SymbolPolicy -> Name -> Visibility
visibilityFor weak (SymbolPolicy public private) n
  | n `S.member` private=HiddenSymbol
  | n `S.notMember` public=UnitLocal
  | weak && '@' `notElem` n=WeakSymbol
  | otherwise=PublicSymbol
visibilityLines :: ObjectFormat -> WeakSpelling -> Visibility -> String -> [String]
visibilityLines fmt spelling visibility sym=case visibility of
  UnitLocal->[]
  PublicSymbol->[global]
  WeakSymbol->["    "++(case spelling of WeakDirective->".weak ";WeakDefinitionDirective->".weak_definition ")++sym]
  HiddenSymbol->[global,"    "++(if fmt==MachO then ".private_extern " else ".hidden ")++sym]
  where global="    .globl "++sym

data NativeFn = NativeFn
  { nfName :: String,
    nfFrameDescription :: String, -- frame and allocation details shared by both diagnostic views
    nfLines :: [String], -- the assembly, header comment through the bound line
    nfReport :: Report,
    nfStack :: Stack.Frame, -- physical layout and selected call boundaries
    nfNullaries :: [(Int, Int)], -- the unit-local nullary objects referenced
    nfStrings :: [String], -- the string literals referenced (an unreachable arm's reason); the unit emits one object per distinct text, `stringLabel`
    nfBoxedFloats :: [(IR.Width,Integer)], -- RV32 immutable numeric leaves, emitted once per IEEE width/bit pattern
    nfBigInts :: [Integer], -- big-integer literals, emitted once per value (`bigIntObject`)
    nfTicks :: Bool, -- a fuel tick calls the unit's register-saving wrapper (fpr_fuel_save_local)
    nfBumps :: Bool, -- an inline bump's refill calls the unit's register-saving wrapper (fpr_alloc_save_local)
    nfPaths :: PathFacts -- what `fpr wcet` needs to know of this code and the text does not say
  }

-- Facts about one function's machine code for the cycle analysis of the
-- linked image (Wcet, docs/2026-12-12-FPR-WCET.md). The labels are
-- assembler symbols of this function. Only the RISC-V target fills them in.
data PathFacts = PathFacts
  { pfRare :: [(String, RareCause, String)], -- the label of an exact-Int slow path, when it runs, and the runtime entry it calls
    pfSmallCalls :: [String], -- runtime entries this function calls, outside those paths, only on operands and results the range pass proved small
    pfSelfLoop :: [String] -- the labels a self tail call jumps to
  }
  deriving (Eq, Show)

data RareCause
  = IntNotSmall -- an Int operand or the Int result is outside the small range
  | IntNotSmallOrZero -- likewise, or the divisor is 0
  | EqNotSmall [Int] -- an operand of == is not a small Int; both are Ints when these parameters of the function are
  deriving (Eq, Show)

noPathFacts :: PathFacts
noPathFacts = PathFacts [] [] []

-- the symbol encoding of Codegen.mangle (ASCII alphanumerics stay, every
-- other character is `_xHH`); repeated here so this module needs nothing
-- from Codegen
-- v1.0 §1.3 / Q12: 010 small immediates: (payload << 8) | (code << 3) | 2
--   code 0 = Unit (0, 0) -> 2
--   code 1 = Bool (1, 0) -> 10, (1, 1) -> 266
--   code 2 = List Nil (2, 0) -> 18
--   code 3 = Byte (reserved)
--   code 4 = Option None (7, 0) -> 34
immediateNullary :: Int -> Int -> Maybe Integer
immediateNullary 0 0 = Just 2
immediateNullary 1 0 = Just 10
immediateNullary 1 1 = Just 266
immediateNullary 2 0 = Just 18
immediateNullary 7 0 = Just 34
immediateNullary _ _ = Nothing

mangleName :: String -> String
mangleName = concatMap enc
  where
    enc c
      | isAscii c && isAlphaNum c = [c]
      | otherwise = "_x" ++ pad (showHex (ord c) "")
    pad s = if length s < 2 then '0' : s else s

-- Boxed foreign declarations export a closure object and a saturated C entry.
halObjectSymbol :: Name -> String
halObjectSymbol name = "fpr_g_" ++ mangleName (runtimeName name)

-- Keep the boxed host ABI independent of the public source spelling.
runtimeName :: Name -> Name
runtimeName "String.len" = "strlen"
runtimeName "String.at" = "charAt"
runtimeName "String.sub" = "substr"
runtimeName "String.fromCode" = "chr"
runtimeName n = n

halCallSymbol :: Name -> Int -> String
halCallSymbol name arity = halObjectSymbol name ++ "_call" ++ show arity

halCallee :: Name -> Int -> IR.Callee
halCallee name arity = IR.Callee name (IR.Foreign (halCallSymbol name arity))
  (replicate arity IR.TVal) IR.TVal

calleeCodeSymbol :: IR.Callee -> CodeSymbol
calleeCodeSymbol callee=CodeSymbol $ case IR.calleeKind callee of
  IR.Local->functionSymbol (IR.calleeName callee)
  IR.Imported->functionSymbol (IR.calleeName callee)
  IR.Foreign name->name
  IR.Generated name->name

functionSymbol :: Name -> String
functionSymbol n | Just sym <- stripPrefix "$vkernel:" n = sym
functionSymbol n = "fpr_fn_" ++ mangleName n

boxedFloatLabel :: IR.Width -> Integer -> String
boxedFloatLabel width bits = ".Ltir_float" ++ show (IR.widthBits width) ++ "_" ++ showHex bits ""

-- runtime/fpr.h: boxed F64 is fpr_num64_t (uint64 length and value),
-- boxed F32 is RV32 bits_t (word-sized length and value). Both are opaque
-- T_BITS leaves to generic walkers. No runtime allocation is needed.
boxedFloatObject :: IR.Width -> Integer -> [String]
boxedFloatObject width bits =
  ["    .balign 8",boxedFloatLabel width bits ++ ":","    .long 9004",
   "    .long " ++ (if width == IR.W64 then "5" else "6"),
   "    " ++ directive ++ " " ++ show (IR.widthBits width),
   "    " ++ directive ++ " " ++ show bits,""]
  where directive = if width == IR.W64 then ".quad" else ".word"

-- A big-integer literal (Codegen.Expression, OBigInt) as an immortal T_BIGINT
-- object in the unit's data: runtime/fpr.h bigint_t, {tid 9009, var (1 when
-- negative), word length in limbs, 64-bit little-endian magnitude limbs}.
-- The limbs are 8-aligned, so a 32-bit word pads after the length. One
-- object per value; `.L` becomes the Mach-O private prefix as for strings.
bigIntLabel :: Integer -> String
bigIntLabel n = ".Ltirbig_" ++ (if n < 0 then "m" else "p") ++ showHex (abs n) ""

bigIntObject :: IR.Width -> ObjectFormat -> Integer -> [String]
bigIntObject width fmt n =
  let label = case fmt of MachO -> drop 1 (bigIntLabel n); ELF -> bigIntLabel n
      limbs = go (abs n) where go 0 = []; go m = (m `mod` 2 ^ (64 :: Int)) : go (m `div` 2 ^ (64 :: Int))
      size = if width == IR.W64 then ["    .quad " ++ show (length limbs)] else ["    .long " ++ show (length limbs), "    .long 0"]
   in ["    .balign 8", label ++ ":", "    .long 9009", "    .long " ++ (if n < 0 then "1" else "0")] ++ size
        ++ ["    .quad " ++ show l | l <- limbs] ++ [""]

-- the unit-local label of a string literal the native text names: by the
-- text's FNV-1a hash, so two functions naming one text share one object
-- (Codegen dedupes by label); `.L` becomes the Mach-O private prefix in the
-- target's gsym
stringLabel :: String -> String
stringLabel s = ".Ltirstr_" ++ showHex (foldl step 14695981039346656037 (utf8Bytes s)) ""
  where
    step :: Word64 -> Int -> Word64
    step h b = (h `xor` fromIntegral b) * 1099511628211

-- a String object as Codegen.strFor emits it: {tid 9000, var 0, byte length,
-- bytes}, UTF-8 for codepoints from 0x100, raw bytes below (wire data); the
-- label in the format's spelling (Mach-O's private prefix is `L`)
stringObjectWidth :: IR.Width -> ObjectFormat -> String -> [String]
stringObjectWidth width fmt s =
  let bs = utf8Bytes s
      label = case fmt of MachO -> drop 1 (stringLabel s); ELF -> stringLabel s
   in ["    .balign 8", label ++ ":", "    .long 9000", "    .long 0", (if width == IR.W64 then "    .quad " else "    .long ") ++ show (length bs)]
        ++ byteLines bs ++ [""]
  where
    byteLines [] = []
    byteLines xs = let (a, b) = splitAt 16 xs in ("    .byte " ++ intercalate ", " (map show a)) : byteLines b

utf8Bytes :: String -> [Int]
utf8Bytes = concatMap enc
  where
    enc c
      | v < 0x100 = [v]
      | v < 0x800 = [0xC0 + shiftR v 6, 0x80 + (v .&. 0x3F)]
      | v < 0x10000 = [0xE0 + shiftR v 12, 0x80 + (shiftR v 6 .&. 0x3F), 0x80 + (v .&. 0x3F)]
      | otherwise = [0xF0 + shiftR v 18, 0x80 + (shiftR v 12 .&. 0x3F), 0x80 + (shiftR v 6 .&. 0x3F), 0x80 + (v .&. 0x3F)]
      where v = ord c

-- the read-only data section in the target's own syntax: Mach-O takes
-- __DATA,__const, since the section may hold relocations to code symbols
rodataDirective :: ObjectFormat -> String
rodataDirective = \case
  MachO -> "    .section __DATA,__const"
  ELF -> "    .section .rodata"

-- A unit's data (function-value objects, the module table, strings,
-- floats, nullary objects, the constructor table) in the object format's
-- spelling (docs/2026-10-22-TYPED-IR-RETIREMENT.md).  ELF data needs no
-- change on AArch64 or x86-64.  Mach-O needs the data rules the retired A64
-- translator applied: a leading underscore on a
-- C-visible symbol in `.globl`, `.quad` and a label definition, `L` for a
-- `.L` local label, and `__DATA,__const` for `.rodata` (the section holds
-- relocations to code, which ld64 refuses in __TEXT).
dataSyntax :: ObjectFormat -> [String] -> [String]
dataSyntax ELF = id
dataSyntax MachO = map (locals . line)
  where
    line l
      | Just rest <- stripPrefix "    .globl " l = "    .globl " ++ intercalate ", " (map (sym . trim) (splitC rest))
      | Just rest <- stripPrefix "    .private_extern " l = "    .private_extern " ++ sym (trim rest)
      | Just rest <- stripPrefix "    .quad " l, (c : _) <- dropWhile (== ' ') rest, not (isDigit c), c /= '-' = "    .quad " ++ sym (trim rest)
      | "    .section .rodata" `isPrefixOf` l = "    .section __DATA,__const"
      | (name, ':' : rest) <- break (== ':') l, not (null name), all (/= ' ') name,
        not ("." `isPrefixOf` name) || ".L" `isPrefixOf` name = sym name ++ ":" ++ rest
      | otherwise = l
    sym s = if ".L" `isPrefixOf` s then s else '_' : s
    trim = dropWhile (== ' ') . reverse . dropWhile (== ' ') . reverse
    splitC t = case break (== ',') t of
      (x, []) -> [x]
      (x, _ : r) -> x : splitC r
    -- the post pass: every ".L" becomes "L" (labels and references alike)
    locals [] = []
    locals ('.' : 'L' : r) = 'L' : locals r
    locals (c : r) = c : locals r

-- Shrink-wrapping (FPR_TYPED_IR_SHRINK_WRAP, docs/2026-10-22-TYPED-IR-FIB.md):
-- the callee-saved registers the allocation uses are saved at the start of
-- the deepest block that dominates every instruction naming one of them,
-- instead of in the prologue, and restored only by the returns that block
-- dominates.  Taken only when that is sound and gains something:
--
--   * the block is not the entry block (nothing would move);
--   * it is on no cycle (a loop back to it would save the function's own
--     values over the caller's);
--   * every return reachable from it is dominated by it (no path leaves
--     the function with a saved register changed but not restored).
--
-- Returns that the block does not dominate never see a saved register
-- changed, so their epilogue skips the restores (`norestore`).  The result
-- marks the save point with a `saves.here` pseudo for the target to expand;
-- Nothing means: keep the prologue saves.
-- The carrying flag serves the frameless entry: when the frame (and with
-- it the saved link and the spill slots) may be placed after the entry
-- block, any block that calls or touches a frame slot must be dominated
-- by the placement point, so those blocks count as uses too.
shrinkWrap :: Bool -> [Phys] -> [Item] -> Maybe [Item]
shrinkWrap carrying saved items
  | null saved = Nothing
  | otherwise = do
      let uses = [bk | (bk,(_,ins)) <- numbered, any namesSaved ins]
          live = CFG.reachable flow
      case uses of
        [] -> Nothing
        _ | any (`S.notMember` live) uses -> Nothing
        _ -> do
          let common = foldr1 S.intersection [doms M.! u | u <- uses]
          (_,point) <- S.lookupMax (S.map (\c -> (S.size (doms M.! c),c)) common)
          let descendants = fst (CFG.walkBlocks (`M.lookup` edges) (edges M.! point))
              exits = [bk | (bk,(_,ins))<-numbered, bk==point || S.member bk descendants,
                            any ((==Return) . siControl) ins]
              dominated bk = S.member point (doms M.! bk)
              mark (bk,(block,ins)) = map ILabel (sbLabels block)
                ++ [I savesHere | bk==point]
                ++ map (I . (if dominated bk then id else noRestore)) ins
          if point==IR.BId 0 || S.member point descendants || any (not . dominated) exits
            then Nothing else Just (concatMap mark numbered)
  where
    savesHere = plainOpcode (Opcode.Common Opcode.SavesHere) [] []
    savedSet = S.fromList saved
    namesSaved i = any isSaved (siDefs i ++ siUses i)
      || carrying && (not (null (siCalls i)) || any isFrameRef (siUses i))
    isSaved = \case OP r -> S.member r savedSet; _ -> False
    isFrameRef = \case OF {} -> True; _ -> False
    noRestore i | siControl i == Return = i {siAnnotation = SkipRestores}
                | otherwise = i
    groups = selectedBlocks (const []) items
    numbered = zip (map IR.BId [0..]) groups
    edges = M.map S.toList (CFG.successors flow)
    flow = selectedFlow groups
    doms = CFG.dominators flow

-- The fib experiments' switches (docs/2026-10-22-TYPED-IR-FIB.md), each its
-- own cache identity; the link pairs are on unless 0, the rest off.
-- `noTune` is everything off (the tests' explicit baseline).
data Tune = Tune
  { tuneEntryArgs :: Bool, -- FPR_TYPED_IR_ENTRY_ARGS: parameters stay in their registers through the entry
    tuneShrinkWrap :: Bool, -- FPR_TYPED_IR_SHRINK_WRAP: callee saves at a dominating, acyclic block
    tuneFpPool :: Bool, -- hosted A64 d8..d15, preserved by its actor context
    tuneLinkPairs :: Bool, -- FPR_TYPED_IR_LINK_PAIRS (on unless 0): the frame link as one stp/ldp
    tuneSplit :: Bool -- C9 stage 2 (docs/perf/2026-11-17-REGALLOC-DESIGN.md): hosted x86-64 spill code; FPR_NO_X64_SPLIT=1 is off
  }
  deriving (Eq, Show)

noTune :: Tune
noTune = Tune False False False False False

-- the body has a fuel tick, whose slow path is the unit's saving wrapper
usesTick :: [Item] -> Bool
usesTick = any fuelItem

fuelItem :: Item -> Bool
fuelItem (I i) = maybe False chargesFuel (embedded (siOpcode i))
fuelItem _ = False

-- the body has an inline bump, whose refill is the unit's saving wrapper
usesBump :: [Item] -> Bool
usesBump items = or [siOpcode i == Opcode.Common Opcode.BumpAlloc | I i <- items]

-- Pool only identical placed destinations and sizes. The destination is a
-- definition, not a live input; A64/RV may park the nested return PC there.
-- Thresholds are derived by each target from emitted instruction savings.
type BumpRefills = M.Map (String,Integer) Label
planBumpRefills :: Int -> [Item] -> BumpRefills
planBumpRefills minimumUses items = M.fromList
  [(key,Label ("bump_shared_"++show n)) | (n,key)<-zip [0::Int ..] eligible]
  where
    counts=M.fromListWith (+) [(key,1::Int) | I i<-items,Just key<-[bumpKey i]]
    eligible=M.keys (M.filter (>=minimumUses) counts)
bumpRefill :: BumpRefills -> SInstr -> Maybe Label
bumpRefill pools i = bumpKey i >>= (`M.lookup` pools)
bumpKey :: SInstr -> Maybe (String,Integer)
bumpKey i=case (siOpcode i,siDefs i,siUses i) of
  (Opcode.Common Opcode.BumpAlloc,[OP (Phys d)],[OI raw]) -> Just (d,raw)
  _ -> Nothing

-- The inline bump allocation (docs/2026-11-03-INLINE-BUMP-ALLOC.md): the
-- cell's footprint exactly as alloc_in computes it (prefix plus payload,
-- rounded together to 16), its bucket index, and the zero pad alloc_in
-- writes after the payload.  Word offsets below are runtime/fpr.h's, pinned
-- there by static assertions: hart cells 58-60 (region_bytes, bump_slab,
-- bump_bkt), the slab's owner/hp/end words and the pool's allocated word.
data BumpCell = BumpCell { bcPrefix :: Integer, bcRaw :: Integer, bcTotal :: Integer, bcIndex :: Integer, bcPad :: Maybe Integer }
  deriving (Eq, Show)

-- Nothing: this cell keeps the fpr_alloc call.  The bound is the RISC-V
-- I-type immediate (signed 12 bits): every target adds the total as one
-- immediate and reads the bucket head at 8*index from the bucket array, so a
-- cell is inline when its total fits in 2032 bytes (250 fields); a larger
-- cell is no less correct on the call path, and none exists in practice.
bumpCellFor :: Policy -> Integer -> Maybe BumpCell
bumpCellFor policy = bumpCellWith (if polCompactCells policy then 8 else 16)

bumpCellWith :: Integer -> Integer -> Maybe BumpCell
bumpCellWith prefix raw
  | raw <= 0 || total > 2032 = Nothing
  | otherwise = Just (BumpCell prefix raw total (total `div` 16 - 1) (if total - prefix - raw > 0 then Just raw else Nothing))
  where total = ((raw + prefix + 15) `div` 16) * 16

bumpRegionCell, bumpSlabCell, bumpBucketsCell :: Int
bumpRegionCell = 58
bumpSlabCell = 59
bumpBucketsCell = 60
-- runtime/fpr.h pend_stack: the running actor's pending call-region stack
-- (fpr_pends_t: v, n, cap at words 0..2), or 0; an entry (fpr_pend_t) is
-- seq, pool, mark, scope, pendEntryWords words
pendStackCell :: Int
pendStackCell = 61
pendEntryWords :: Integer
pendEntryWords = 4
-- in words: fpr_slab_t owner/hp/end, fpr_pool_t allocated
bumpSlabOwner, bumpSlabHp, bumpSlabEnd, bumpPoolAllocated :: Integer
bumpSlabOwner = 1
bumpSlabHp = 4
bumpSlabEnd = 5
bumpPoolAllocated = 2

-- Out-of-stream entry shims and interposable symbols are open stack
-- boundaries even when all calls in the allocated body have known frames.
nativeStackFrame :: Stack.ABI -> Layout -> Name -> Visibility -> Bool -> Bool -> [Item] -> Stack.Frame
nativeStackFrame abi layout name visibility reserved darwinTlv =
  Stack.selectedFrame abi layout (CodeSymbol symbol)
    (["interposable-entry:" ++ symbol | visibility == WeakSymbol]
     ++ ["segmented-stack-reservation" | reserved]
     ++ ["darwin-tlv-boundary" | darwinTlv])
  where symbol = functionSymbol name

isAsmInstruction :: String -> Bool
isAsmInstruction l = case dropWhile (== ' ') l of
  "" -> False
  '#' : _ -> False
  '.' : _ -> False
  t -> last t /= ':'

assemblyCost :: [String] -> Int
assemblyCost = length . filter isAsmInstruction

-- Weighted fuel ticks (docs/2026-11-11-WEIGHTED-TICKS.md).  Each tick item
-- (the entry's, a loop's, an inlined callee's, a counted one) leaves here
-- with its weight as its one immediate use: the worst-case number of
-- target instructions from it to the next tick or an exit
-- (Codegen.Bounds.tickWeights), measured on this target's own rendering.
--
-- The function is rendered once.  Assigning a weight changes only how its
-- tick prints, so only the ticks are rendered again; and only when one of
-- them then prints a different number of instructions (a weight too large
-- for one subtract) is the stream measured a second time, each tick taking
-- the larger answer.  A function with a tick-free cycle keeps its unit
-- ticks; `analyse` reports it UNBOUNDED.  The result is the rendered
-- assembly and its report, both taken from the same final stream.
measureNativeBody :: Bool -> [Tok] -> ([String] -> Int) -> Int -> BumpRefills
                  -> (Item -> [String]) -> [Item] -> ([String], Report)
measureNativeBody enabled prologue cost refillCost pools render body =
  (concat [ls | (_,ls,_) <- final], analyse (prologue ++ [t | (_,_,t) <- final]))
  where
    measured it = let ls = render it in (it,ls,token it ls)
    token (ILabel (Label l)) _ = TLabel l
    token (I i) ls = TIns
      { tCost = cost ls + (if isJust (bumpRefill pools i) then refillCost else 0),
        tFlow = case siControl i of
          Next -> FNext
          CondTo labels -> FCond [l | Label l <- labels]
          JumpTo (Label l) -> FJump l
          Return -> FExit,
        tReset = any callSafepoint (siCalls i),
        tCCalls = length (filter callRuntime (siCalls i)) }
    first = map measured body
    final
      | not enabled || not (any fuelItem body) = first
      | otherwise = case weights first of
          Nothing -> first
          Just w1 ->
            let second = assign w1 first
            in if tickCosts second == tickCosts first then second
               else case weights second of
                 Nothing -> first
                 Just w2 -> assign (zipWith max w1 w2) first
    weights rows = tickWeights ([(t,False) | t <- prologue] ++ [(t,fuelItem it) | (it,_,t) <- rows])
    tickCosts rows = [t | (it,_,t) <- rows, fuelItem it]
    assign (w:ws) ((I i,_,_):rest) | fuelItem (I i) =
      measured (I (i {siUses = [OI (toInteger w)]})) : assign ws rest
    assign ws (row:rest) = row : assign ws rest
    assign _ [] = []

-- what a tick item charges: its weight when measurement assigned one, the
-- counted tick's own count, one unit otherwise
tickWeightOf :: [Operand] -> Integer
tickWeightOf uses = case uses of [OI n] -> n; _ -> 1

