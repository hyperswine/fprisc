{-# LANGUAGE LambdaCase, FlexibleContexts, ScopedTypeVariables #-}
-- Explicit compatibility boundary. Layout operations lower directly from
-- typed nodes/patterns; they never reconstruct or re-infer a surface AST.
module Core.Typed.Erase (Layout(..), eraseFunction, eraseFunctionWith, eraseFunctionAnnotated, eraseRegionFunctionWith) where
import Core.Typed.Syntax
import Core.Identity (BinderId)
import Core.Primitives (entryTickName)
import qualified Core.VectorRead as Read
import qualified Core.Region.Syntax as R
import Core.Region.Flow (functionFlow,flowSource)
import Core.Region.Syntax (Hook(..),hookName,packState,receiveReady)
import Core.Typed.Verify (verifyFunctionWith)
import Core.Typed.Layout (recordShapes,closedRowShape)
import Type.Relation (fieldType)
import Core.Syntax (Core(..),packName)
import Control.Monad (unless, foldM, forM)
import Control.Monad.Except
import Control.Monad.State.Strict (lift)
import Data.List (sort,sortOn,nub,intercalate)
import qualified Data.Map.Strict as M
import Compiler.VectorLayout (builderRuntimeName)
import Compiler.DataLayout (i64StoreAt,i64Load)

-- Runtime layout authority and fresh/control-flow effects are supplied by the
-- owning desugaring stage. Core typing is independent of content-addressed IDs.
data Layout m = Layout
  { freshName :: String -> m String,
    constructorLayout :: String -> Maybe (Int,Int,Int),
    recordLayouts :: M.Map [String] Int,
    registerJoin :: String -> [String] -> Core -> m (),
    -- C6 stage 3c: a constructor's fields declared I64, stored as raw bits
    constructorI64 :: String -> [Int] }

eraseFunction :: Monad m => TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunction = eraseFunctionWith M.empty

eraseFunctionWith :: Monad m => M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunctionWith=eraseFunctionAnnotated (\_ -> id)

-- An owner may retain checked expression evidence at the compatibility
-- boundary. The callback does not re-infer or alter the typed input.
eraseFunctionAnnotated :: Monad m => (Expr -> Core -> Core) -> M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunctionAnnotated annotation=eraseWith annotation Nothing

eraseRegionFunctionWith :: Monad m => TypeContext -> Layout m -> R.Function -> m (Either String ([String],Core))
eraseRegionFunctionWith types layout region=eraseWith (\_ -> id) (Just region) (R.functionContracts region) types layout actual
  where
    source=R.functionSource region
    actual=case R.functionBody region of
      R.Ordinary e->source {functionBody=e}
      _->maybe source (\flow->source {functionBody=flowSource flow}) (functionFlow region)

eraseWith :: forall m. Monad m => (Expr -> Core -> Core) -> Maybe R.Function -> M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseWith annotation region contracts types layout f = runExceptT $ do
  either throwError pure (verifyFunctionWith contracts types f)
  let ps=functionParameters f
  let env=M.fromList [(binderId b,binderName b) | b<-ps]
      names=M.fromList [(binderName b,binderId b) | b<-ps]
  body<-case region of Nothing->go env names (functionBody f);Just r->goRegion env names (R.functionBody r)
  pure (maybe (map binderName ps) (map R.parameterName . R.functionParameters) region,body)
  where
    fresh p=lift (freshName layout p)
    con n=maybe (throwError ("typed Core layout: unknown constructor "++n)) pure (constructorLayout layout n)
    shape fs=maybe (throwError ("typed Core layout: unknown record "++show fs)) pure (M.lookup (sort fs) (recordLayouts layout))
    scope b env names=(M.insert (binderId b) (binderName b) env,M.insert (binderName b) (binderId b) names)
    scopes bs env names=foldl (\(e,n) p -> scope p e n) (env,names) bs
    patScopes ps env names=scopes (concatMap patternBinders ps) env names
    allScopes ps gs env names=foldl (\(e,n) g -> case g of
      PatternGuard p _ -> patScopes [p] e n; _ -> (e,n)) (patScopes ps env names) gs
    go env names e=annotation e <$> node env names e
    node env names e=case exprNode e of
      Var (Local uid) -> do
        n<-maybe (throwError "typed Core erasure: absent local") pure (M.lookup uid env)
        unless (M.lookup n names==Just uid) (throwError "typed Core erasure: display spelling would capture a local identity")
        pure (CVar n)
      Var (Global n _) -> do
        unless (M.notMember n names) (throwError "typed Core erasure: display spelling would capture a global")
        pure (CVar n)
      ClosureValue (CodeId label) captures -> do
        unless (M.notMember label names) (throwError "typed Core erasure: display spelling would capture a code identity")
        foldl CApp (CVar label) <$> mapM (capture env names) captures
      CodeCall (CodeId label) captures args -> do
        unless (M.notMember label names) (throwError "typed Core erasure: display spelling would capture a code identity")
        caps<-mapM (capture env names) captures
        xs<-mapM (go env names) args
        pure (foldl CApp (CVar label) (caps++xs))
      JoinCall (CodeId label) captures args -> do
        unless (M.notMember label names) (throwError "typed Core erasure: display spelling would capture a code identity")
        caps<-mapM (capture env names) captures
        xs<-mapM (go env names) args
        pure (foldl CApp (CVar label) (caps++xs))
      Fail message -> pure (CErr message)
      EntryTick -> pure (CApp (CVar entryTickName) (CInt 0))
      ListBuilder _ _ body -> go env names body
      SetField base 1 value -> CApp <$> (CApp (CVar "$trmc.setTail") <$> go env names base) <*> go env names value
      SetField {} -> throwError "typed Core erasure: unsupported builder field"
      -- the marker lowering reads (Codegen.Expression): the product's fields
      -- first, then the stores into the local's cell. An update tests the
      -- local's layout in each arm, so every arm builds over it.
      ReuseCell root body -> do
        n<-maybe (throwError "typed Core erasure: absent reuse root") pure (M.lookup root env)
        unless (M.lookup n names==Just root) (throwError "typed Core erasure: display spelling would capture a reuse root")
        unless (M.notMember "$reuse.fresh" names) (throwError "typed Core erasure: display spelling would capture the reuse operation")
        let over c=case c of
              CRequireRep rep value->CRequireRep rep <$> over value
              CLet y a b->CLet y a <$> over b
              CIf t a b->CIf t <$> over a <*> over b
              CErr _->pure c
              CMk _ _ (_:_)->pure (CApp (CApp (CVar "$reuse.fresh") (CVar n)) c)
              _->throwError "typed Core erasure: reuse of a value that is not written in place"
        go env names body >>= over
      -- a local pack: each product of the tree is its fields in registers,
      -- `$product.packN`, which the lowering gives one join with a
      -- parameter per field (Codegen.Expression.lowerProduct)
      LocalPack body -> do
        let over c=case c of
              CRequireRep rep value->CRequireRep rep <$> over value
              CLet y a b->CLet y a <$> over b
              CIf t a b->CIf t <$> over a <*> over b
              CErr _->pure c
              CMk _ _ fs | length fs>=2,length fs<=8->do
                unless (M.notMember (packName (length fs)) names) (throwError "typed Core erasure: display spelling would capture a pack")
                pure (foldl CApp (CVar (packName (length fs))) fs)
              _->throwError "typed Core erasure: a local pack that does not end in products"
        go env names body >>= over
      LayoutLiteral spec -> pure (CStr spec)
      CallRegion body->do
        unless (all (`M.notMember` names) (map hookName [CallPending,CallLeave]))
          (throwError "typed Core erasure: display spelling would capture a region operation")
        tok<-fresh "$call.token"
        call<-go env names body
        pure (CLet tok (hook CallPending [CInt 0]) (hook CallLeave [CVar tok,call]))
      VectorBuild builder evidence -> CApp (CVar (builderRuntimeName builder)) <$> go env names evidence
      VectorReadPair {}->throwError "typed Core erasure: pair-free read escaped its binding"
      MatchTail style args alts fallback -> do
        xs<-mapM (go env names) args
        next<-go env names fallback
        case (style,xs) of
          (CaseMatch,[scrut])->caseArmsWith go False next env names scrut (map arm alts)
          (FunctionMatch owner,_)->functionArmsWith go False next env names owner xs (map arm alts)
          _->throwError "typed Core erasure: malformed explicit match tail"
      IntValue n -> pure (CInt n)
      StringValue s -> pure (CStr s)
      BoolValue b -> pure (CMk 1 (if b then 1 else 0) [])
      Construct name xs -> do
        (tid,var,ar)<-con name
        unless (ar==length xs) (throwError "typed Core constructor value layout arity")
        CMk tid var . i64StoreAt (constructorI64 layout name) <$> mapM (go env names) xs
      TupleValue xs -> do
        (tid,var,_)<-con ("Tup"++show (length xs))
        CMk tid var <$> mapM (go env names) xs
      ListValue xs -> foldr (\x rest -> CApp (CApp (CVar "Cons") x) rest) (CVar "Nil") <$> mapM (go env names) xs
      RecordValue fs -> do
        let sorted=sortOn fst fs
        tid<-shape (map fst sorted)
        CMk tid (length sorted) <$> mapM (go env names . snd) sorted
      RecordField base path -> do
        x<-go env names base
        fst <$> foldM (\(value,ty) name->do
          field<-project ty value name
          pure (field,ty >>= (\t->fieldType t [name]))) (x,Just (exprType base)) path
      RecordUpdate base fields -> do
        x<-go env names base
        v<-fresh "rec"
        CLet v x <$> update env names (CVar v) fields
      PlannedUpdate base plan -> do
        x<-go env names base
        v<-fresh "rec"
        CLet v x <$> plannedUpdate env names (Just (exprType base)) (CVar v) plan
      -- a store into a `Vector Int` or a float vector goes by the name that says so
      Apply f handle | Apply g _<-exprNode f,Apply h _<-exprNode g,Var (Global n _)<-exprNode h,
        let typed=Read.storeNameAs (Read.elementOf (exprType handle)) n,typed/=n -> do
          unless (M.notMember typed names) (throwError "typed Core erasure: display spelling would capture a vector store operation")
          let Apply _ index=exprNode g
              Apply _ value=exprNode f
          foldl CApp (CVar typed) <$> mapM (go env names) [index,value,handle]
      Apply a b -> CApp <$> go env names a <*> go env names b
      Lambda ps b -> let (env',names')=scopes ps env names
                     in CLam (map binderName ps) <$> go env' names' b
      Let p a b -> let (env',names')=scope p env names
                  in CLet (binderName p) <$> go env names a <*> go env' names' b
      LetRec _ _ _ -> throwError "typed Core erasure: recursive binding requires closure conversion"
      ResultPipe a fn -> do
        ok<-fresh "ok"; err<-fresh "err"; scrut<-fresh "scrut"
        x<-go env names a
        f'<-go env names fn
        (tid,var,_)<-con "Ok"
        let fallback=CLet err (CProj 0 (CVar scrut)) (CApp (CVar "Err") (CVar err))
            success=CLet ok (CProj 0 (CVar scrut)) (CApp f' (CVar ok))
        pure (CLet scrut x (CIf (CTagEq tid var (CVar scrut)) success fallback))
      Sequence a b -> do
        x<-go env names a; y<-go env names b; v<-fresh "seq"
        pure (CLet v x y)
      LetPattern p rhs body -> do
        let (env',names')=patScopes [p] env names
        bindPattern "bind" env names p rhs (go env' names' body) (CErr ("let pattern: no match; pattern was "++patDisplay p))
      Match CaseMatch [arg] alts -> do
        v<-fresh "scrut"
        x<-go env names arg
        b<-caseArms env names (CVar v) alts
        pure (CLet v x b)
      Match (FunctionMatch name) args alts -> do
        xs<-mapM (go env names) args
        functionArms env names name xs alts
      Match _ _ _ -> throwError "typed Core erasure: malformed case arity"
      If a b c -> CIf <$> go env names a <*> go env names b <*> go env names c
      BoolTest b x -> CTagEq 1 (if b then 1 else 0) <$> go env names x
      Note x -> go env names x
    hook h=foldl CApp (CVar (hookName h))
    vars=map (CVar . binderName)
    finish False e=e
    finish True (CLet n a b)=CLet n a (finish True b)
    finish True (CIf c a b)=CIf c (finish True a) (finish True b)
    finish True e=CMk 4 0 [CMk 1 0 [],e]
    goFlow receiving controls env names flow=case flow of
      R.Value e->finish receiving <$> go env names e
      R.Bind b rhs body->let (env',names')=scope b env names
                        in CLet (binderName b) <$> go env names rhs <*> goFlow receiving controls env' names' body
      R.BindPattern p rhs body->do
        let (env',names')=patScopes [p] env names
        bindPattern "$region.bind" env names p rhs (goFlow receiving controls env' names' body)
          (finish receiving (CErr ("let pattern: no match; pattern was "++patDisplay p)))
      R.Then a b->do
        value<-go env names a;tmp<-fresh "$region.seq"
        CLet tmp value <$> goFlow receiving controls env names b
      R.Branch c a b->CIf <$> go env names c <*> goFlow receiving controls env names a <*> goFlow receiving controls env names b
      R.Note body->goFlow receiving controls env names body
      R.Match style args alternatives fallback->do
        xs<-mapM (go env names) args
        next<-goFlow receiving controls env names fallback
        let alts=[(ps,gs,body) | R.Alternative ps gs body<-alternatives]
            emit=goFlow receiving controls
        case (style,xs) of
          (CaseMatch,[scrut])->caseArmsWith emit False next env names scrut alts
          (FunctionMatch owner,_)->functionArmsWith emit False next env names owner xs alts
          _->throwError "typed region erasure: match arity"
      R.Tail call->do
        args<-mapM (go env names) (R.callArguments call)
        let route=R.callRoute call
        if not receiving then case controls of
          Just (mark,seqn)->pure (foldl CApp (CVar (R.routeLabel route)) (args++[CVar mark,CVar seqn]))
          Nothing->throwError "typed region erasure: absent loop control cells"
        else do
          saved<-mapM (const (fresh "$receive.arg")) args
          let state=packState [CVar (saved!!i) | i<-R.routeLive route]
              next=if R.routeBoundary route then CMk 4 0 [CMk 1 1 [],CApp (CVar (R.routeLabel route)) state]
                   else foldl CApp (CVar (R.routeLabel route)) (map CVar saved)
          pure (foldr (\(name,value) rest->CLet name value rest) next (zip saved args))
    marked bits seqValue=maybe seqValue (\k->CApp (CApp (CVar "bor") seqValue) (CInt k)) bits
    goRegion env names body=case body of
      R.Original->go env names (functionBody f)
      R.Ordinary e->go env names e
      R.LoopEntry eager inner ps mark seqn->pure
        -- a receive loop opens its region at entry and runs on the sequence
        -- number $regionOpen returns, which keeps the call
        (CLet (R.controlName seqn) (marked (R.mutationBits inner Nothing) (if eager then hook Open [hook SequenceNumber [CInt 0]] else hook SequenceNumber [CInt 0]))
          (CLet (R.controlName mark) (hook PoolMark [CInt 0])
            (hook LoopLeave [CVar (R.controlName seqn),foldl CApp (CVar inner)
              (vars ps++map (CVar . R.controlName) [mark,seqn])])) )
      R.LoopInner boundary ps mark seqn flow->do
        inner<-goFlow False (Just (R.controlName mark,R.controlName seqn)) env names flow
        pure $ case boundary of
          Nothing->inner
          Just gate->let cold=foldl CApp (CVar (R.boundaryLabel gate)) (vars ps++map (CVar . R.controlName) [mark,seqn])
                         ready=case gate of R.AllocationBoundary _->inner
                                            R.ReceiveBoundary _ probe->CIf (receiveReady probe (map binderName ps)) inner cold
                     in CIf (hook HasRoom [CVar (R.controlName mark)]) ready cold
      R.LoopCycle inner ps changing _ seqn->do
        packed<-fresh "$loop.packed";mark2<-fresh "$loop.mark"
        let slot i=case lookup i (zip changing [0..]) of
              Nothing->CVar (binderName (ps!!i))
              Just k->if length changing==1 then CVar packed else CProj k (CVar packed)
            seqNow=marked (R.mutationBits inner (Just changing)) (CVar (R.controlName seqn))
        pure (CLet packed (hook Cycle [seqNow,packState [CVar (binderName (ps!!i)) | i<-changing]])
          (CLet mark2 (hook PoolMark [CInt 0]) (foldl CApp (CVar inner)
            ([slot i | i<-[0..length ps-1]]++[CVar mark2,seqNow]))))
      R.ReceiveEntry helper ps live->pure (hook ReceiveLoop
        [CApp (CVar helper) (packState [CVar (binderName (ps!!i)) | i<-live]),CInt (fromIntegral (length live))])
      R.ReceiveThunk state _ slots flow->do
        result<-goFlow True Nothing env names flow
        let count=length [() | R.LiveSlot {}<-slots]
            one slot rest=case slot of
              R.DeadSlot b->CLet (binderName b) (CInt 0) rest
              R.LiveSlot b i->CLet (binderName b) (if count==1 then CVar (R.controlName state) else CProj i (CVar (R.controlName state))) rest
        pure (foldr one result slots)
      R.ReceiveLocal flow->goFlow True Nothing env names flow
    capture env names uid = do
      n<-maybe (throwError "typed Core erasure: absent capture identity") pure (M.lookup uid env)
      unless (M.lookup n names==Just uid) (throwError "typed Core erasure: capture spelling is shadowed")
      pure (CVar n)
    bindPattern stem env names p rhs continuation failure=case (exprNode rhs,patNode p) of
      (VectorReadPair op indices handle,TuplePattern [valuePat,handlePat])->do
        unless (M.notMember (Read.peekNameAs (Read.elementOf (exprType handle)) op) names)
          (throwError "typed Core erasure: display spelling would capture a vector read operation")
        args<-mapM (go env names) indices
        original<-go env names handle
        saved<-fresh "$vec.handle"
        value<-fresh stem
        next<-continuation
        afterHandle<-matchPat (CVar saved) handlePat next failure
        matched<-matchPat (CVar value) valuePat afterHandle failure
        -- Snapshot the old handle before pattern binders can shadow its
        -- display spelling. The input is a verified evaluated local.
        pure (CLet saved original (CLet value
          (foldl CApp (CVar (Read.peekNameAs (Read.elementOf (exprType handle)) op)) (args++[CVar saved])) matched))
      _->do
        value<-go env names rhs
        tmp<-fresh stem
        next<-continuation
        matched<-matchPat (CVar tmp) p next failure
        pure (CLet tmp value matched)
    project recordType scrut name = do
      let cands=[(tid,length (takeWhile (/=name) (sort fs)),length fs)
                | (fs,tid)<-recordShapes (recordLayouts layout) recordType [name]]
      case cands of
        [] -> pure (CErr ("no record shape has field ."++name))
        [(_,idx,_)] | closedRowShape recordType -> pure (CProj idx scrut)
        many -> do
          v<-fresh "r"
          pure (CLet v scrut (foldr (\(tid,idx,ar) rest -> CIf (CTagEq tid ar (CVar v)) (CProj idx (CVar v)) rest)
                  (CErr ("no shape with field ."++name++" matched")) many))
    plannedUpdate env names recordType scrut (UpdatePlan roots branches)=do
      let expected=[(tid,fs) | (fs,tid)<-recordShapes (recordLayouts layout) recordType roots]
          catalog=[(tid,fs) | (fs,tid)<-recordShapes (recordLayouts layout) Nothing roots]
          actual=[(tid,map fst fields) | UpdateBranch tid fields<-branches]
      -- Instantiation/inlining can close an originally open row. Keep every
      -- now-admissible branch, reject missing/foreign layout facts, and omit
      -- alternatives that the checked instantiated type makes unreachable.
      unless (not (null expected) && all (`elem` actual) expected && all (`elem` catalog) actual)
        (throwError "typed Core layout: stale record update plan")
      arms<-forM [b | b@(UpdateBranch tid fields)<-branches,(tid,map fst fields) `elem` expected] $ \(UpdateBranch tid fields)->do
        values<-forM (zip [0..] fields) $ \(idx,(name,value))->case value of
          KeepField->pure (CProj idx scrut)
          ReplaceField x->go env names x
          NestedUpdate tree->plannedUpdate env names (recordType >>= (\t->fieldType t [name])) (CProj idx scrut) tree
        pure (tid,length fields,CMk tid (length fields) values)
      pure $ case arms of
        [(_,_,body)] | closedRowShape recordType->body
        _->foldr (\(tid,arity,body) rest->CIf (CTagEq tid arity scrut) body rest)
          (CErr "record update: no shape matched") arms
    update env names scrut assigns = do
      let roots=nub [r | (r:_,_)<-assigns]
          cands=[(fs,tid) | (fs,tid)<-M.toList (recordLayouts layout),all (`elem` fs) roots]
      unless (not (null cands)) (throwError ("typed Core layout: no record shape has fields "++show roots))
      arms<-forM cands $ \(fs,tid) -> do
        vals<-forM (zip [0..] (sort fs)) $ \(idx,name) ->
          case [(path,e) | (path@(r:_),e)<-assigns,r==name] of
            [] -> pure (CProj idx scrut)
            [([_],e)] -> go env names e
            deeper -> update env names (CProj idx scrut) [(drop 1 p,e) | (p,e)<-deeper]
        pure (tid,length fs,CMk tid (length fs) vals)
      pure $ case arms of
        [(_,_,b)] -> b
        _ -> foldr (\(tid,ar,b) rest -> CIf (CTagEq tid ar scrut) b rest) (CErr "record update: no shape matched") arms
    matchPat scrut p ok fail'=case patNode p of
      Wildcard -> pure ok
      Bind b -> pure (CLet (binderName b) scrut ok)
      IntegerPattern n -> pure (CIf (CApp (CApp (CVar "==") scrut) (CInt n)) ok fail')
      StringPattern s -> pure (CIf (CApp (CApp (CVar "==") scrut) (CStr s)) ok fail')
      ConstructorPattern name ps -> do
        (tid,var,ar)<-con name
        unless (ar==length ps) (throwError "typed Core constructor pattern layout arity")
        inner<-matchFieldsRaw (constructorI64 layout name) scrut ps ok fail'
        pure (CIf (CTagEq tid var scrut) inner fail')
      TuplePattern ps -> do
        (tid,var,_)<-con ("Tup"++show (length ps))
        inner<-matchFields scrut ps ok fail'
        pure (CIf (CTagEq tid var scrut) inner fail')
      RecordPattern fs -> foldr (\(name,b) rest -> do
        x<-project (Just (patType p)) scrut name; CLet (binderName b) x <$> rest) (pure ok) fs
    matchFields=matchFieldsRaw []
    -- C6 stage 3c: a field in `raw` holds an I64's bits; its pattern sees a box
    matchFieldsRaw raw scrut ps ok fail'=foldr (\(i,p) rest -> rest >>= \k ->
        matchPat (if i `elem` raw then i64Load (CProj i scrut) else CProj i scrut) p k fail')
      (pure ok) (zip [0..] ps)
    tests p=case patNode p of
      IntegerPattern _ -> 1; StringPattern _ -> 1
      ConstructorPattern _ ps -> 1+sum (map tests ps)
      TuplePattern ps -> 1+sum (map tests ps)
      _ -> 0
    trivial (CRequireRep _ value) = trivial value
    trivial (CErr _) = True
    trivial _ = False
    arm (Alternative ps gs b)=(ps,gs,b)
    functionArms env names owner args alts = functionArmsWith go True (CErr ("no matching clause for "++owner)) env names owner args (map arm alts)
    functionArmsWith :: forall a. (M.Map BinderId String -> M.Map String BinderId -> a -> ExceptT String m Core)
      -> Bool -> Core -> M.Map BinderId String -> M.Map String BinderId -> String -> [Core]
      -> [([Pattern],[Guard],a)] -> ExceptT String m Core
    functionArmsWith emit makeJoins bottom env names owner args = loop
      where
        loop []=pure bottom
        loop ((ps,gs,body):rest)=do
          next<-loop rest
          fallback<-if makeJoins && sum (map tests ps)+length gs>1 && not (trivial next)
            then do
              jn<-fresh (owner++"_fb")
              let params=[n | CVar n<-args]
              unless (length params==length args) (throwError "typed Core function match arguments must be entry variables")
              lift (registerJoin layout jn params next)
              pure (foldl CApp (CVar jn) args)
            else pure next
          let (allEnv,allNames)=allScopes ps gs env names
          b<-emit allEnv allNames body
          let (pEnv,pNames)=patScopes ps env names
          guarded<-guards pEnv pNames gs b fallback
          foldr (\(x,p) k -> k >>= \b -> matchPat x p b fallback) (pure guarded) (zip args ps)
    guards _ _ [] ok _=pure ok
    guards env names (g:rest) ok fallback=do
      let (nextEnv,nextNames)=case g of PatternGuard p _ -> patScopes [p] env names; _ -> (env,names)
      inner<-guards nextEnv nextNames rest ok fallback
      case g of
        BoolGuard e -> do x<-go env names e; pure (CIf x inner fallback)
        PatternGuard p e -> do
          x<-go env names e; v<-fresh "gp"
          m<-matchPat (CVar v) p inner fallback
          pure (CLet v x m)
    caseArms env names scrut alts=caseArmsWith go True
      (CErr ("case: no matching pattern; arms were ["++intercalate "," [patDisplay p | Alternative [p] _ _<-alts]++"]")) env names scrut (map arm alts)
    caseArmsWith :: forall a. (M.Map BinderId String -> M.Map String BinderId -> a -> ExceptT String m Core)
      -> Bool -> Core -> M.Map BinderId String -> M.Map String BinderId -> Core
      -> [([Pattern],[Guard],a)] -> ExceptT String m Core
    caseArmsWith emit makeJoins fallback env names scrut alts=loop True alts
      where
        loop _ []=pure fallback
        loop first (([p],gs,body):rest)=do
          next<-loop False rest
          let build fail'=do
                let (e,n)=allScopes [p] gs env names
                b<-emit e n body
                let (pe,pn)=patScopes [p] env names
                inner<-guards pe pn gs b fail'
                certain<-if null rest && not first && all (\(_,g,_) -> null g) alts then coveredHead p else pure False
                if certain then case patNode p of
                  ConstructorPattern name ps -> matchFieldsRaw (constructorI64 layout name) scrut ps inner fail'
                  TuplePattern ps -> matchFields scrut ps inner fail'
                  _ -> matchPat scrut p inner fail'
                else matchPat scrut p inner fail'
          if makeJoins && not (trivial next) && tests p+length gs>1 then do
            jn<-fresh "$case_fb"; unit<-fresh "$case_unit"
            matched<-build (CApp (CVar jn) (CInt 0))
            pure (CLet jn (CLam [unit] next) matched)
          else build next
        loop _ _=throwError "typed Core case pattern arity"
        coveredHead p=case patNode p of
          ConstructorPattern name _ -> do
            (tid,_,_)<-con name
            let earlier=[c | ([q],_,_)<-init alts,ConstructorPattern c ps<-[patNode q],all irrefutable ps]
                -- The complete constructor family comes from the type model;
                -- compare its content-addressed layout, as ordinary lowering does.
                TypeContext _ constructors=types
                siblings=[c | c<-M.keys constructors,Just (t,_,_)<-[constructorLayout layout c],t==tid,c/=name]
            pure (all (`elem` earlier) siblings)
          _ -> pure False
        irrefutable p=case patNode p of Bind _->True; Wildcard->True; RecordPattern _->True; _->False
