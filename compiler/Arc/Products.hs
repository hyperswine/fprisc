{-# LANGUAGE FlexibleContexts #-}
-- First-order ownership lowering for single words and product packets.
-- Checked product values travel as ordered words through private calls
-- and locals. Heap fields and ordinary/generic entries keep real nominal boxes.
-- This lowering runs only after representation inference has fixed every shape.
module Arc.Products (lowerProducts) where

import Core.Primitives (linkerSymbolPrefix)
import Core.Syntax
import Core.Identity (freshLocalName)
import Representation.Primitives (primitiveAdapter)
import Representation.Types
import Control.Monad.State.Strict
import Control.Monad (forM,forM_,when)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Value = One Core | Packet ProductShape [Core]

type G = StateT Int (Either String)
bad :: String -> G a
bad = lift . Left . ("automatic ARC products: "++)
call n = foldl CApp (CVar n)
width shape = let (_,_,ks)=productParts shape in length ks
-- Source fields retain their nominal boundaries while private values occupy
-- a flat leaf vector. Each slice records its starting leaf offset.
fieldSlices shape=go 0 (productFields shape)
  where
    go _ [] _=[]
    go offset (field:rest) values=let n=productFieldWidth field;(part,remaining)=splitAt n values in
      (offset,field,part):go (offset+n) rest remaining

-- The definition and all direct calls use the same physical entry. Each
-- parameter retains its logical shape even when the calling convention boxes it.
data Entry = Entry
  { entryName :: String,
    entryParameters :: [Parameter],
    entryResult :: Maybe ProductShape
  }

data Parameter = WordParameter Bool | BoxedParameter ProductShape | FlatParameter ProductShape

physicalProduct (FlatParameter shape) = Just shape
physicalProduct _ = Nothing

ownedWord v = valueKind v == Managed && not (valueImmortal v) && valueProduct v == Nothing

lowerProducts :: Bool -> S.Set String -> Prog -> UnitFacts -> Either String (Prog, M.Map String String)
lowerProducts instrument pinned prog facts =
  evalStateT (do
    forM_ (M.toList names) $ \(old,new) ->
      when (old/=new && M.member new prog) (bad ("reserved entry collision at "++new))
    lowered <- mapM (lowerEntry instrument prog facts entries) (M.toList prog)
    pure (M.fromList lowered, names)) 0
  where
    entries = M.mapWithKey plan prog
    names = M.map entryName entries
    plan name _ = Entry physical (map parameter values) result
      where
        public = S.member name pinned || name `elem` ["main","machineInterrupt"]
        values = parameterFacts facts M.! name
        flatten = not public && sum (map (maybe 1 width . valueProduct) values) <= 64
        parameter value = case valueProduct value of
          Nothing -> WordParameter (ownedWord value)
          Just shape | flatten -> FlatParameter shape
                     | otherwise -> BoxedParameter shape
        result | public = Nothing
               | otherwise = M.findWithDefault Nothing name (resultProducts facts)
        physical = case result of
          Nothing -> name
          Just shape | width shape == 1 -> "$worker.payload.$product."++name
                     | otherwise -> "$worker.ret"++show (width shape)++".$product."++name

lowerEntry :: Bool -> Prog -> UnitFacts -> M.Map Name Entry ->
  (Name,([Name],Core)) -> G (Name,([Name],Core))
lowerEntry instrument prog facts entries (name,(ps,body)) = do
  let entry = entries M.! name
  slots <- forM (zip ps (entryParameters entry)) $ \(source,param) -> do
    physical <- mapM (const fresh) [1..maybe 1 width (physicalProduct param)]
    pure (source,param,physical)
  let parameters = concat [ns | (_,_,ns)<-slots]
      owners = [n | (_,WordParameter True,[n])<-slots]
      enter [] env pending = tailE (entryResult entry) env pending body
      enter ((source,param,ns):rest) env pending = case (param,ns) of
        (FlatParameter sh,_) ->
          enter rest (M.insert source (Packet sh (map CVar ns)) env) (packetOwners sh (map CVar ns)++pending)
        (BoxedParameter sh,[n]) -> unpack sh (CVar n) (\v -> enter rest (M.insert source v env) (owner v body++pending))
        (WordParameter _,[n]) -> enter rest (M.insert source (One (CVar n)) env) pending
        _ -> bad "inconsistent checked product parameter ABI"
  output <- enter slots M.empty owners
  pure (entryName entry,(parameters,output))
  where
    fresh :: G String
    fresh = freshLocalName "$arc.product.local." (`M.member` prog) (state (\n -> (n,n+1)))
    nullary n = maybe False (null . entryParameters) (M.lookup n entries)
    fact = solvedValue facts
    shapeOf = valueProduct . fact
    scalarOf = valueScalar . fact
    kindOf = valueKind . fact
    -- In a raw unit even tagged scalars use word equality. The raw-unit
    -- verifier has already excluded heap values and output operations.
    adapterKind e = case kindOf e of
      Managed | not instrument -> RawWord
      k -> k
    owned e = instrument && ownedWord (fact e)
    release [] body = pure body
    release _ body | not instrument = pure body
    release (n:ns) body = do
      rest <- release ns body
      ignored <- fresh
      pure (CLet ignored (call "$arc.release" [CVar n]) rest)
    bind e k = do n <- fresh; CLet n e <$> k (CVar n)
    releaseValue original value = release (owner value original)
    sequenceValues [] k = k []
    sequenceValues (v:vs) k = bind v $ \x -> sequenceValues vs (k . (x:))

    -- A packet has no container owner. Each owned component has one reference;
    -- materialization transfers those references into the nominal heap box.
    packetOwners shape fields=[n | (CVar n,True)<-zip fields (productOwners shape)]
    retainField isOwned value k
      | instrument && isOwned = bind (call "$arc.retain" [value]) k
      | otherwise = k value
    clonePacket shape fields k = copy (zip fields (productOwners shape)) []
      where
        copy [] values = k (Packet shape (reverse values))
        copy ((v,o):rest) values = retainField o v (\v'->copy rest (v':values))
    word (One v) k = k v
    word (Packet shape fields) k = do
      when (length fields/=width shape) (bad "incomplete product materialization")
      let (tid,variant,_)=productParts shape
          kinds=[case f of ProductWord kind _->kind;ProductNested _->Managed | f<-productFields shape]
          materialize [] cont=cont []
          materialize ((_,field,values):rest) cont=case (field,values) of
            (ProductWord _ _,[v])->materialize rest (cont . (v:))
            (ProductNested child,_)->word (Packet child values) (\v->materialize rest (cont . (v:)))
            _->bad "incomplete product field"
      materialize (fieldSlices shape fields) $ \values -> bind (CMk tid variant values) $ \v ->
        if instrument then bind (call "$arc.setLayout" [v,CStr (map kindTag kinds)]) (const (k v)) else k v
    unpack shape boxed k = bind boxed $ \v ->
      let extract [] cont=cont []
          extract ((i,field):rest) cont=case field of
            ProductWord _ ownedField -> bind (if instrument && ownedField then call "$arc.retain" [CProj i v] else CProj i v) $ \value ->
              extract rest (cont . (value:))
            ProductNested child -> unpack child (if instrument then call "$arc.retain" [CProj i v] else CProj i v) $ \value ->case value of
              Packet actual values | actual==child->extract rest (cont . (values++))
              _->bad "nested unpack lost its product shape"
      in extract (zip [0..] (productFields shape)) $ \fields -> do
           rest <- k (Packet shape fields)
           case v of CVar n -> release [n] rest; _ -> bad "unbound product box"
    -- A one-leaf packet uses the ordinary one-word private result convention.
    -- Its ownership is still carried by the checked packet, not by a box.
    packet shape body k | width shape==1 = bind body (\v->k (Packet shape [v]))
    packet shape body k = do
      root <- fresh
      fields <- mapM (const fresh) [0..width shape-1]
      rest <- k (Packet shape (map CVar fields))
      pure (CLet root body (foldr (\(i,n) b -> CLet n (CProj i (CVar root)) b) rest (zip [0..] fields)))
    encode (One v) = v
    encode (Packet shape [v]) | width shape==1 = v
    encode (Packet shape fields) = call (packName (width shape)) fields
    bindValue value k = case value of
      One v -> bind v (k . One)
      Packet shape fields -> sequenceValues fields (k . Packet shape)
    owner value original = case value of
      One (CVar n) | owned original -> [n]
      Packet shape fields -> packetOwners shape fields
      _ -> []

    -- A local packet's owners outlive its lexical aliases and field bindings.
    -- Borrow here; each consuming use still retains through ordinary evaluation
    -- before the enclosing owners are released. A nested packet alias borrows
    -- its exact leaf slice from those same live parent owners.
    borrowedBinding env expr = case representationNode expr of
      CVar n | Just packetValue@(Packet _ _)<-M.lookup n env -> Just packetValue
      CProj i obj
        | CVar n <- representationNode obj, Just shape<-shapeOf obj,
          Just (Packet actual fields)<-M.lookup n env,
          actual==shape,i>=0,
          (_,field,values):_<-drop i (fieldSlices shape fields) ->case (field,values) of
            (ProductWord _ _,[v]) | shapeOf expr == Nothing->Just (One v)
            (ProductNested child,_) | shapeOf expr==Just child->Just (Packet child values)
            _->Nothing
      _ -> Nothing

    target env f args = case f of
      CVar n | M.notMember n env -> case M.lookup n entries of
        Just entry
          | length (entryParameters entry) == length args ->
              pure (entryName entry,map physicalProduct (entryParameters entry),entryResult entry)
          | otherwise -> bad ("partial/over-application of "++n)
        Nothing -> case primitiveAdapter n (map adapterKind args) of
          Just adapter -> pure (adapter,replicate (length args) Nothing,Nothing)
          Nothing -> bad ("unsupported primitive or application: "++n)
      _ -> bad "indirect calls and partial applications are not supported yet"
    argsE _ [] [] k = k []
    argsE env (a:as) (shape:shapes') k = eval env a $ \value ->
      let rest values = argsE env as shapes' (k . (values++)) in
      case (shape,value) of
        (Nothing,_) -> word value (rest . (:[]))
        (Just expected,Packet actual fields) | expected==actual -> rest fields
        _ -> bad "call argument lost its checked product shape"
    argsE _ _ _ _ = bad "call argument shape arity mismatch"
    withCall env expr k = let (f,args)=spineOf (representationNode expr) in do
      (name,params,result) <- target env f args
      argsE env args params (\vs -> k name vs result)
    callValue env expr k = withCall env expr $ \name args result -> case result of
      Just shape -> packet shape (call name args) k
      Nothing -> bind (call name args) (k . One)
    wordE env expr k = eval env expr (\value -> word value k)

    withBinding env x rhs next = case borrowedBinding env rhs of
      Just borrowed -> next (M.insert x borrowed env) []
      Nothing -> eval env rhs $ \value -> bindValue value $ \bound ->
        next (M.insert x bound env) (owner bound rhs)
    scopedBinding lowerBody env x rhs k = withBinding env x rhs $ \env' owners ->
      lowerBody env' (\result -> k result >>= release owners)
    branch env condition yes no join = wordE env condition $ \cv -> do
      yes' <- yes >>= releaseValue condition (One cv)
      no' <- no >>= releaseValue condition (One cv)
      join (CIf cv yes' no')

    eval env expr k = case shapeOf expr of
      Just shape -> productE shape env expr k
      Nothing -> ordinary env expr k
    productE shape env expr k = case representationNode expr of
      CVar n | Just value<-M.lookup n env -> case value of
        Packet actual fields | actual==shape -> clonePacket shape fields k
        _ -> bad "local value lost its checked product shape"
      CLet x a b -> scopedBinding (\env' -> productE shape env' b) env x a k
      CIf c t f -> branch env c (eval env t (pure . encode)) (eval env f (pure . encode)) $ \joined ->
        packet shape (if width shape==1 then joined else call (valueName (width shape)) [joined]) k
      CMk tid variant fs | let (t,v,_)=productParts shape, (tid,variant)==(t,v),length fs==length (productFields shape) ->
        argsE env fs [case field of ProductNested child->Just child;_->Nothing | field<-productFields shape] (k . Packet shape)
      -- A product stored inside a heap object is still a nominal box. Retain
      -- that child before releasing its parent, retain its owned fields, then
      -- release the child exactly once. The packet owns those field references.
      CProj _ obj | Just _ <- shapeOf obj -> ordinary env expr $ \value -> case value of
        One child -> unpack shape child k
        Packet actual _ | actual==shape -> k value
        _ -> bad "nested product field lost its boxed representation"
      CProj i obj -> wordE env obj $ \v ->
        bind (if instrument then call "$arc.retain" [CProj i v] else CProj i v) $ \child -> do
          rest <- unpack shape child k
          releaseValue obj (One v) rest
      CErr _ -> pure (representationNode expr)
      CApp {} -> callValue env expr $ \value -> case value of
        Packet actual _ | actual==shape -> k value
        One boxed -> unpack shape boxed k
        _ -> bad "call result has a different product shape"
      CVar n | nullary n -> callValue env expr $ \value -> case value of
        Packet actual _ | actual==shape -> k value
        One boxed -> unpack shape boxed k
        _ -> bad "nullary call result has a different product shape"
      _ -> bad "unsupported checked product expression"

    ordinary env expr k = case representationNode expr of
      CVar n -> case M.lookup n env of
        Just (One v) -> if owned expr then bind (call "$arc.retain" [v]) (k . One) else k (One v)
        Just (Packet shape fields) -> clonePacket shape fields k
        Nothing | linkerSymbolPrefix `isPrefixOf` n -> k (One (representationNode expr))
        Nothing | nullary n -> callValue env expr k
        Nothing -> bad ("function values or unsupported global: "++n)
      CInt _ -> k (One (representationNode expr))
      CStr _ -> k (One (representationNode expr))
      CLet x a b -> scopedBinding (\env' -> eval env' b) env x a k
      CIf c t f -> branch env c (wordE env t pure) (wordE env f pure) (\joined -> bind joined (k . One))
      CMk tid variant [field] | Just shape<-scalarOf expr ->
        if shape==(tid,variant) then eval env field k else bad "scalar constructor disagrees with checked layout"
      CMk tid variant fields -> argsE env fields (replicate (length fields) Nothing) $ \vs ->
        bind (CMk tid variant vs) $ \v ->
          if null fields || not instrument then k (One v)
          else bind (call "$arc.setLayout" [v,CStr [kindTag (kindOf f) | f<-fields]]) (const (k (One v)))
      CProj i obj | Just _ <- scalarOf obj -> if i==0 then eval env obj k else bad "scalar projection exceeds checked layout"
      CProj i obj | Just shape<-shapeOf obj ->
        if i<0 || i>=length (productFields shape) then bad "product projection exceeds checked layout"
        else let project fields retain = case fieldSlices shape fields!!i of
                   (_,ProductWord _ ownedField,[v])->if retain then retainField ownedField v (k . One) else k (One v)
                   (_,ProductNested child,values)->if retain then clonePacket child values k else k (Packet child values)
                   _->bad "incomplete projected product field"
             in case representationNode obj of
          CVar n | Just (Packet actual fields)<-M.lookup n env,actual==shape ->
            project fields True
          _ -> productE shape env obj $ \value -> case value of
            Packet _ fields -> let (offset,field,_)=fieldSlices shape fields!!i in project fields False >>=
              release [n | (j,(CVar n,True))<-zip [0..] (zip fields (productOwners shape)),j<offset || j>=offset+productFieldWidth field]
            _ -> bad "product projection lost its checked shape"
      CProj i obj -> wordE env obj $ \v ->
        bind (if owned expr then call "$arc.retain" [CProj i v] else CProj i v) $ \r ->
          k (One r) >>= releaseValue obj (One v)
      CTagEq tid variant obj | Just shape<-scalarOf obj ->
        eval env obj (const (k (One (CMk 1 (if shape==(tid,variant) then 1 else 0) []))))
      CTagEq tid variant obj | Just shape<-shapeOf obj ->
        let (t,v,_)=productParts shape;answer=One (CMk 1 (if (tid,variant)==(t,v) then 1 else 0) []) in
        case representationNode obj of
          CVar n | Just (Packet actual _)<-M.lookup n env,actual==shape -> k answer
          _ -> eval env obj (\value->k answer >>= releaseValue obj value)
      CTagEq tid variant obj -> wordE env obj $ \v ->
        bind (CTagEq tid variant v) $ \r -> k (One r) >>= releaseValue obj (One v)
      CApp {} -> callValue env expr k
      CErr _ -> pure (representationNode expr)
      CRepOccurrence {} -> bad "nested representation occurrence"
      CRequireRep {} -> bad "unconsumed representation requirement"
      CConvertRep {} -> bad "unresolved representation conversion"
      CLam {} -> bad "lambda survived lifting"

    finish wanted owners value = case (wanted,value) of
      (Just expected,Packet actual fields) | expected==actual -> release owners (encode (Packet actual fields))
      (Nothing,_) -> word value (release owners)
      _ -> bad "function result lost its checked product shape"
    tailE wanted env owners expr = case representationNode expr of
      CLet x a b -> withBinding env x a $ \env' pending ->
        tailE wanted env' (pending++owners) b
      CIf c t f -> branch env c (tailE wanted env owners t) (tailE wanted env owners f) pure
      CErr _ -> pure (representationNode expr)
      _ | CApp {}<-representationNode expr -> tailCall
        | CVar n<-representationNode expr, M.notMember n env, nullary n -> tailCall
        | otherwise -> eval env expr (finish wanted owners)
      where
        tailCall = withCall env expr $ \name args result ->
          if result==wanted then release owners (call name args) else case result of
            Just shape -> packet shape (call name args) (finish wanted owners)
            Nothing -> bind (call name args) $ \boxed -> case wanted of
              Just shape -> unpack shape boxed (finish wanted owners)
              Nothing -> finish wanted owners (One boxed)
