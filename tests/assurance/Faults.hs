-- Intent: programs with one thing wrong, which both hosts must refuse for that
-- reason. A fault is a form and the same form with its mistake, so the program
-- refused differs in nothing else from one that must be accepted and answer
-- rightly. The words the refusal has to hold are written here by hand.
--
-- A stage of checking that finds something wrong ends the compile, so a program
-- holds the mistakes of one stage, among sound definitions that must not be
-- blamed.
module Faults (Fault (..), Stage (..), Wrong (..), faults, faultFrom, faultFor, broken, stillWrong, told, blamed, after) where

import Data.Char (isDigit, isHexDigit)
import Data.List (isInfixOf, isPrefixOf, nubBy, stripPrefix)
import Data.Maybe (listToMaybe, mapMaybe)
import Batch
import Terms

-- in the order the compiler checks them
data Stage = Effects | Types | Needs | Arms | Safety | Owners deriving (Eq, Ord, Show, Enum, Bounded)

data Fault = Fault { right :: Row, stage :: Stage, mistake :: String, reason :: String }

-- one of a kind, planted somewhere in a term
data Wrong = Wrong { fault :: Fault, sound :: Case }

faults :: [Fault]
faults =
  [ types "argument" (+ 1) "H.scaled 1 $0" "H.scaled \"x\" $0" "I expected `Int` for argument 1 of `scaled`, but it has type `String`"
  , types "argument-list" (+ 1) "H.scaled $0 1" "H.scaled [$0] 1" "I expected `Int` for argument 1 of `scaled`, but it has type `List"
  , types "argument-option" ((+ 1) . (* 2)) "H.scaled $0 2" "H.scaled (Some $0) 2" "I expected `Int` for argument 1 of `scaled`, but it has type `Option"
  , types "argument-missing" ((+ 2) . (* 2)) "H.scaled 1 (H.scaled $0 2)" "H.scaled 1 (H.scaled $0)" "I expected `Int` for argument 2 of `scaled`, but it has type `Int -> Int`"
  , types "element" (const 2) "List.len [H.scaled 1 $0, 1]" "List.len [H.scaled 1 $0, \"x\"]" "Type mismatch in list element. The types Int and String do not match"
  , types "field-type" (+ 2) "H.named {count = $0, name = \"ab\"}" "H.named {count = $0, name = 2}" "I expected `{count : Int, name : String}` for argument 1 of `named`, but it has type `{count : Int, name : Int}`"
  , types "field-absent" (+ 1) "H.named {count = $0, name = \"a\"}" "H.named {count = $0}" "The record here has no field `name`: its only field is `count`."
  , types "constructor-argument" abs "H.area (H.Bar $0)" "H.area (H.Bar (Some $0))" "I expected `Int` for argument 1 of `Bar`, but it has type `Option"
  , types "arm-type" (\n -> if n < 1 then 0 else 1) "if $0 < 1 then 0 else 1" "if $0 < 1 then 0 else \"x\"" "Type mismatch in case arm. The types String and Int do not match"
  , types "condition" (\n -> if n > 1 then 1 else 0) "if H.scaled 1 $0 > 2 then 1 else 0" "if H.scaled 1 $0 then 1 else 0" "Type mismatch in case scrutinee. The types Bool and Int do not match"
  , types "unknown-name" (+ 3) "$0 + 3" "$0 + missingValue" "I can't find 'missingValue' in scope"
  , types "unknown-member" (+ 1) "H.scaled 1 $0" "H.missingMember 1 $0" "missingMember' in scope"
  , types "unknown-field" id "(({count = $0, name = \"\"})).count" "(({count = $0, name = \"\"})).missingField" "The record here has no field `missingField`: its fields are `count` and `name`."
  , types "unknown-constructor" id "case Some $0 of Some v -> v | _ -> 0" "case Some $0 of Missing v -> v | _ -> 0" "I can't find a constructor `Missing` for this pattern."
  , onNative (types "widths-mixed" (wrap 32 . (+ 1)) "I32.toInt (I32.truncN $0 + I32.truncN 1)" "I32.toInt (I32.truncN $0 + I64.truncN 1)" "Type mismatch in (+). The types I64 and I32 do not match")
  , needs "need-zero" (+ 200) "$0 + H.share 5" "$0 + H.share 0" "`share` requires `n > 0`, which is false here: this call passes `0` for `n`."
  , needs "need-sign" (+ 500) "$0 + H.share (5 - 3)" "$0 + H.share (0 - 3)" "`share` requires `n > 0`, which is false here: this call passes `0 - 3` for `n`."
  , needs "zero-divisor" (`div` 4) "$0 / 4" "$0 / 0" "`(/)` requires `divisor != 0`, which is false here."
  , needs "zero-divisor-named" (`mod` 3) "z$u = 3; $0 % z$u" "z$u = 0; $0 % z$u" "`(%)` requires `divisor != 0`, which is false here."
  , needs "index-past-end" (+ 2) "$0 + ([1, 2] ! 1)" "$0 + ([1, 2] ! 7)" "`(!)` requires `i >= 0 and i < 2`, which is false here: this call passes `7` for `i`."
  , onNative (needs "wide-shift" (wrap 32 . (* 2 ^ (31 :: Int))) "I32.toInt (I32.shl (I32.truncN $0) 31)" "I32.toInt (I32.shl (I32.truncN $0) 32)" "`I32.shl` requires `k >= 0 and k < 32`, which is false here: this call passes `32` for `k`.")
  , onNative (needs "negative-shift" ((`div` 8) . wrap 64) "I64.toInt (I64.shr (I64.truncN $0) 3)" "I64.toInt (I64.shr (I64.truncN $0) (0 - 1))" "`I64.shr` requires `k >= 0 and k < 64`, which is false here: this call passes `0 - 1` for `k`.")
  , arms "arm-option" id "case Some $0 of Some v -> v | None -> 0" "case Some $0 of Some v -> v" "not exhaustive -- no arm matches None"
  , arms "arm-list" id "case [$0] of v :: _ -> v | [] -> 0" "case [$0] of v :: _ -> v" "not exhaustive -- no arm matches Nil"
  , arms "arm-sum" id "case H.Bar $0 of H.Bar v -> v | H.Dot -> 0 | H.Box v _ -> v | H.Tag _ _ -> 1" "case H.Bar $0 of H.Bar v -> v | H.Dot -> 0 | H.Box v _ -> v" "not exhaustive -- no arm matches Tag"
  , arms "arm-guard" (max 0) "case Some $0 of Some v when v > 0 -> v | _ -> 0" "case Some $0 of Some v when v > 0 -> v | None -> 0" "no arm matches Some; an arm with `when` does not count"
  , safety "endless" (+ 1) "go$u = (fn n -> n + 1); go$u $0" "go$u = (fn n -> go$u n); go$u $0" "is unsafe (its local function `go"
  , safety "unsafe-call" (+ 5) "$0 + H.scaled 1 4" "$0 + H.climb 4" "is unsafe (calls an unsafe-marked function)"
  , owners "owner-lost" id "t$u = H.mark $0; H.unmark t$u" "t$u = H.mark $0; 1" "used 0 time(s), expected exactly 1"
  , owners "owner-copied" (+ 1) "t$u = H.mark $0; H.unmark t$u + 1" "t$u = H.mark $0; H.unmark t$u + H.unmark t$u" "used 2 time(s), expected exactly 1"
  , owners "owner-one-arm" id "t$u = H.mark $0; if H.same 1 > 0 then H.unmark t$u else H.unmark t$u + 1" "t$u = H.mark $0; if H.same 1 > 0 then H.unmark t$u else 0" "branches disagree on use of linear variable(s)"
  , effects' "unhandled" (+ 1) "handle Ask.ask n -> n + 1 in { perform Ask.ask $0 }" "perform Ask.ask $0" "missing effect 'Ask'"
  , effects' "exit-outside" id "handle Quit.quit n -> exit n in { 1 + perform Quit.quit $0 }" "exit $0" "'exit' can only be used inside a 'handle' clause"
  ]
  where
    (effects', types, needs) = (make Effects, make Types, make Needs)
    (arms, safety, owners) = (make Arms, make Safety, make Owners)
    onNative f = f { right = (right f) { runs = NativeOnly } }
    make at n f good bad = Fault (Row n "fault" TInt [A TInt] good [] meant False Everywhere) at bad
      where meant got = case got of { [V (N x)] -> pure (N (f x)); _ -> error n }

-- the numbers of these cases begin here
faultFrom :: Int
faultFrom = 20000000

-- Kinds rotate with the number. A mistake may stand anywhere, inside a function
-- as well, except that a requirement must be false where the program is sure to
-- come, and an effect must be outside every handler of its own.
faultFor :: Int -> Wrong
faultFor n = go 0
  where
    f = faults !! ((n - faultFrom) `mod` length faults)
    nat = runs (right f) == NativeOnly
    hosts = if nat then shared ++ native1 else shared
    go tries
      | tries > 200 = error ("no place for " ++ name (right f))
      | otherwise = case fst (runGen planted (seed n tries)) of
          Just e | answered e -> Wrong f (Case n (even (n `div` 2)) e)
          _ -> go (tries + 1 :: Int)
    planted = do
      host <- oneOf hosts >>= rooted nat
      case [(at, back) | (at, sure, e, back) <- spots (top nat) host, typeOf e == TInt, fits f at sure] of
        [] -> pure Nothing
        places -> do
          (at, back) <- oneOf places
          Just . back <$> form hosts at (right f) [] 3

fits :: Fault -> Place -> Bool -> Bool
fits f at sure = case stage f of
  Needs -> sure
  Effects -> sure && null (effects at)
  _ -> True

-- the case with its mistake made
broken :: Wrong -> Case
broken w = (sound w) { body = reform (\_ r -> if name r == name (right f) then r { text = mistake f } else r) (body (sound w)) }
  where f = fault w

-- a smaller sound case still has the place for the mistake, where it counts
stillWrong :: Wrong -> Bool
stillWrong w = or [name r == name (right (fault w)) && fits (fault w) at sure | (at, sure, App r _ _ _, _) <- spots (top True) (body (sound w))]

-- a refusal's messages, each with the case it blames: the owner of the line it
-- names, or the case that brings an effect to `main`
blamed :: [(Maybe Int, String)] -> [String] -> [(Maybe Int, String)]
blamed src = map (\m -> (owner m, m))
  where
    owner m = case mapMaybe (`after` m) ["(required by 'c"] of
      rest : _ | digits@(_ : _) <- takeWhile isDigit rest -> Just (read digits)
      _ -> listToMaybe (mapMaybe (`after` m) [".fpr:"]) >>= at . takeWhile isDigit
    at digits = case digits of { [] -> Nothing; _ -> case drop (read digits - 1) src of { (c, _) : _ -> c; [] -> Nothing } }

after :: String -> String -> Maybe String
after w s = listToMaybe (mapMaybe (stripPrefix w) (suffixes s))
  where suffixes t = t : case t of { [] -> []; _ : u -> suffixes u }

-- what is wrong with a refusal, case by case: a mistake not told with its
-- reason, a sound definition blamed, or a name shown with its module's hash
told :: [Wrong] -> [(Maybe Int, String)] -> [String] -> [(Maybe Int, String)]
told wrongs src messages = silent ++ slandered ++ [(c, "shows a module's hash: " ++ m) | (c, m) <- blames, hashed m]
  where
    -- Sol says a module's names as the program does, native without the module
    blames = [(c, unqualified m) | (c, m) <- blamed src messages]
    -- (after a space, or after the backtick that opens a quoted name)
    unqualified m = case m of { q : 'H' : '.' : rest | q `elem` " `" -> q : unqualified rest; c : rest -> c : unqualified rest; [] -> [] }
    hashed m = case break (== '@') m of
      (_, _ : rest) -> length (takeWhile isHexDigit rest) >= 32 || hashed rest
      _ -> False
    silent = [ (Just n, name (right (fault w)) ++ " is not told by \"" ++ reason (fault w) ++ "\", only by " ++ show mine)
             | w <- wrongs, let n = ident (sound w), let mine = [m | (Just k, m) <- blames, k == n], not (any (reason (fault w) `isInfixOf`) mine) ]
    slandered = nubBy (\p q -> fst p == fst q) [ (c, "is sound but blamed: " ++ m) | (c, m) <- blames, maybe True (`notElem` map (ident . sound) wrongs) c, not ("===" `isPrefixOf` m) ]
