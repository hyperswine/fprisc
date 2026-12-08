-- Primitive representation signatures and the owned-result C adapters.
-- Admission is explicit per group. Representation-only entries have no adapter.
module Representation.Primitives (primitiveShape, primitiveAdapter, adapterArities) where

import Arc.Uniform (descriptorTid)
import Data.Char (toUpper)
import qualified Data.Map.Strict as M
import Representation.Types

primitiveShape :: String -> Maybe PrimitiveShape
primitiveShape name = fst <$> M.lookup name catalogue

-- The same physical names serve call selection, external declarations and
-- the post-lowering check. Admission policy remains with the verifier.
data Adapter = Adapter Int String [(Kind,String)]

adapters :: M.Map String Adapter
adapters = M.mapMaybeWithKey build catalogue
  where
    build name (PrimitiveShape args _, Just base) =
      Just (Adapter (length args) ("$arc."++base) (variants name))
    build _ (_,Nothing) = Nothing
    variants name = case name of
      "==" -> scalarVariants "rawEq" "eq"
      "!=" -> scalarVariants "rawNe" "ne"
      "str" -> scalarVariants "wordStr" "str"
      "print" -> scalarVariants "wordPrint" "print"
      _ -> []
    scalarVariants word floating =
      [(RawWord,"$arc."++word),(RawAddr,"$arc."++word),
       (RawF32,"$arc.F32"++floating),(RawF64,"$arc.F64"++floating)]

primitiveAdapter :: String -> [Kind] -> Maybe String
primitiveAdapter name kinds = do
  Adapter arity base variants <- M.lookup name adapters
  if arity /= length kinds then Nothing else pure (case (variants,kinds) of
    ([],_) -> base
    (_,kind:_) -> maybe base id (lookup kind variants)
    _ -> base)

adapterArities :: (String -> Bool) -> M.Map String Int
adapterArities admitted = M.fromList
  [(physical,arity) | (name,Adapter arity base variants)<-M.toList adapters,
    admitted name, physical<-base:map snd variants]

catalogue :: M.Map String (PrimitiveShape, Maybe String)
catalogue = M.fromList entries
  where
    adapted symbol rows = [(name,(shape,Just (symbol name))) | (name,shape) <- rows]
    representationOnly rows = [(name,(shape,Nothing)) | (name,shape) <- rows]
    operation name = case name of
      "+" -> "add"
      "-" -> "sub"
      "*" -> "mul"
      "/" -> "div"
      "<" -> "lt"
      ">" -> "gt"
      "<=" -> "le"
      ">=" -> "ge"
      "==" -> "eq"
      "!=" -> "ne"
      _ -> name
    global "String.len" = "strlen"
    global "$trmc.setTail" = "trmcSetTail"
    global name = operation name
    member = drop 1 . dropWhile (/= '.')
    qualified prefix name = prefix ++ member name
    numeric name = case break (== '.') name of
      (prefix,'.':suffix) -> prefix ++ operation suffix
      _ -> name
    uniform name = case member name of
      first:rest -> "uniform" ++ (toUpper first : rest)
      [] -> error "empty uniform primitive name"
    t = KnownValue (ScalarRep Managed)
    tagged = KnownValue UniformRep
    w = KnownValue (ScalarRep RawWord)
    a = KnownValue (ScalarRep RawAddr)
    d = KnownValue (ScalarRep RawF64)
    f = KnownValue (ScalarRep RawF32)
    s = KnownValue TextRep
    b = KnownValue (DataRep 1)
    u = KnownValue (DataRep 0)
    r = KnownValue (DataRep 3)
    o = KnownValue (DataRep 7)
    sh = PrimitiveShape
    entries = concat
      [ adapted global $
        [(x, sh [t, t] t) | x <- ["+", "-", "*", "/"]]
          ++ [(x, sh [t, t] b) | x <- ["<", ">", "<=", ">="]]
          ++ [ ("$trmc.setTail", sh [AnyValue, AnyValue] u),
               ("==", sh [AnyValue, AnyValue] b),
               ("!=", sh [AnyValue, AnyValue] b),
               ("str", sh [AnyValue] s),
               ("print", sh [AnyValue] u),
               ("strcat", sh [s, s] s),
               ("String.len", sh [s] t),
               ("error", sh [s] AnyValue),
               ("intMax", sh [u] t),
               ("intMin", sh [u] t)
             ]
      , adapted uniform $
        [("$uniform.boxAggregate",sh [AnyValue,s,KnownValue (DataRep descriptorTid)] tagged),
              ("$uniform.unboxAggregate",sh [tagged,s,KnownValue (DataRep descriptorTid)] AnyValue),
              ("$uniform.boxManaged",sh [AnyValue] tagged),
              ("$uniform.unboxManaged",sh [tagged] AnyValue),
              ("$uniform.unboxTagged",sh [tagged] t),
              ("$uniform.unboxText",sh [tagged] s),
              ("$uniform.unboxData",sh [tagged,t] AnyValue),
              ("$uniform.project",sh [tagged,t] tagged),
              ("$uniform.tagEq",sh [tagged,t,t] b)]
      , adapted (qualified "addr") $
        [ ("Addr." ++ x, sh ps result)
               | (x, ps, result) <-
                   [ ("ofI64", [w], a),
                     ("toI64", [a], w),
                     ("add", [a, t], a),
                     ("null", [u], a),
                     ("eq", [a, a], b)
                   ]
             ]
      , adapted (qualified "mem") $
        [ ("Mem." ++ x, sh ps result)
               | (x, ps, result) <-
                   [ ("read8", [a], t),
                     ("read16", [a], t),
                     ("read32", [a], t),
                     ("read64", [a], w),
                     ("write8", [a, t], u),
                     ("write16", [a, t], u),
                     ("write32", [a, t], u),
                     ("write64", [a, w], u),
                     ("atomicExchange", [a, w], w),
                     ("compareExchange", [a, w, w], w),
                     ("alloc", [t], a),
                     ("realloc", [a, t], a),
                     ("free", [a], u),
                     ("fence", [u], u),
                     ("liveAllocations", [u], t)
                   ]
             ]
      , adapted (qualified "cpu") $
        [ ("CPU." ++ x, sh ps result)
               | (x, ps, result) <-
                   [ ("csrRead", [t], w),
                     ("csrWrite", [t, w], u),
                     ("irqSave", [u], t),
                     ("irqRestore", [t], u),
                     ("irqEnable", [u], u),
                     ("wait", [u], u),
                     ("instructionFence", [u], u)
                   ]
             ]
      , adapted numeric $
        [ ("f64frombits", sh [t, t] d),
               ("f32frombits", sh [t] f),
               ("F64.ofF32", sh [f] d),
               ("F32.ofF64", sh [d] f)
             ]
          ++ concat
            [ [(p ++ x, sh [k, k] k) | x <- ["+", "-", "*", "/", "pow", "atan2"]]
                ++ [(p ++ x, sh [k, k] b) | x <- ["<", ">", "<=", ">=", "==", "!="]]
                ++ [(p ++ x, sh [k] k) | x <- ["sqrt", "log", "log2", "exp", "sin", "cos", "tan", "asin", "acos", "atan"]]
                ++ [(p ++ "ofInt", sh [t] k), (p ++ "toInt", sh [k] o), (p ++ "str", sh [k] s)]
              | (p, k) <- [("F64.", d), ("F32.", f)]
            ]
          ++ [ ("I32." ++ x, sh [t, t] t)
               | x <-
                   [ "+",
                     "-",
                     "*",
                     "/",
                     "rem",
                     "divU",
                     "remU",
                     "and",
                     "or",
                     "xor",
                     "shl",
                     "shrU",
                     "shr",
                     "rotl",
                     "rotr",
                     "setBit",
                     "clearBit",
                     "mask"
                   ]
             ]
          ++ [("I32." ++ x, sh [t, t] b) | x <- ["<", ">", "<=", ">=", "==", "!=", "ltU", "gtU", "leU", "geU", "testBit"]]
          ++ [("I32." ++ x, sh [t] t) | x <- ["not", "neg", "clz", "ctz", "popcnt", "truncN"]]
          ++ [("I32.truncNI64", sh [w] t), ("I32.toI64", sh [t] w), ("I32.toI64U", sh [t] w)]
          ++ [("I32.ofInt", sh [t] o), ("I32.ofIntU", sh [t] o)]
          ++ [("I32." ++ x, sh [t] s) | x <- ["str", "strU", "hex"]]
          ++ [("I32.toInt", sh [t] r), ("I32.toIntU", sh [t] r), ("I32.parse", sh [s] r)]
          ++ [("I64." ++ x, sh [w, w] w) | x <- ["+", "-", "*", "/", "mod", "quot", "rem", "divU", "remU", "and", "or", "xor"]]
          ++ [("I64." ++ x, sh [w, t] w) | x <- ["shl", "shrU", "shr", "rotl", "rotr", "setBit", "clearBit"]]
          ++ [("I64." ++ x, sh [w, w] b) | x <- ["<", ">", "<=", ">=", "==", "!=", "ltU", "gtU", "leU", "geU"]]
          ++ [("I64.testBit", sh [w, t] b), ("I64.mask", sh [t, t] w)]
          ++ [("I64." ++ x, sh [w] w) | x <- ["not", "neg"]]
          ++ [("I64." ++ x, sh [w] t) | x <- ["clz", "ctz", "popcnt", "toInt"]]
          ++ [("I64.truncN", sh [t] w), ("I64.ofInt", sh [t] o), ("I64.ofIntU", sh [t] o)]
          ++ [("I64." ++ x, sh [w] s) | x <- ["str", "strU", "hex"]]
          ++ [("I64.parse", sh [s] r)]
      , representationOnly [(n,sh [t,t] t) | n <- ["I32.mod","I32.quot"]]
      , adapted uniform $
        [("$uniform."++direction++name,shape)
              | (name,rep)<-[("Word",w),("Addr",a),("F64",d),("F32",f)],
                (direction,shape)<-[("box",sh [rep] tagged),("unbox",sh [tagged] rep)]]
      ]
