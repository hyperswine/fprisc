{-# LANGUAGE FlexibleContexts #-}
-- Record-update branching precedes lifting: every layout alternative owns its
-- own typed expression occurrences, just as the old layout-then-lift path did.
module Core.Typed.Layout (LayoutFunction, planFunction, planVerifiedFunction, plannedFunction, isLayoutCast, recordShapes, closedRowShape, RecordTarget(..), projectField, lowerUpdate) where
import Core.Typed.Syntax
import Core.Typed.Walk
import Core.Typed.Verify (verifyFunction)
import Core.Identity
import Control.Monad.State.Strict
import Control.Monad.Except
import Control.Monad (forM,unless,when)
import Data.List (nub,sort)
import qualified Data.Map.Strict as M
import Type.Syntax (Type(..),Row(..))
import Type.Relation (fieldType)

-- MemoryLayout generates `$cast` for nominal pointer views; the Handle casts
-- are the typed actor handles' (std/typedactor). Only the resolved global
-- denotes a representation identity.
isLayoutCast :: Expr -> Bool
isLayoutCast e = case exprNode (unNote e) of
  Var (Global name _) -> name `elem` ("$cast" : handleCasts)
  _ -> False

handleCasts :: [String]
handleCasts =
  [ "Handle.toActor", "Handle.ofActor", "Handle.toSelf", "Handle.ofSelf", "Handle.toMe", "Handle.ofMe",
    "Handle.toAny", "Handle.ofAny", "Handle.toMailbox", "Handle.ofMailbox", "Handle.toReply", "Handle.ofReply",
    "Handle.message" ]

recordFields :: Maybe Type -> ([(String, Type)], Bool)
recordFields (Just (TRec row))=collect row
  where collect RNil=([],True)
        collect (RV _)=([],False)
        collect (RExt n t rest)=let (fs,closed)=collect rest in ((n,t):fs,closed)
recordFields _=([],False)

-- Shared with erasure's independent stale-plan check. Only the checked row
-- type and the unit's complete shape catalog determine admissible branches.
closedRowShape :: Maybe Type -> Bool
closedRowShape = snd . recordFields

recordShapes :: M.Map [String] Int -> Maybe Type -> [String] -> [([String],Int)]
recordShapes shapes recordType roots=
  let (known,closed)=recordFields recordType
      required=nub (roots++map fst known)
  in [(sort fs,tid) | (fs,tid)<-M.toList shapes,all (`elem` fs) required,
                     not closed || sort fs==sort (map fst known)]

-- Both native representations consume the checked shape catalogue. Each
-- supplies its own expression constructors, temporary supply, and diagnostics.
data RecordTarget m e = RecordTarget
  { shapesOf :: M.Map [String] Int,
    slot :: Int -> e -> e,
    pack :: Int -> Int -> [e] -> e,
    onShape :: Int -> Int -> e -> e -> e -> e,
    failure :: String -> e,
    withRecord :: e -> (e -> e) -> m e,
    staleUpdate :: m ()
  }

projectField :: Monad m => RecordTarget m e -> Maybe Type -> e -> String -> m e
projectField target ty scrut name =
  case [(tid,length fs,length (takeWhile (/=name) fs)) |
        (fs,tid)<-recordShapes (shapesOf target) ty [name]] of
    [] -> pure (failure target ("no record shape has field ."++name))
    [(_,_,i)] | closedRowShape ty -> pure (slot target i scrut)
    cases -> withRecord target scrut $ \r ->
      foldr (\(tid,width,i) -> onShape target tid width r (slot target i r))
        (failure target ("no shape with field ."++name++" matched")) cases

-- Recheck against the final unit: instantiation may have closed an open row.
-- Every still-admissible branch must exist and every supplied branch must
-- belong to the catalogue, including branches eliminated by instantiation.
lowerUpdate :: Monad m => RecordTarget m e -> (Expr -> m e) -> Maybe Type -> e -> UpdatePlan -> m e
lowerUpdate target emit ty scrut (UpdatePlan roots branches) = do
  let candidates row=[(tid,fs) | (fs,tid)<-recordShapes (shapesOf target) row roots]
      catalog=candidates Nothing
      expected=candidates ty
      signature (UpdateBranch tid fs)=(tid,map fst fs)
      actual=map signature branches
  unless (not (null expected) && all (`elem` actual) expected && all (`elem` catalog) actual)
    (staleUpdate target)
  arms<-forM (filter ((`elem` expected) . signature) branches) $ \(UpdateBranch tid fs)->do
    values<-forM (zip [0..] fs) $ \(i,(name,field))->case field of
      KeepField -> pure (slot target i scrut)
      ReplaceField value -> emit value
      NestedUpdate nested -> lowerUpdate target emit (ty >>= (\t->fieldType t [name])) (slot target i scrut) nested
    pure (tid,length fs,pack target tid (length fs) values)
  pure $ case arms of
    [(_,_,body)] | closedRowShape ty -> body
    _ -> foldr (\(tid,width,body) -> onShape target tid width scrut body)
           (failure target "record update: no shape matched") arms

newtype LayoutFunction=LayoutFunction Function
plannedFunction :: LayoutFunction -> Function
plannedFunction (LayoutFunction f)=f

planFunction :: Namespace -> M.Map [String] Int -> TypeContext -> Function -> Either String LayoutFunction
planFunction ns shapes types input=do
  verifyFunction types input
  planVerifiedFunction ns shapes types input

-- For callers whose input Function already came from a verified Program.
planVerifiedFunction :: Namespace -> M.Map [String] Int -> TypeContext -> Function -> Either String LayoutFunction
planVerifiedFunction (Namespace ns) shapes types input=do
  (body,(_,changed))<-runStateT (go (functionBody input)) (0::Int,False)
  if not changed then pure (LayoutFunction input) else do
    let output=input {functionBody=body}
    verifyFunction types output
    pure (LayoutFunction output)
  where
    namespace=Namespace (ns++"/layout/"++functionName input)
    markChanged=modify (\(n,_)->(n,True))
    clone x=do
      names<-forM (allBinders x) $ \b->do
        (n,c)<-get; put (n+1,c)
        pure (binderId b,BinderId namespace n)
      pure (renameBinders (M.fromList names) x)
    go e=case exprNode e of
      Apply fn arg | Var (Global "Addr.symbol" _) <- exprNode (unNote fn) ->
        case exprNode (unNote arg) of
          StringValue name -> markChanged >> pure e {exprNode=LinkerAddress name}
          _ -> throwError "Addr.symbol takes a string literal naming a linker symbol"
      Var (Global "Addr.symbol" _) -> throwError "Addr.symbol is not a function value: apply it to a string literal"
      RecordUpdate base fields->do
        markChanged
        base'<-go base
        tree<-plan (Just (exprType base)) fields
        pure e {exprNode=PlannedUpdate base' tree}
      PlannedUpdate _ _->throwError "typed layout: record update already planned"
      _->mapChildrenM go e
    -- A closed checked row has one nominal shape. Planning unrelated shapes
    -- creates impossible representation joins after type instantiation.
    -- An open row keeps all shapes extending its required fields.
    plan recordType assigns=do
      let roots=nub [root | (root:_,_)<-assigns]
          candidates=recordShapes shapes recordType roots
      when (null candidates) (throwError ("typed layout: no record shape has fields "++show roots))
      branches<-forM candidates $ \(fs,tid)->do
        fields<-forM fs $ \name->do
          value<-case [(p,x) | (p@(root:_),x)<-assigns,root==name] of
            []->pure KeepField
            [([_],x)]->ReplaceField <$> (clone x >>= go)
            deeper->NestedUpdate <$> plan (recordType >>= (\t->fieldType t [name])) [(drop 1 p,x) | (p,x)<-deeper]
          pure (name,value)
        pure (UpdateBranch tid fields)
      pure (UpdatePlan roots branches)
