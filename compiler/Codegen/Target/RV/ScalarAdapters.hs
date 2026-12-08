-- Exact non-trapping, non-allocating selections in the RV64 builtin ARC ABI.
-- Selection and resource analysis share this description: an earlier OCall
-- does not imply a runtime call when this complete checked adapter is emitted.
module Codegen.Target.RV.ScalarAdapters
  (ScalarAdapter(..),WordBinary(..),scalarAdapter) where

import Codegen.IR (Callee(..),CalleeKind(..),Ty(..),CmpOp(..))
import Codegen.Target.Common (functionSymbol)

data WordBinary = WordAdd | WordSub | WordAnd | WordOr | WordXor deriving (Eq,Show)
data ScalarAdapter
  = Binary WordBinary | WordNot | WordFromInt | WordToInt
  | Compare CmpOp | AddressIdentity | AddressNull | AddressAdd
  -- An I32 is its sign-extended value, tagged; an I64 is its raw bits.
  | I32Binary WordBinary | I32Not | I32Negate
  | I32FromI64 | I32ToI64 | I32ToI64U | CompareUnsigned CmpOp
  deriving (Eq,Show)

-- A reserved source spelling alone is not proof: check the actual foreign
-- symbol, complete word signature and saturated arity. Callers additionally
-- establish RV64/BuiltinArc selection; no other profile uses these facts.
scalarAdapter :: Callee -> Int -> Maybe ScalarAdapter
scalarAdapter c arity
  | calleeKind c/=Foreign (functionSymbol (calleeName c))
    || calleeParams c/=replicate arity TVal || calleeResult c/=TVal = Nothing
  | otherwise = case (calleeName c,arity) of
      ("$arc.I64add",2)->Just (Binary WordAdd)
      ("$arc.I64sub",2)->Just (Binary WordSub)
      ("$arc.I64and",2)->Just (Binary WordAnd)
      ("$arc.I64or",2)->Just (Binary WordOr)
      ("$arc.I64xor",2)->Just (Binary WordXor)
      ("$arc.I64not",1)->Just WordNot
      ("$arc.I64truncN",1)->Just WordFromInt
      ("$arc.I64toInt",1)->Just WordToInt
      ("$arc.I64eq",2)->Just (Compare Eq)
      ("$arc.I64ne",2)->Just (Compare Ne)
      ("$arc.I64lt",2)->Just (Compare Lt)
      ("$arc.I64gt",2)->Just (Compare Gt)
      ("$arc.I64le",2)->Just (Compare Le)
      ("$arc.I64ge",2)->Just (Compare Ge)
      ("$arc.I32add",2)->Just (I32Binary WordAdd)
      ("$arc.I32sub",2)->Just (I32Binary WordSub)
      ("$arc.I32and",2)->Just (I32Binary WordAnd)
      ("$arc.I32or",2)->Just (I32Binary WordOr)
      ("$arc.I32xor",2)->Just (I32Binary WordXor)
      ("$arc.I32not",1)->Just I32Not
      ("$arc.I32neg",1)->Just I32Negate
      ("$arc.I32truncNI64",1)->Just I32FromI64
      ("$arc.I32toI64",1)->Just I32ToI64
      ("$arc.I32toI64U",1)->Just I32ToI64U
      ("$arc.I32eq",2)->Just (Compare Eq)
      ("$arc.I32ne",2)->Just (Compare Ne)
      ("$arc.I32lt",2)->Just (Compare Lt)
      ("$arc.I32gt",2)->Just (Compare Gt)
      ("$arc.I32le",2)->Just (Compare Le)
      ("$arc.I32ge",2)->Just (Compare Ge)
      ("$arc.I32ltU",2)->Just (CompareUnsigned Lt)
      ("$arc.I32gtU",2)->Just (CompareUnsigned Gt)
      ("$arc.I32leU",2)->Just (CompareUnsigned Le)
      ("$arc.I32geU",2)->Just (CompareUnsigned Ge)
      ("$arc.rawEq",2)->Just (Compare Eq)
      ("$arc.rawNe",2)->Just (Compare Ne)
      ("$arc.lt",2)->Just (Compare Lt)
      ("$arc.gt",2)->Just (Compare Gt)
      ("$arc.le",2)->Just (Compare Le)
      ("$arc.ge",2)->Just (Compare Ge)
      ("$arc.addrofI64",1)->Just AddressIdentity
      ("$arc.addrtoI64",1)->Just AddressIdentity
      ("$arc.addrnull",1)->Just AddressNull
      ("$arc.addradd",2)->Just AddressAdd
      ("$arc.addreq",2)->Just (Compare Eq)
      _->Nothing
