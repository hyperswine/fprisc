{-# LANGUAGE FlexibleContexts #-}
-- Fuse checked map/filter callbacks, retaining lexical capture contracts.
module Core.Typed.Fusion (Fusion,planFusion,FusionNote(..),Decline(..),renderNote,fuseClosed) where
import qualified Core.Typed.FusionCallback as F
import Core.Typed.FusionCallback (Callback(..))
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Callback.Catalog
import Core.Typed.Callback.Model
import qualified Core.Typed.FusionSafety as Safety
import Core.Typed.Walk (allBinders,localUses,mapChildrenM)
import Core.Identity
import Compiler.VectorABI
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Control.Monad.State.Strict
import Data.List (nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Decline=CallbackEffect String Safety.Reason | CaptureEffect | CaptureBudget deriving (Eq,Show)
data FusionNote=FusionNote String ElementOp String String Decline | ListNote String String String String Decline deriving (Eq,Show)
renderNote :: FusionNote -> String
renderNote (ListNote _ composition outer inner refusal)=
  "list note: "++composition++" (`"++outer++"` after `"++inner
  ++"`) is NOT fused: "++renderDecline refusal++" -- the two passes run in order, each over the whole list"
renderNote (FusionNote _ op outer inner refusal)=
  "vec note: Vector.Lin."++elementOpName op++" `"++outer++"` after Vector.Lin."++elementOpName op++" `"++inner
  ++"` is NOT fused: "++renderDecline refusal++" -- the two passes run in order, each over the whole vector"
renderDecline :: Decline -> String
renderDecline (CallbackEffect name why)="`"++name++"` uses "++Safety.renderReason why
renderDecline CaptureEffect="capture evaluation can have effects or fail"
renderDecline CaptureBudget="combined capture budget exceeded"

data Site=Site Expr ElementOp Expr Expr (Maybe Expr) Expr [(Binder,Expr)]
data Build=Build Int (M.Map CodeId CodeFunction) [FusionNote]
data Fusion=Fusion Catalog Safety.Safety
planFusion :: Catalog -> Fusion
planFusion snapshot=Fusion snapshot (Safety.planSafety (catalogTemplates snapshot))

-- The Bool reports whether any composite was admitted (every body rewrite
-- inserts its fused code first). Without one the original product keeps its
-- existing verification and erasure; declined sites still surface as notes.
fuseClosed :: Namespace -> TypeContext -> Fusion -> ClosedFunction -> Either String (ClosedFunction,[FusionNote],Bool)
fuseClosed (Namespace namespace) types@(TypeContext linears _) (Fusion snapshot safety) input=do
  ((root,codes),Build _ added notes)<-runStateT (pass (closedRoot input) (closedCode input)) (Build 0 M.empty [])
  if M.null added then pure (input,nub notes,False)
  else do
    result<-rewriteClosed types (\_ _->Right (root,codes)) input
    pure (result,nub notes,True)
  where
    owner=functionName (closedRoot input)
    aliases=F.aliasesOf input
    gen=F.generated linears
    local=F.local linears
    apply=F.apply linears
    bind=F.bind linears
    pass root codes=do
      root'<-function root
      codes'<-traverse (\code->do
        changed<-function (codeAsFunction code)
        pure code {codeBody=functionBody changed}) codes
      Build _ added _<-get
      pure (root',codes' `M.union` added)
    function fn=do
      let scope=M.fromList [(binderId b,b) | b<-functionParameters fn++allBinders (functionBody fn)]
          go e=mapChildrenM go e >>= join scope
      body<-go (functionBody fn)
      pure fn {functionBody=body}
    templates=gets (\(Build _ added _)->F.lookupTemplate snapshot added)
    safeTarget key=do
      Build _ added _<-get
      pure $ case key of
        CodeTarget label | M.member label added->Nothing -- generated only from admitted callbacks
        _->Safety.unsafeTarget safety key
    callback scope expr=(\lookupTarget->F.callbackFor linears aliases lookupTarget 1 scope expr) <$> templates
    site e=peel [] e
      where
        peel prefix old=case exprNode (unNote old) of
          Let b rhs rest | Safety.unsafeExpression safety rhs==Nothing->peel (prefix++[(b,rhs)]) rest
          _->case applicationSpine old of
            (head',args) | Var (Global name _)<-exprNode head'->case (name,args) of
              ("Vector.Lin.map",[fn,v])->Just (Site e Map head' fn Nothing v prefix)
              ("Vector.Lin.filter",[fn,v])->Just (Site e Filter head' fn Nothing v prefix)
              ("Vector.Lin.fold",[fn,z,v])->Just (Site e Fold head' fn (Just z) v prefix)
              _->Nothing
            _->Nothing
    reconstruct (Site old _ head' _ _ _ _) fn seed vector=
      let args=fn:maybe [] (:[]) seed++[vector]
          ty=foldr (TFn . exprType) (exprType old) args
          head''=gen head' ty (exprNode head')
      in foldl (apply old) head'' args
    join scope e=case exprNode (unNote e) of
      Let b producer body | Just _<-site producer->
        let plug consumer=case site consumer of
              Just (Site old op head' fn seed vector prefix)
                | Var (Local uid)<-exprNode (unNote vector),uid==binderId b,
                  binderId b `notElem` concatMap localUses (fn:maybe [] (:[]) seed++map snd prefix)->
                    Just (Site old op head' fn seed producer prefix)
              _->Nothing
            try consumer rest=case plug consumer of
              Nothing->pure e
              Just candidate->do
                fused<-combine scope candidate
                pure (maybe e rest fused)
        in case exprNode (unNote body) of
          Let next consumer rest | binderId b `notElem` localUses rest->
            try consumer (\value->bind body (next,value) rest)
          _->try body id
      _->case site e of Nothing->pure e;Just candidate->maybe e id <$> combine scope candidate
    combine scope outer@(Site old op _ fn seed inputVector prefix)=case site inputVector of
      Just inner@(Site _ op' _ innerFn _ vector innerPrefix) | op==op',op/=Fold->do
        let scope''=foldl (\s (b,_)->M.insert (binderId b) b s) scope' innerPrefix
        outerCallback<-callback scope'' fn
        innerCallback<-callback scope'' innerFn
        case (outerCallback,innerCallback) of
          (Just a@(Callback outerKey _ ac _ _),Just b@(Callback innerKey _ bc _ _))->do
            g<-safeTarget innerKey;f<-safeTarget outerKey
            let refusal=case (g,f) of
                  (Just why,_)->Just (CallbackEffect (name innerKey) why)
                  (_,Just why)->Just (CallbackEffect (name outerKey) why)
                  _ | any ((/=Nothing) . Safety.unsafeExpression safety . fst) (ac++bc)->Just CaptureEffect
                    | length ac+length bc>7->Just CaptureBudget
                    | otherwise->Nothing
            case refusal of
              Just why->do
                modify (\(Build n cs ns)->Build n cs (FusionNote owner op (name outerKey) (name innerKey) why:ns))
                pure Nothing
              Nothing->do
                value<-composite scope'' outer inner a b
                -- A longer chain may now use the newly checked composite.
                Just <$> join scope'' value
          _->pure Nothing
      _->pure Nothing
      where scope'=foldl (\s (b,_)->M.insert (binderId b) b s) scope prefix
    name (RootTarget n)=n
    name (CodeTarget (CodeId n))=n
    composite scope outer@(Site old op _ _ _ _ prefix) (Site _ _ _ _ _ vector innerPrefix)
      a@(Callback _ _ ac _ _) b@(Callback _ _ bc _ _)=do
        let values=ac++bc;prefixes=prefix++innerPrefix
            count=length values
        (label,ns)<-fresh (2*count+length prefixes+1)
        let spelling i=name (CodeTarget label)++".$"++show i
            capture i (_,scheme)=Binder (BinderId ns i) (spelling i) scheme
              (linShapeT linears (case scheme of Forall _ _ ty->ty))
            caps=zipWith capture [0..] values
            inputType=case exprType vector of
              TAp (TC "VectorLin") element->element
              _->error "typed fusion: vector input lost its checked type"
            lane=Binder (BinderId ns count) (spelling count) (Forall [] [] inputType) (linShapeT linears inputType)
            inner=invoke old b (drop (length ac) caps) (local old lane)
            body=if op==Map then invoke old a (take (length ac) caps) inner
                 else gen old (TC "Bool") (If inner (invoke old a (take (length ac) caps) (local old lane)) (gen old (TC "Bool") (BoolValue False)))
            code=CodeFunction label ClosureCode caps [lane] body
            staged=F.stageCaptures linears ns spelling (count+1) values
            closure=gen old (TFn inputType (exprType body)) (ClosureValue label (map fst staged))
            result=reconstruct outer closure Nothing vector
            -- Prefix binders can broaden scope. Fresh display spellings keep
            -- the current compatibility printer from capturing outer globals.
            renamed=[(binder {binderName=spelling (2*count+1+i)},rhs) | (i,(binder,rhs))<-zip [0..] prefixes]
        modify (\(Build n cs notes)->Build n (M.insert label code cs) notes)
        pure (foldr (bind old) result (renamed++concatMap snd staged))
    invoke old cb captures arg=F.invoke linears old cb captures [arg]
    fresh count=do
      Build serial codes notes<-get
      let (label,ns,next)=F.freshComposite "fusion" snapshot namespace owner count serial
      put (Build next codes notes)
      pure (label,ns)
