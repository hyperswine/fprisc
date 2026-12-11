-- Intent: Stateful basic-block builder (`L`) for lowering a function into IR
-- (`buildFunction`). Separates a terminated expression (`ExceptT ()`, which
-- keeps already-closed blocks and prior effects) from a lowering refusal
-- (`Either Reason`, which discards the whole function), and partitions cold
-- blocks (`chill`) after hot blocks at function close.
module Codegen.Builder
  ( Reason, L, buildFunction, refuse, ended, fresh, freshB, newBlock, newBlock1,
    open, suspend, resume, emit, emitDo, close, chill ) where

import Codegen.IR
import Codegen.Policy (Policy)
import Codegen.Placement (entryObligations)
import Control.Monad.Except
import Control.Monad.State.Strict
import Data.List (partition)

type Reason = String

data Cur = Cur !BId ![(VId, Ty)] ![Instr] -- instructions reversed

-- stCold: blocks named as rarely run (a vector access's C entry), laid out after the rest
data St = St {stV :: !Int, stB :: !Int, stCur :: !(Maybe Cur), stDone :: ![Block], stCold :: ![BId]}

-- A terminated expression has no value. Keep its closed blocks and prior
-- effects; a lowering refusal still discards the whole function.
type L = ExceptT () (StateT St (Either Reason))


refuse :: String -> L a
refuse = lift . lift . Left

ended :: L a -> L (Maybe a)
ended action = catchError (Just <$> action) (\() -> pure Nothing)

fresh :: L VId
fresh = do
  n <- gets stV
  modify' (\s -> s {stV = n + 1})
  pure (VId n)

freshB :: L BId
freshB = do
  n <- gets stB
  modify' (\s -> s {stB = n + 1})
  pure (BId n)

newBlock :: [Ty] -> L (BId, [VId])
newBlock tys = do
  b <- freshB
  vs <- mapM (const fresh) tys
  pure (b, vs)

newBlock1 :: Ty -> L (BId, VId)
newBlock1 t = do
  b <- freshB
  v <- fresh
  pure (b, v)

open :: BId -> [(VId, Ty)] -> L ()
open b ps = do
  cur <- gets stCur
  case cur of
    Nothing -> modify' (\s -> s {stCur = Just (Cur b ps [])})
    Just _ -> refuse "internal: a block is already open"

suspend :: L Cur
suspend = do
  cur <- gets stCur
  case cur of
    Just c -> modify' (\s -> s {stCur = Nothing}) >> pure c
    Nothing -> refuse "internal: no block to suspend"

resume :: Cur -> L ()
resume c = do
  cur <- gets stCur
  case cur of
    Nothing -> modify' (\s -> s {stCur = Just c})
    Just _ -> refuse "internal: a block is already open"

emit :: Ty -> Op -> L VId
emit t op = do
  v <- fresh
  push (Instr (Just (v, t)) op)
  pure v

emitDo :: Op -> L ()
emitDo op = push (Instr Nothing op)


push :: Instr -> L ()
push i = do
  cur <- gets stCur
  case cur of
    Just (Cur b ps is) -> modify' (\s -> s {stCur = Just (Cur b ps (i : is))})
    Nothing -> refuse "internal: no open block"

close :: Term -> L ()
close t = do
  cur <- gets stCur
  case cur of
    Just (Cur b ps is) -> modify' (\s -> s {stCur = Nothing, stDone = Block b ps (reverse is) t : stDone s})
    Nothing -> refuse "internal: no open block to close"


chill :: BId -> L ()
chill b = modify' (\s -> s {stCold = b : stCold s})

buildFunction :: Policy -> Name -> [(Name, Ty)] -> Ty
              -> (BId -> [(VId, Ty)] -> L ()) -> Either Reason Fn
buildFunction policy name params result body = do
  built <- evalStateT (runExceptT build) (St 0 0 Nothing [] [])
  either (const (Left "internal: uncaught terminated function")) Right built
  where
    build = do
      values <- mapM (const fresh) params
      entry <- freshB
      let args = zip values (map snd params)
      open entry args
      mapM_ emitDo (entryObligations policy)
      body entry args
      current <- gets stCur
      case current of
        Just _ -> refuse "internal: unterminated function block"
        Nothing -> pure ()
      blocks <- gets (reverse . stDone)
      rare <- gets stCold
      let (hot,cold) = partition ((`notElem` rare) . bId) blocks
      pure (Fn name (map fst params) result entry (hot ++ cold))
