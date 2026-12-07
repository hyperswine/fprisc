-- Runtime control sequence of a checked region. Native expression plans and
-- the erased projection choose their own binders, temporaries and call nodes.
module Core.Region.Lower (Terms(..), FlowTarget(..), lowerBody, lowerFlow) where

import Compiler.DataLayout (tupleTypeId)
import qualified Core.Region.Syntax as R
import qualified Core.Typed.Syntax as T

data Terms k e = Terms
  { binder :: T.Binder -> k
  , control :: R.Control -> k
  , ref :: k -> e
  , bind :: k -> e -> e -> e
  , integer :: Integer -> e
  , boolean :: Bool -> e
  , branch :: e -> e -> e -> e
  , project :: Int -> e -> e
  , construct :: Int -> Int -> [e] -> e
  , call :: String -> [e] -> e
  , applyOne :: String -> e -> e
  }

pack :: Terms k e -> [e] -> e
pack t [] = integer t 0
pack _ [x] = x
pack t xs = construct t (tupleTypeId (length xs)) 0 xs

-- Bind every argument in source order, even when only a subset survives
-- the boundary. A boundary returns a continuation to the receive driver.
receiveTail :: Terms k e -> R.Route -> [(k,e)] -> e
receiveTail t route arguments = foldr (uncurry (bind t)) next arguments
  where
    saved = map (ref t . fst) arguments
    next
      | R.routeBoundary route = construct t 4 0
          [boolean t True, applyOne t (R.routeLabel route) (pack t (map (saved !!) (R.routeLive route)))]
      | otherwise = call t (R.routeLabel route) saved

-- The projection checks lexical spellings while native plans carry binder IDs.
-- The shared walk asks the target to enter scopes and compile pattern arms.
data FlowTarget m s k e = FlowTarget
  { expression :: s -> T.Expr -> m e
  , enter :: s -> T.Binder -> s
  , patternBody :: s -> T.Pattern -> T.Expr -> (s -> m e) -> e -> m e
  , sequenceValue :: m e -> m (k,e)
  , matchBody :: s -> (s -> R.Flow -> m e) -> T.MatchStyle -> [e]
              -> [([T.Pattern],[T.Guard],R.Flow)] -> e -> m e
  , finishValue :: Bool -> e -> e
  , failure :: String -> e
  , saveArgument :: m k
  , absentControls :: m e
  }

lowerFlow :: Monad m => Terms k e -> FlowTarget m s k e -> Bool -> Maybe (k,k) -> s -> R.Flow -> m e
lowerFlow terms target receiving controls = walk
  where
    done = finishValue target receiving
    walk scope flow = case flow of
      R.Value value -> done <$> emit value
      R.Bind b rhs body -> bind terms (binder terms b) <$> emit rhs <*> walk (enter target scope b) body
      R.BindPattern p rhs body -> patternBody target scope p rhs (\next -> walk next body)
        (done (failure target ("let pattern: no match; pattern was " ++ T.patDisplay p)))
      R.Then a b -> do
        (tmp,value) <- sequenceValue target (emit a)
        bind terms tmp value <$> walk scope b
      R.Branch condition a b -> branch terms <$> emit condition <*> walk scope a <*> walk scope b
      R.Note body -> walk scope body
      R.Match style args alternatives fallback -> do
        values <- mapM emit args
        next <- walk scope fallback
        matchBody target scope walk style values [(ps,gs,body) | R.Alternative ps gs body <- alternatives] next
      R.Tail edge -> do
        args <- mapM emit (R.callArguments edge)
        let route = R.callRoute edge
        if receiving then do
          saved <- mapM (const (saveArgument target)) args
          pure (receiveTail terms route (zip saved args))
        else case controls of
          Just (mark,seqn) -> pure (call terms (R.routeLabel route) (args ++ map (ref terms) [mark,seqn]))
          Nothing -> absentControls target
      where emit = expression target scope

lowerBody :: Monad m => Terms k e -> (String -> m k) -> m e -> (T.Expr -> m e)
          -> (Bool -> Maybe (k,k) -> R.Flow -> m e) -> R.Body -> m e
lowerBody t fresh original expression flow body = case body of
  R.Original -> original
  R.Ordinary e -> expression e
  R.LoopEntry eager inner ps mark seqn ->
    let start = hook R.SequenceNumber [zero]
        seqValue = marked inner Nothing (if eager then hook R.Open [start] else start)
        run = call t inner (values ps ++ map ctrl [mark,seqn])
    in pure (bind t (control t seqn) seqValue
              (bind t (control t mark) (hook R.PoolMark [zero]) (hook R.LoopLeave [ctrl seqn,run])))
  R.LoopInner boundary ps mark seqn inner -> do
    hot <- flow False (Just (control t mark,control t seqn)) inner
    pure $ case boundary of
      Nothing -> hot
      Just gate ->
        let args = values ps
            cold = call t (R.boundaryLabel gate) (args ++ map ctrl [mark,seqn])
            ready = case gate of
              R.AllocationBoundary _ -> hot
              R.ReceiveBoundary _ probe -> branch t (receiveReady args probe) hot cold
        in branch t (hook R.HasRoom [ctrl mark]) ready cold
  R.LoopCycle inner ps changing _ seqn -> do
    packed <- fresh "$loop.packed"
    mark <- fresh "$loop.mark"
    let args = values ps
        seqValue = marked inner (Just changing) (ctrl seqn)
        bundle = pack t (map (args !!) changing)
        slots = zip changing [0..]
        restore i current = maybe current (unpack (length changing) (ref t packed)) (lookup i slots)
        resume = call t inner (zipWith restore [0..] args ++ [ref t mark,seqValue])
    pure (bind t packed (hook R.Cycle [seqValue,bundle]) (bind t mark (hook R.PoolMark [zero]) resume))
  R.ReceiveEntry helper ps live ->
    let state = pack t (map (values ps !!) live)
    in pure (hook R.ReceiveLoop [applyOne t helper state, integer t (toInteger (length live))])
  R.ReceiveThunk state _ slots inner -> do
    result <- flow True Nothing inner
    let count = length [() | R.LiveSlot {} <- slots]
        restore slot = case slot of
          R.DeadSlot b -> bind t (binder t b) zero
          R.LiveSlot b i -> bind t (binder t b) (unpack count (ctrl state) i)
    pure (foldr restore result slots)
  R.ReceiveLocal inner -> flow True Nothing inner
  where
    ctrl = ref t . control t
    values = map (ref t . binder t)
    zero = integer t 0
    hook = call t . R.hookName
    unpack 1 value _ = value
    unpack _ value i = project t i value
    marked name slots seqValue = case R.mutationBits name slots of
      Nothing -> seqValue
      Just bits -> call t "bor" [seqValue,integer t bits]
    -- Matches the runtime's fpr_receive_probe enum. The peer is read from
    -- an already evaluated slot. Probing cannot consume a message.
    receiveReady args probe = hook R.ReceiveReady [integer t mode,peer]
      where (mode,peer) = case probe of
              R.UnknownReceive -> (0,zero)
              R.AnyMessage -> (1,zero)
              R.SenderMessage i -> (2,args !! i)
              R.SenderMessageOrDead i -> (3,args !! i)
              R.ResultMessage -> (4,zero)
              R.NonBlocking -> (5,zero)
