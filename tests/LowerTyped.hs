-- P2 typed lowering, slice 1: Codegen.LowerTyped gives the native function
-- Codegen.Expression gives for the erasure of the same checked function.
import Compiler.VectorLayout (VectorBuilder(..), builderRuntimeName)
import qualified Core.VectorRead as Read
import Codegen.Policy
import Codegen (emitNativeUnit, NativeInput(..), Emission (..), TypedUse (..), NativeMode (..), NativeBackend (..), Target (..), rv64, foreignEntries)
import Codegen.IR (Width (..))
import qualified Codegen.IR as I
import Codegen.Target.A64 (ObjectFormat(ELF),HartAccess(HartX28))
import Codegen.Target.RV (RVHart (..))
import Codegen.Target.Common (noTune, publicSymbols)
import Compiler.DataLayout (Kind (KI))
import Core.Opt.ProductParameters (emptyProductParameters, withCheckedKinds)
import qualified Data.Set as S
import qualified Core.Opt.Vector.Site as Site
import qualified Core.LoweringPlan as P
import Core.LoweringPlan (TE(..),keyName)
import Core.Primitives (entryTickName)
import qualified Codegen.Expression as Lower
import qualified Codegen.LowerTyped as Typed
import Data.Functor.Identity (Identity(..))
import Core.Identity (BinderId (..), Namespace (..))
import qualified Core.Region.Syntax as R
import Core.Syntax (Core (..))
import qualified Core.ProductResult as Product
import Representation.Contract (Rep(..))
import Core.LoweringPlan.Normalize (normalizePlan)
import Core.Opt.Pipeline (normIn, buildStringsIn)
import Control.Exception (ErrorCall (..), evaluate, try)
import Data.List (isInfixOf)
import Core.Alpha (canonical)
import qualified Core.Typed.Layout as CheckedLayout
import Core.Typed.Syntax
import Ownership.Shape (LShape (..))
import Type.Syntax (Type (..), Scheme (..))
import Control.Monad (unless)
import Data.Either (isLeft, isRight)
import qualified Data.Map.Strict as M

-- Independent representation oracle for the production lowering plan.
planCore r layout f = do
  Typed.EntryPlan _ params body <- Typed.functionPlan r layout f
  pure (map (keyName . P.KBinder . fst) params,toCore body)

-- the erased form a plan node stands for
toCore :: TE -> Core
toCore t = case t of
  PRef k -> CVar (keyName k)
  PGlobal g -> CVar g
  PInt i -> CInt i
  PBool b -> CMk 1 (if b then 1 else 0) []
  PApp h as -> foldl CApp (CVar h) (map toCore as)
  PTick -> CApp (CVar entryTickName) (CInt 0)
  PIf a b c -> CIf (toCore a) (toCore b) (toCore c)
  PLet k a b -> CLet (keyName k) (toCore a) (toCore b)
  PErr m -> CErr m
  PEqInt a i -> CApp (CApp (CVar "==") (toCore a)) (CInt i)
  PTag tid var a -> CTagEq tid var (toCore a)
  PMk tid var fs -> CMk tid var (map toCore fs)
  PProj i a -> CProj i (toCore a)
  PStr str -> CStr str
  PStrEq a str -> CApp (CApp (CVar "==") (toCore a)) (CStr str)
  PCall f as -> foldl CApp (toCore f) (map toCore as)
  PLam ks b -> CLam (map keyName ks) (toCore b)
  PList xs -> foldr (\x rest -> CApp (CApp (CVar "Cons") (toCore x)) rest) (CVar "Nil") xs

check :: String -> Bool -> IO ()
check label ok = unless ok (error label)

tInt, tBool :: Type
tInt = TC "Int"
tBool = TC "Bool"

ex :: Type -> Node -> Expr
ex t = Expr t LU Generated Nothing

binder :: Int -> String -> Type -> Binder
binder i n t = Binder (BinderId (Namespace "test") i) n (Forall [] [] t) LU

local :: Binder -> Expr
local b = ex (binderType b) (Var (Local (binderId b)))

global :: String -> Type -> Expr
global n t = ex t (Var (Global n (Forall [] [] t)))

call :: Type -> String -> [Expr] -> Expr
call result f args = foldl (\h a -> ex result (Apply h a)) (global f (TFn tInt result)) args

int :: Integer -> Expr
int = ex tInt . IntValue

app :: String -> [Core] -> Core
app f = foldl CApp (CVar f)

layout :: Typed.Layout
layout = Typed.Layout (`M.lookup` M.fromList [("True", (1, 1, 0)), ("False", (1, 0, 0))]) ["True", "False"] M.empty (const [])

-- lower the typed function and its erasure with the same context. The
-- plan carries the optimizer's let normalization (the `True` below), so the
-- erasure is given it too, as it is before the erased lowering in a compile.
lowerings :: Function -> Core -> (Either String String, Either String String)
lowerings fn erased0 =
  let name = functionName fn
      erased = normIn (S.fromList params) erased0
      params = map binderName (functionParameters fn)
      prog = M.singleton name (params, erased)
      e = Lower.lowerFn m2Policy prog M.empty M.empty name (params, erased)
      t = Typed.lowerFn Typed.allRewrites m2Policy layout prog M.empty M.empty fn
   in (show <$> e, show <$> t)

agrees :: Function -> Core -> Bool
agrees fn erased = case lowerings fn erased of
  (Right a, Right b) -> a == b
  _ -> False

main :: IO ()
main = do
  let fields=[CInt 1,CInt 2]
      mk=CMk 12 0 fields
      tailTree leaf=CRequireRep UniformRep (CLet "before" mk (CIf (CVar "condition") leaf (CErr "stop")))
      packed=app "$product.pack2" fields
      reused=app "$reuse.fresh" [CVar "cell",mk]
  check "product rewrites preserve requirements, initializers and failing arms"
    (Product.packCore (const True) (tailTree mk)==Right (tailTree packed)
      && Product.reuseCore (CVar "cell") (tailTree mk)==Right (tailTree reused))
  check "a captured pack marker or unsupported product width is refused"
    (isLeft (Product.packCore (const False) mk)
      && all (isLeft . Product.packCore (const True) . CMk 12 0) [[],[CInt 1],replicate 9 (CInt 1)])
  let fnType = TFn tInt tInt
      effect = call tInt "next" [int 1]
      cast t x = ex t (Apply (global "$cast" (TFn (exprType x) t)) x)
      localCast = binder 401 "$cast" fnType
      planned ps body = fmap snd (planCore Typed.noRewrites layout (Function "castTest" ps body))
  let addr=TC "Addr"
      str=TC "String"
      symbol=global "Addr.symbol" (TFn str addr)
      literal=ex str (StringValue "_test_link")
      address arg=ex addr (Apply symbol arg)
      planAddress ps body=CheckedLayout.plannedFunction <$> CheckedLayout.planFunction (Namespace "address") M.empty
        (TypeContext [] M.empty) (Function "address" ps body)
      arg=binder 402 "s" str
      localSymbol=binder 403 "Addr.symbol" (TFn str addr)
      arcPolicy=m2Policy {polProfile=BuiltinArc,polFuel=False,polStackCheck=StackStatic}
  check "literal address lowers through the typed path to a linker relocation"
    (case fmap (Typed.lowerFn Typed.noRewrites arcPolicy layout M.empty M.empty M.empty) (planAddress [] (address literal)) of
      Right (Right ir) -> [sym | b<-I.fnBlocks ir, I.Instr _ (I.OSymbol sym)<-I.bInstrs b]==["_test_link"]
      _ -> False)
  check "the linker intrinsic rejects a computed name and a bare function reference"
    (isLeft (planAddress [arg] (address (local arg))) && isLeft (planAddress [] symbol))
  check "a local with the intrinsic spelling remains a normal call"
    (case planAddress [localSymbol] (ex addr (Apply (local localSymbol) literal)) of
      Right fn -> case exprNode (functionBody fn) of Apply _ _ -> True; _ -> False
      Left _ -> False)
  check "nested layout casts preserve one evaluation of the operand"
    (planned [] (cast tInt (cast tInt effect)) == Right (app "next" [CInt 1]))
  check "a cast result can be applied to another argument"
    (planned [] (ex tInt (Apply (cast fnType (global "f" fnType)) (int 7))) == Right (app "f" [CInt 7]))
  check "a local spelled like the layout primitive remains a call"
    (planned [localCast] (ex tInt (Apply (local localCast) (int 7))) ==
      Right (app (keyName (P.KBinder (binderId localCast))) [CInt 7]))
  let ref = PRef . P.KFact
      shadow = CLet "+" (app "+" [CVar "arg",CInt 1])
                 (CApp (CVar "+") (CApp (CVar "arg") (CVar "global")))
  check "ARC plan resolves the initializer outside the let and the body inside it"
    (P.ownershipExpression (S.singleton "arg") shadow ==
      PLet (P.KFact "+") (PApp "+" [ref "arg",PInt 1])
        (PCall (ref "+") [PCall (ref "arg") [PGlobal "global"]]))
  -- A same-named binder in a sibling cannot turn a nullary global into
  -- a local value. Its two reads must share one strict evaluation.
  let twice e = CMk 4 0 [e,e]
      globalAlias = CLet "v" (CVar "clock") (twice (CVar "v"))
      siblings = CMk 4 0 [globalAlias,CLam ["clock"] (CVar "clock")]
  check "sibling binders cannot duplicate global evaluation" (normIn S.empty siblings == siblings)
  let captured = CLet "v" (CVar "arg") (CLam ["arg"] (CVar "v"))
  check "alias substitution avoids capture under a lambda" (normIn (S.singleton "arg") captured == captured)
  let ownership = P.ownershipExpression (S.singleton "arg")
  check "normalizing an ownership plan preserves a captured outer parameter"
    (normalizePlan (ownership captured) == ownership captured)
  check "a lexical parameter is safe to duplicate"
    (normIn (S.singleton "clock") globalAlias == twice (CVar "clock"))
  -- fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
  let n = binder 0 "n" tInt
      fibBody = ex tInt (If (call tBool "<" [local n, int 2]) (local n)
        (call tInt "+" [call tInt "fib" [call tInt "-" [local n, int 1]], call tInt "fib" [call tInt "-" [local n, int 2]]]))
      fib = Function "fib" [n] fibBody
      fibErased = CIf (app "<" [CVar "n", CInt 2]) (CVar "n")
        (app "+" [app "fib" [app "-" [CVar "n", CInt 1]], app "fib" [app "-" [CVar "n", CInt 2]]])
  check "fib: typed and erased lowerings agree" (agrees fib fibErased)
  check "fib: a different erasure is told apart" (not (agrees fib (CIf (app "<" [CVar "n", CInt 3]) (CVar "n")
        (app "+" [app "fib" [app "-" [CVar "n", CInt 1]], app "fib" [app "-" [CVar "n", CInt 2]]]))))

  -- pick n = case n of 0 -> 1; m if m > 5 -> m; (fallback) 7, as a match tail
  let m = binder 1 "m" tInt
      pickBody = ex tInt (MatchTail CaseMatch [local n]
        [ Alternative [Pattern tInt "0" (IntegerPattern 0)] [] (int 1),
          Alternative [Pattern tInt "m" (Bind m)] [BoolGuard (call tBool ">" [local m, int 5])] (local m) ]
        (int 7))
      pick = Function "pick" [n] pickBody
      pickErased = CIf (app "==" [CVar "n", CInt 0]) (CInt 1)
        (CLet "m" (CVar "n") (CIf (app ">" [CVar "m", CInt 5]) (CVar "m") (CInt 7)))
  check "match tail: literal, guarded binder and fallback agree" (agrees pick pickErased)
  -- the plan carries the optimizer's let normalization: its Core is the
  -- normalized erasure (the scrutinee alias `m = n` substituted), and
  -- without the normalization it is the erasure as written
  let sameCore (ps, a) b = canonical (ps, a) == canonical (["n"], b)
  check "the normalized plan is the normalized erasure"
    (either (const False) (`sameCore` normIn (S.singleton "n") pickErased) (planCore Typed.allRewrites layout pick))
  check "the plain plan is the erasure as written"
    (either (const False) (`sameCore` pickErased) (planCore Typed.noRewrites layout pick))

  -- say a b = "<" + a + str b + ">" + "!": the plan carries the optimizer's
  -- string building (one call over the pieces, adjacent literals folded)
  let tStr = TC "String"
      sa = binder 30 "a" tStr
      sb = binder 31 "b" tInt
      lit = ex tStr . StringValue
      cat x y = call tStr "String.cat" [x, y]
      say = Function "say" [sa, sb] (cat (cat (cat (lit "<") (local sa)) (call tStr "str" [local sb])) (cat (lit ">") (lit "!")))
      sayErased = app "String.cat" [app "String.cat" [app "String.cat" [CStr "<", CVar "a"], app "str" [CVar "b"]], app "String.cat" [CStr ">", CStr "!"]]
      sayBuilt = app "$strcat4" [CStr "<", CVar "a", CVar "b", CStr ">!"]
      sameSay (ps, a) b = canonical (ps, a) == canonical (["a", "b"], b)
  check "the plan builds a string chain as the optimizer does"
    (either (const False) (`sameSay` sayBuilt) (planCore Typed.allRewrites layout say)
      && buildStringsIn (normIn (S.fromList ["a", "b"]) sayErased) == sayBuilt)
  check "the plain plan keeps the chain"
    (either (const False) (`sameSay` sayErased) (planCore Typed.noRewrites layout say))

  -- flag b = case b of True -> 1; False -> 0 (the last arm is covered: no test)
  let b = binder 2 "b" tBool
      flagBody = ex tInt (Match CaseMatch [local b]
        [ Alternative [Pattern tBool "True" (ConstructorPattern "True" [])] [] (int 1),
          Alternative [Pattern tBool "False" (ConstructorPattern "False" [])] [] (int 0) ])
      flag = Function "flag" [b] flagBody
      flagErased = CLet "s" (CVar "b") (CIf (CTagEq 1 1 (CVar "s")) (CInt 1) (CInt 0))
  check "Bool case with a covered last arm agrees" (agrees flag flagErased)

  let wrongArity = layout {Typed.layoutConstructor = \name ->
        if name=="False" then Just (1,0,1) else Typed.layoutConstructor layout name}
  check "a covered last constructor still needs the physical layout arity"
    (case Typed.functionPlan Typed.noRewrites wrongArity flag of
       Left why -> "arity" `isInfixOf` why
       Right _ -> False)

  -- outside the class: refused with a reason, never lowered differently
  check "a lambda is refused" (isLeft (snd (lowerings (Function "l" [n] (ex (TFn tInt tInt) (Lambda [binder 10 "y" tInt] (int 0)))) (CLam ["y"] (CInt 0)))))
  -- slice 3g: applying a local is erasure's curried application, which Lower dispatches
  let fb = binder 12 "f" (TFn tInt tInt)
      xb = binder 13 "x" tInt
      apply = Function "ap" [fb, xb] (ex tInt (Apply (local fb) (local xb)))
  check "applying a local agrees (slice 3g)" (agrees apply (CApp (CVar "f") (CVar "x")))
  -- slice 3e: a string literal, and a string pattern (an equality test)
  let s = Function "s" [n] (ex (TC "String") (StringValue "x"))
  check "a string literal agrees (slice 3e)" (agrees s (CStr "x"))
  let w = binder 9 "w" (TC "String")
      isOk = Function "isOk" [w] (ex tInt (Match CaseMatch [local w]
        [ Alternative [Pattern (TC "String") "\"ok\"" (StringPattern "ok")] [] (int 1),
          Alternative [Pattern (TC "String") "_" Wildcard] [] (int 0) ]))
      isOkErased = CLet "s" (CVar "w") (CIf (app "==" [CVar "s", CStr "ok"]) (CInt 1) (CInt 0))
  check "a string pattern agrees (slice 3e)" (agrees isOk isOkErased)
  -- slice 3f: a list literal is erased to its Cons chain, a builder to its body
  let listT = TAp (TC "List") tInt
      lx = binder 11 "x" tInt
      lit = Function "lit" [lx] (ex listT (ListValue [local lx, int 1]))
      litErased = app "Cons" [CVar "x", app "Cons" [CInt 1, CVar "Nil"]]
      built = Function "lit" [lx] (ex listT (ListBuilder (binderId lx) (binderId lx) (ex listT (ListValue [local lx, int 1]))))
      listProg = M.fromList [("lit", (["x"], litErased)), ("Cons", (["h", "t"], CMk 3 1 [CVar "h", CVar "t"])), ("Nil", ([], CMk 3 0 []))]
      erasedLit = Lower.lowerFn m2Policy listProg M.empty M.empty "lit" (["x"], litErased)
      typedOfList fn = Typed.lowerFn Typed.allRewrites m2Policy layout listProg M.empty M.empty fn
      sameFn x y = case (x, y) of (Right x', Right y') -> x' {I.fnSourceParams = []} == y' {I.fnSourceParams = []}; _ -> False
  check ("a list literal agrees (slice 3f): " ++ show (erasedLit, typedOfList lit)) (sameFn erasedLit (typedOfList lit))
  check "a list builder agrees with its body (slice 3f)" (sameFn erasedLit (typedOfList built))
  let poly = Function "w" [binder 3 "x" (TV 0)] (int 0)
  check "a polymorphic signature agrees (slice 3b)" (agrees poly (CInt 0))
  -- slice 3a: a monomorphic signature outside Int and Bool lowers the same
  let wide = Function "w" [binder 3 "x" (TC "String")] (int 0)
  check "a String parameter agrees" (agrees wide (CInt 0))
  -- a call region (placement's typed result): the erased token binding
  let callerBody = ex tInt (CallRegion (call tInt "g" [local n]))
      caller = Function "caller" [n] callerBody
      callerErased = CLet "tok" (app "$callPend" [CInt 0]) (app "$callLeave" [CVar "tok", app "g" [CVar "n"]])
      regionProg = M.fromList [("caller", (["n"], callerErased)), ("g", (["n"], CVar "n"))]
      -- the hooks are HAL primitives in a compile (tgtHal), as here
      hal = foreignEntries rv64 {tgtHal = M.fromList [("$callPend", 1), ("$callLeave", 2)]}
      erasedCaller = Lower.lowerFn m2Policy regionProg M.empty hal "caller" (["n"], callerErased)
      typedCaller = Typed.lowerFn Typed.allRewrites m2Policy layout regionProg M.empty hal caller
  check ("a call region agrees: " ++ show (erasedCaller, typedCaller))
    (case (erasedCaller, typedCaller) of (Right a, Right b) -> a {I.fnSourceParams = []} == b {I.fnSourceParams = []}; _ -> False)

  -- slice 3c: a primitive is lowered by Codegen.Expression's own dispatch; a
  -- literal let is substituted at its use, as the optimizer does before the
  -- erased lowering. band x (k + 1), k = 1: Lower untags x before it
  -- evaluates the second argument
  let x = binder 4 "x" tInt
      k = binder 5 "k" tInt
      bitHal = foreignEntries rv64 {tgtHal = M.fromList [("band", 2)]}
      maskBody = ex tInt (Let k (int 1) (call tInt "band" [local x, call tInt "+" [local k, int 1]]))
      mask = Function "mask" [x] maskBody
      maskErased = app "band" [CVar "x", app "+" [CInt 1, CInt 1]]
      maskProg = M.singleton "mask" (["x"], maskErased)
      erasedMask = Lower.lowerFn m2Policy maskProg M.empty bitHal "mask" (["x"], maskErased)
      typedMask = Typed.lowerFn Typed.allRewrites m2Policy layout maskProg M.empty bitHal mask
  check ("a delegated primitive with a substituted literal agrees: " ++ show (erasedMask, typedMask))
    (case (erasedMask, typedMask) of (Right a, Right b) -> a {I.fnSourceParams = []} == b {I.fnSourceParams = []}; _ -> False)
  -- A pattern comparison nested inside a computed call or constructor keeps
  -- its checked meaning even if the program defines a function named ==.
  let compared = P.PEqInt (P.PInt 2) 2
      packet = P.KFact "words"
      pairPlan = P.PLet packet (P.PApp "$product.pack2" [compared,P.PInt 8])
        (P.PMk 10 0 [P.PProj 0 (P.PRef packet),compared,P.PCall (P.PGlobal "id") [compared],
                      P.PStrEq (P.PStr "unit") "unit"])
      globals = M.fromList [("==",(["x","y"],CInt 0)),("id",(["x"],CVar "x"))]
      preparedPair = Typed.prepareCallback m2Policy globals M.empty "comparisonPair" ([],pairPlan)
  check "checked pattern comparisons survive product and call operands" $
    case Typed.lowerPrepared preparedPair M.empty of
      Right fn -> let ops = [op | block <- I.fnBlocks fn, I.Instr _ op <- I.bInstrs block]
                  in length [() | I.OCmp I.Eq _ _ <- ops] == 3 &&
                     length [() | I.OEqVal True _ _ <- ops] == 1
      Left _ -> False
  -- a target without the optimizer's normalization (RV32, fuel-free, ARC)
  -- keeps the literal let in the erased Core: the plan keeps it too
  let keptErased = CLet "k" (CInt 1) (app "band" [CVar "x", app "+" [CVar "k", CInt 1]])
      keptProg = M.singleton "mask" (["x"], keptErased)
      erasedKept = Lower.lowerFn m2Policy keptProg M.empty bitHal "mask" (["x"], keptErased)
      typedKept = Typed.lowerFn Typed.noRewrites m2Policy layout keptProg M.empty bitHal mask
  check ("without normalization the literal let is kept: " ++ show (erasedKept, typedKept))
    (case (erasedKept, typedKept) of (Right a, Right b) -> a {I.fnSourceParams = []} == b {I.fnSourceParams = []}; _ -> False)
  -- With exact-Int OBitVal, `let k = 1 in band x (k + 1)` and `band x (1 + 1)`
  -- lower to the same tagged add + OBitVal (no early untag of x). They used
  -- to differ only because Lower untagged x before the second argument.
  check "the kept literal let and the substituted 1+1 lower to the same OBitVal"
    (case (erasedKept, erasedMask) of
        (Right a, Right b) -> a {I.fnSourceParams = []} == b {I.fnSourceParams = []}
          && any (\i -> case i of I.Instr _ (I.OBitVal I.BAnd _ _) -> True; _ -> False) (I.bInstrs (head (I.fnBlocks a)))
        _ -> False)

  -- slice 3d-i: a constructor pattern with fields, and a constructor value
  -- swap p = case p of Pair a b -> Pair b a  (Pair: tid 9, variant 0, arity 2)
  let pairT = TC "Pair"
      pv = binder 6 "p" pairT
      a = binder 7 "a" tInt
      b2 = binder 8 "b" tInt
      pairLayout = Typed.Layout (`M.lookup` M.fromList [("Pair", (9, 0, 2)), ("True", (1, 1, 0)), ("False", (1, 0, 0))]) ["Pair", "True", "False"] M.empty (const [])
      swapBody = ex pairT (Match CaseMatch [local pv]
        [Alternative [Pattern pairT "Pair a b" (ConstructorPattern "Pair" [Pattern tInt "a" (Bind a), Pattern tInt "b" (Bind b2)])] []
          (ex pairT (Construct "Pair" [local b2, local a]))])
      swap = Function "swap" [pv] swapBody
      -- erasure: scrutinee let, tag test, fields bound innermost-last
      swapErased = CLet "s" (CVar "p") (CIf (CTagEq 9 0 (CVar "s"))
        (CLet "a" (CProj 0 (CVar "s")) (CLet "b" (CProj 1 (CVar "s")) (CMk 9 0 [CVar "b", CVar "a"])))
        (CErr "case: no matching pattern; arms were [Pair a b]"))
      swapProg = M.singleton "swap" (["p"], swapErased)
      erasedSwap = Lower.lowerFn m2Policy swapProg M.empty M.empty "swap" (["p"], swapErased)
      typedSwap = Typed.lowerFn Typed.allRewrites m2Policy pairLayout swapProg M.empty M.empty swap
  check ("a constructor match and value agree: " ++ show (erasedSwap, typedSwap))
    (case (erasedSwap, typedSwap) of (Right x', Right y') -> x' {I.fnSourceParams = []} == y' {I.fnSourceParams = []}; _ -> False)

  -- Vector constructors carry their checked layout descriptor. Pair-free
  -- reads retain the access and snapshot the original handle before binds.
  let vecTy = TAp (TC "VectorLin") tInt
      handle = binder 40 "handle" vecTy
      nextHandle = binder 41 "nextHandle" vecTy
      element = binder 42 "element" tInt
      pairTy = TTupT [tInt, vecTy]
      pairPat = Pattern pairTy "(element,nextHandle)" (TuplePattern
        [Pattern tInt "element" (Bind element), Pattern vecTy "nextHandle" (Bind nextHandle)])
      readBody = ex tInt (LetPattern pairPat
        (ex pairTy (VectorReadPair Read.Get [int 0] (local handle))) (local element))
      readFn = Function "readVector" [handle] readBody
      -- a read of a Vector Int carries its element in its name (Core.VectorRead)
      readCore = CLet "saved" (CVar "handle") (CLet "read" (app "$vec.get.int" [CInt 0,CVar "saved"])
        (CLet "element" (CVar "read") (CLet "nextHandle" (CVar "saved") (CVar "element"))))
  let readProg = M.singleton "readVector" (["handle"], readCore)
      hal = M.insert "$vec.get.int" (Lower.Prim 2 (Just "fpr_g_vec_get") Nothing) (foreignEntries rv64)
      readErased = Lower.lowerFn m2Policy readProg M.empty hal "readVector" (["handle"],normIn (S.singleton "handle") readCore)
      readTyped = Typed.lowerFn Typed.allRewrites m2Policy layout readProg M.empty hal readFn
  check ("pair-free vector access agrees and preserves the read: " ++ show (readErased,readTyped))
    (case (readErased,readTyped) of (Right a,Right b) -> a == b; _ -> False)
  check "a pair-free read cannot escape its binding"
    (isLeft (planCore Typed.allRewrites layout (Function "badVector" [handle]
      (ex pairTy (VectorReadPair Read.Get [int 0] (local handle))))))
  check "vector read with the wrong index arity refuses"
    (isLeft (planCore Typed.allRewrites layout (readFn {functionBody=ex tInt (LetPattern pairPat
      (ex pairTy (VectorReadPair Read.Get [] (local handle))) (local element))})))
  let builder = Function "vectorBuilder" [] (ex (TFn tInt vecTy)
        (VectorBuild BuildEmpty (ex (TLayout tInt) (LayoutLiteral ""))))
  check "vector layout and builder plan agree" (case planCore Typed.allRewrites layout builder of
    Right ([], body) -> body == app (builderRuntimeName BuildEmpty) [CStr ""]
    _ -> False)

  -- emission emits a function from the typed lowering it is handed, and
  -- from nothing else: with lowerings handed over, a function that has none
  -- is a compiler error; with none handed over (`Nothing`), the program is
  -- Core to lower as it is.
  let mode = NativeMode "typed-probe" (Just (DirectRV W64 HartTp)) False noTune False True False False
      target = rv64 {tgtNative = mode}
      prog = M.singleton "pick" (["n"], pickErased)
      typedOf = Typed.prepareFn (tgtPolicy target) layout prog M.empty
      emitWith typed = emitNativeUnit [] (maybe OwnershipProgram (flip CheckedFunctions S.empty) typed) emptyProductParameters M.empty target False True []
        M.empty (publicSymbols S.empty) S.empty prog
      good = emitWith (Just (M.singleton "pick" (typedOf pick)))
      plain = emitWith Nothing
      other = emitWith (Just (M.singleton "pick" (typedOf (pick {functionBody = int 8}))))
  check "emission takes the typed function" (tuTyped (emTypedUse good) == ["pick"] && null (tuCore (emTypedUse good)))
  check "the typed function emits the same code as the Core's lowering" (emNative good == emNative plain)
  check "Core handed over without lowerings is lowered as it is" (tuCore (emTypedUse plain) == ["pick"] && null (tuTyped (emTypedUse plain)))
  check "the typed function is what is emitted, not the Core's lowering" (tuTyped (emTypedUse other) == ["pick"] && emNative other /= emNative plain)
  missing <- try (evaluate (length (emNative (emitWith (Just M.empty)))))
  check "a function without a typed lowering is a compiler error"
    (case missing of Left (ErrorCall why) -> "no typed lowering stands for: pick" `isInfixOf` why; Right _ -> False)

  refused <- try (evaluate (length (emNative (emitWith (Just (M.singleton "pick" (\_ -> Left "probe refusal")))))))
  check "a failed builder reports its function and reason"
    (case refused of Left (ErrorCall why) -> "pick: probe refusal" `isInfixOf` why; Right _ -> False)

  -- typed region bodies: LoopEntry, LoopInner, LoopCycle, ReceiveEntry, ReceiveThunk
  let cMark = R.Control (BinderId (Namespace "test") 50) "$mark" R.Mark
      cSeq = R.Control (BinderId (Namespace "test") 51) "$seq" R.Sequence
      cState = R.Control (BinderId (Namespace "test") 52) "$state" (R.State [Forall [] [] tInt])
      cTick = R.Control (BinderId (Namespace "test") 53) "$tick" R.Tick
      rHal = foreignEntries rv64 {tgtHal = M.fromList
        [("$regionSeq", 1), ("$regionOpen", 1), ("$regionMark", 1), ("$regionRoom", 1),
         ("$regionCycle", 2), ("$loopLeave", 2), ("$receiveLoop", 2)]}
      loopEntryErased = CLet "$seq" (app "$regionSeq" [CInt 0])
        (CLet "$mark" (app "$regionMark" [CInt 0])
          (app "$loopLeave" [CVar "$seq", app "$loop.in" [CVar "n", CVar "$mark", CVar "$seq"]]))
      loopInnerErased = CIf (app "$regionRoom" [CVar "$mark"])
        (CIf (app "==" [CVar "n", CInt 0]) (CInt 0)
          (app "$loop.in" [app "-" [CVar "n", CInt 1], CVar "$mark", CVar "$seq"]))
        (app "$loop.cycle" [CVar "n", CVar "$mark", CVar "$seq"])
      loopCycleErased = CLet "$packed" (app "$regionCycle" [CVar "$seq", CVar "n"])
        (CLet "$mark2" (app "$regionMark" [CInt 0])
          (app "$loop.in" [CVar "$packed", CVar "$mark2", CVar "$seq"]))
      recvEntryErased = app "$receiveLoop" [app "$recv.thunk" [CVar "n"], CInt 1]
      recvThunkErased = CLet "n" (CVar "$state") (CMk 4 0 [CMk 1 0 [], CVar "n"])
      rProg = M.fromList
        [ ("loop", (["n"], loopEntryErased))
        , ("$loop.in", (["n", "$mark", "$seq"], loopInnerErased))
        , ("$loop.cycle", (["n", "$mark", "$seq"], loopCycleErased))
        , ("recv", (["n"], recvEntryErased))
        , ("$recv.thunk", (["$state", "$tick"], recvThunkErased)) ]
      dummySrc name = Function name [n] (local n)
      route = R.Route "loop" "$loop.in" False [0] [n]
      stepCall = either error id (R.makeCall (M.singleton (binderId n) n) route (call tInt "loop" [call tInt "-" [local n, int 1]]))
      loopEntryRf = R.Function "loop" "loop" "loop" (dummySrc "loop") [R.ValueParameter n] (R.ValueResult tInt)
        (R.LoopEntry False "$loop.in" [n] cMark cSeq) M.empty []
      loopInnerRf = R.Function "$loop.in" "loop" "loop" (dummySrc "loop") [R.ValueParameter n, R.ControlParameter cMark, R.ControlParameter cSeq] (R.ValueResult tInt)
        (R.LoopInner (Just (R.AllocationBoundary "$loop.cycle")) [n] cMark cSeq
          (R.Branch (call tBool "==" [local n, int 0]) (R.Value (int 0)) (R.Tail stepCall))) M.empty []
      loopCycleRf = R.Function "$loop.cycle" "loop" "loop" (dummySrc "loop") [R.ValueParameter n, R.ControlParameter cMark, R.ControlParameter cSeq] (R.ValueResult tInt)
        (R.LoopCycle "$loop.in" [n] [0] cMark cSeq) M.empty []
      recvEntryRf = R.Function "recv" "recv" "recv" (dummySrc "recv") [R.ValueParameter n] (R.ValueResult tInt)
        (R.ReceiveEntry "$recv.thunk" [n] [0]) M.empty []
      recvThunkRf = R.Function "$recv.thunk" "recv" "recv" (dummySrc "recv") [R.ControlParameter cState, R.ControlParameter cTick] (R.ReceiveStep tInt)
        (R.ReceiveThunk cState cTick [R.LiveSlot n 0] (R.Value (local n))) M.empty []
      regionAgrees name rf =
        let e = Lower.lowerFn m2Policy rProg M.empty rHal name (rProg M.! name)
            t = Typed.lowerRegionFn Typed.allRewrites m2Policy layout rProg M.empty rHal rf
         in sameFn e t
  check "LoopEntry region lowering agrees" (regionAgrees "loop" loopEntryRf)
  check "LoopInner region lowering agrees" (regionAgrees "$loop.in" loopInnerRf)
  check "LoopCycle region lowering agrees" (regionAgrees "$loop.cycle" loopCycleRf)
  check "ReceiveEntry region lowering agrees" (regionAgrees "recv" recvEntryRf)
  check "ReceiveThunk region lowering agrees" (regionAgrees "$recv.thunk" recvThunkRf)
  -- variant returns (Core.Typed.VariantReturns): a twin answers its
  -- discriminant and fields as words, and a site reads them
  let optT = TAp (TC "Opt") tInt
      vLayout = Typed.Layout (`M.lookup` M.fromList [("True", (1, 1, 0)), ("False", (1, 0, 0)), ("None", (900, 0, 0)), ("Some", (900, 1, 1))])
        ["True", "False", "None", "Some"] M.empty (const [])
      key i = "%typed.binder.test." ++ show (i :: Int)
      vFlag = binder 40 "flag" tBool
      vA = binder 41 "a" tInt
      vT = binder 42 "t" optT
      vV = binder 43 "v" tInt
      twinName = "$worker.ret2.$variant.pick"
      twinFn = Function twinName [vA, vFlag]
        (ex optT (If (local vFlag) (ex optT (Construct "Some" [local vA])) (global "None" optT)))
      siteOf body = Function "look" [vA] (ex tInt (Let vT (ex optT (CodeCall (CodeId twinName) [] [local vA, ex tBool (BoolValue True)])) body))
      someArm = Alternative [Pattern optT "Some" (ConstructorPattern "Some" [Pattern tInt "v" (Bind vV)])] [] (local vV)
      noneArm = Alternative [Pattern optT "None" (ConstructorPattern "None" [])] [] (int 0)
      lookFn = siteOf (ex tInt (Match CaseMatch [local vT] [someArm, noneArm]))
      escapeFn = siteOf (call tInt "observe" [local vT])
      unreadFn = siteOf (int 3)
  check "variant twin: each constructor is the discriminant, its fields and zero padding"
    (planCore Typed.noRewrites vLayout twinFn == Right ([key 41, key 40],
      CIf (CVar (key 40)) (app "$product.pack2" [CMk 1 1 [], CVar (key 41)]) (app "$product.pack2" [CMk 1 0 [], CInt 0])))
  check "variant site: a test reads the discriminant and a field the word after it"
    (planCore Typed.noRewrites vLayout lookFn == Right ([key 41],
      CLet (key 42) (app twinName [CVar (key 41), CMk 1 1 []])
        (CIf (CTagEq 1 1 (CProj 0 (CVar (key 42)))) (CLet (key 43) (CProj 1 (CVar (key 42))) (CVar (key 43))) (CInt 0))))
  check "variant site: a value read whole is refused" (isLeft (planCore Typed.noRewrites vLayout escapeFn))
  check "variant site: a local not read keeps its words unread" (isRight (planCore Typed.noRewrites vLayout unreadFn))

  -- Kernel operands retain their checked identity, including when two
  -- different operations have the same erased representation.
  let ordinary = P.PApp "==" [P.PInt 2,P.PInt 2]
      patternTest = P.PEqInt (P.PInt 2) 2
      input = P.PGlobal "xs"
      captures = P.PCall (P.PGlobal "pick") [ordinary,patternTest]
      select _ site = pure $ case Site.siteSpine site of
        (Site.Named "Vector.Lin.map",[f,v]) | (Site.Named "pick",cs) <- Site.siteSpine f ->
          Just (pure "pick",cs ++ [v])
        _ -> Nothing
      selected = runIdentity (Site.walkSites select S.empty (P.PApp "Vector.Lin.map" [captures,input]))
  check "kernel operands distinguish a source equality call from a pattern test"
    (toCore ordinary == toCore patternTest &&
     selected == P.PApp "$vkernel:pick" [ordinary,patternTest,input])
  check "an overapplied map rewrites its saturated prefix and retains the final argument"
    (runIdentity (Site.walkSites select S.empty (P.PApp "Vector.Lin.map" [captures,input,P.PInt 7])) ==
      P.PApp "$vkernel:pick" [ordinary,patternTest,input,P.PInt 7])
  let tVec = TAp (TC "VectorLin") tInt
      vv = binder 50 "v" tVec
      vecKey = "%typed.binder.test.50"
      mapOf f x = call tVec "Vector.Lin.map" [global f (TFn tInt tInt), x]
      scale = Function "scale" [vv] (mapOf "double" (mapOf "inc" (local vv)))
      sites _ e = case Site.siteSpine e of
        (Site.Named "Vector.Lin.map",[callback,a]) | (Site.Named f,[]) <- Site.siteSpine callback, f `elem` ["double", "inc"] -> Just ("k." ++ f, [a])
        _ -> Nothing
      kernelHal = M.fromList [("$vkernel:k." ++ f, Lower.Prim 1 (Just ("k." ++ f)) Nothing) | f <- ["double", "inc"]]
      erased = app "$vkernel:k.double" [app "$vkernel:k.inc" [CVar "v"]]
      kernelProg = M.singleton "scale" (["v"],erased)
      withSites choose = do
        prepared <- Typed.prepareFn m2Policy layout kernelProg M.empty scale Typed.allRewrites
        let visit bound e = Identity (fmap (\(name,args) -> (pure name,args)) (choose bound e))
        Typed.lowerPrepared (runIdentity (Typed.visitKernels visit prepared)) kernelHal
      reference = Lower.lowerFn m2Policy kernelProg M.empty kernelHal "scale" (["v"], erased)
      agrees (Right a) (Right b) = show a == show b
      agrees _ _ = False
  check "kernel sites: both nested calls agree with independent lowering" (agrees (withSites sites) reference)
  check "kernel selection sees a function parameter used as a capture"
    (agrees (withSites (\bound e -> if S.member vecKey bound then sites bound e else Nothing)) reference)
  check "kernel sites: without them the plan keeps the vector operations"
    (fmap snd (planCore Typed.allRewrites layout scale) == Right (app "Vector.Lin.map" [CVar "double", app "Vector.Lin.map" [CVar "inc", CVar vecKey]]))
  -- Imported scalar admission and emission share the prepared owner.
  let caller = scale {functionBody = mapOf "inc" (local vv)}
      callers = M.singleton "scale" (["v"], app "Vector.Lin.map" [CVar "inc", CVar "v"])
      template = M.singleton "inc" (["x"], CMk 70 0 [CProj 0 (CVar "x")])
      kinds = withCheckedKinds [("inc", ["x"], ([Just KI], Just KI))] emptyProductParameters
      fromTyped = Typed.prepareFn (tgtPolicy target) layout (M.union callers template) M.empty
      emitBorrowed callbacks = emitNativeUnit []
        (CheckedFunctions (M.insert "scale" (fromTyped caller) callbacks) S.empty) kinds template
        target False True [] M.empty (publicSymbols S.empty) S.empty callers
      borrowed k = emitBorrowed (M.singleton "inc" (fromTyped (Function "inc" [binder 51 "x" tInt] (int k))))
  absent <- try (evaluate (length (emRefusals (emitBorrowed M.empty))))
  check "borrowed kernel callback requires a typed owner"
    (case absent of Left (ErrorCall why) -> "missing typed kernel callback: inc" `isInfixOf` why; Right _ -> False)
  check "changing the imported typed body changes native kernel emission"
    (null (emRefusals (borrowed 7)) && emNative (borrowed 7) /= emNative (borrowed 9))
  let simdTarget=target {tgtSimd=True,tgtNative=mode {nmBackend=Just (DirectA64 ELF HartX28)}}
      x=binder 51 "x" tInt
      simdOwner body=emitNativeUnit []
        (CheckedFunctions (M.fromList [("scale",fromTyped caller),("inc",fromTyped (Function "inc" [x] body))]) S.empty)
        kinds template simdTarget False True [] M.empty (publicSymbols S.empty) S.empty callers
      increment=simdOwner (call tInt "+" [local x,int 1])
      constantOwner=simdOwner (int 7)
      pairLoad=any (isInfixOf "ldr q") . emNative
  check "SIMD pairs use the imported checked callback even when its template differs"
    (null (emRefusals increment) && null (emRefusals constantOwner) && pairLoad increment && not (pairLoad constantOwner))
  let noSourceSite = M.singleton "scale" (["v"],CVar "v")
      typedOnly = emitNativeUnit []
        (CheckedFunctions (M.fromList [("scale",fromTyped caller),("inc",fromTyped (Function "inc" [binder 51 "x" tInt] (int 7)))]) S.empty)
        kinds template target False True [] M.empty (publicSymbols S.empty) S.empty noSourceSite
  check "a checked-only vector site emits the same kernel and caller"
    (null (emRefusals typedOnly) && emNative typedOnly == emNative (borrowed 7))
  putStrLn "LowerTyped: fib, guarded match tail, covered Bool case, and typed region bodies agree with erased lowering; refusals hold; emission takes agreeing typed functions and reports a differing one; kernel sites"
