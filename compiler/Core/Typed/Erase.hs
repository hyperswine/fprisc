{-# LANGUAGE LambdaCase, FlexibleContexts, ScopedTypeVariables #-}
-- Explicit compatibility boundary. Layout operations lower directly from
-- typed nodes/patterns; they never reconstruct or re-infer a surface AST.
module Core.Typed.Erase (Layout(..), eraseFunction, eraseFunctionWith, eraseVerifiedFunctionWith, eraseVerifiedFunctionWithCasts, eraseFunctionAnnotated, eraseRegionFunctionWith) where
import qualified Core.Typed.Pattern as Pattern
import Core.Typed.Syntax
import Core.Identity (BinderId)
import Core.Primitives (linkerSymbolPrefix, entryTickName)
import qualified Core.VectorRead as Read
import qualified Core.Region.Syntax as R
import Core.Region.Flow (functionFlow,flowSource)
import Core.Region.Syntax (Hook(..),hookName)
import qualified Core.Region.Lower as Region
import Core.Typed.Verify (verifyFunctionWith)
import qualified Core.Typed.Layout as Record
import Type.Relation (fieldType)
import Core.Syntax (Core(..))
import qualified Core.ProductResult as Product
import Control.Monad (unless, when, foldM, forM)
import Control.Monad.Except
import Control.Monad.State.Strict (lift)
import Data.List (sort,sortOn,intercalate)
import qualified Data.Map.Strict as M
import Compiler.VectorLayout (builderRuntimeName)
import Compiler.DataLayout (FieldStore,storeFieldsAt,loadField)

regionTerms :: Region.Terms String Core
regionTerms = Region.Terms
  { Region.binder = binderName, Region.control = R.controlName, Region.ref = CVar
  , Region.bind = CLet, Region.integer = CInt, Region.boolean = \b -> CMk 1 (fromEnum b) []
  , Region.branch = CIf, Region.project = CProj, Region.construct = CMk
  , Region.call = foldl CApp . CVar, Region.applyOne = CApp . CVar }

-- Runtime layout authority and fresh/control-flow effects are supplied by the
-- owning desugaring stage. Core typing is independent of content-addressed IDs.
data Layout m = Layout
  { freshName :: String -> m String,
    constructorLayout :: String -> Maybe (Int,Int,Int),
    recordLayouts :: M.Map [String] Int,
    registerJoin :: String -> [String] -> Core -> m (),
    -- a constructor's fields that hold an integer's bits
    constructorStores :: String -> [(Int,FieldStore)] }

eraseFunction :: Monad m => TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunction = eraseFunctionWith M.empty

eraseFunctionWith :: Monad m => M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunctionWith=eraseFunctionAnnotated (\_ -> id)

-- For callers whose Function came directly from a verified ClosedProgram.
eraseVerifiedFunctionWith :: Monad m => M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseVerifiedFunctionWith=eraseVerifiedFunctionWithCasts Record.isLayoutCast

-- A VM may retain a typed handle's wrapper for display even when a native
-- target can erase that same cast to a word.
eraseVerifiedFunctionWithCasts :: Monad m => (Expr -> Bool) -> M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseVerifiedFunctionWithCasts casts=eraseWith casts False (\_ -> id) Nothing

-- An owner may retain checked expression evidence at the compatibility
-- boundary. The callback does not re-infer or alter the typed input.
eraseFunctionAnnotated :: Monad m => (Expr -> Core -> Core) -> M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseFunctionAnnotated annotation=eraseWith Record.isLayoutCast True annotation Nothing

eraseRegionFunctionWith :: Monad m => (Expr -> Core -> Core) -> TypeContext -> Layout m -> R.Function -> m (Either String ([String],Core))
eraseRegionFunctionWith annotation types layout region=eraseWith Record.isLayoutCast True annotation (Just region) (R.functionContracts region) types layout actual
  where
    source=R.functionSource region
    actual=case R.functionBody region of
      R.Ordinary e->source {functionBody=e}
      _->maybe source (\flow->source {functionBody=flowSource flow}) (functionFlow region)

eraseWith :: forall m. Monad m => (Expr -> Bool) -> Bool -> (Expr -> Core -> Core) -> Maybe R.Function -> M.Map CodeId CodeContract -> TypeContext -> Layout m -> Function -> m (Either String ([String],Core))
eraseWith casts checkInput annotation region contracts types layout f = runExceptT $ do
  when checkInput (either throwError pure (verifyFunctionWith contracts types f))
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
        go env names body >>= either throwError pure . Product.reuseCore (CVar n)
      LocalPack body -> go env names body >>= either throwError pure . Product.packCore (`M.notMember` names)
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
      LinkerAddress name -> pure (CVar (linkerSymbolPrefix++name))
      StringValue s -> pure (CStr s)
      BoolValue b -> pure (CMk 1 (if b then 1 else 0) [])
      Construct name xs -> do
        (tid,var,ar)<-con name
        unless (ar==length xs) (throwError "typed Core constructor value layout arity")
        CMk tid var . storeFieldsAt (constructorStores layout name) <$> mapM (go env names) xs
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
      RecordUpdate {} -> throwError "typed Core erasure: record update requires layout planning"
      PlannedUpdate base plan -> do
        x<-go env names base
        v<-fresh "rec"
        CLet v x <$> Record.lowerUpdate recordTarget (go env names) (Just (exprType base)) (CVar v) plan
      -- a store into a `Vector Int` or a float vector goes by the name that says so
      Apply f handle | Apply g _<-exprNode f,Apply h _<-exprNode g,Var (Global n _)<-exprNode h,
        let typed=Read.storeNameAs (Read.elementOf (exprType handle)) n,typed/=n -> do
          unless (M.notMember typed names) (throwError "typed Core erasure: display spelling would capture a vector store operation")
          let Apply _ index=exprNode g
              Apply _ value=exprNode f
          foldl CApp (CVar typed) <$> mapM (go env names) [index,value,handle]
      Apply a b | casts a -> go env names b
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
        Pattern.bindIrrefutable (binding "bind" env names) p rhs (go env' names' body)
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
    finish False e=e
    finish True (CLet n a b)=CLet n a (finish True b)
    finish True (CIf c a b)=CIf c (finish True a) (finish True b)
    finish True e=CMk 4 0 [CMk 1 0 [],e]
    goRegion env names = Region.lowerBody regionTerms fresh (go env names (functionBody f))
      (go env names) (\receiving controls -> Region.lowerFlow regionTerms target receiving controls (env,names))
      where
        target = Region.FlowTarget
          { Region.expression = uncurry go
          , Region.enter = \scopePair b -> uncurry (scope b) scopePair
          , Region.patternBody = \(e,n) p rhs body ->
              Pattern.bindIrrefutable (binding "$region.bind" e n) p rhs (body (patScopes [p] e n))
          , Region.sequenceValue = \emit -> do
              value <- emit
              tmp <- fresh "$region.seq"
              pure (tmp,value)
          , Region.matchBody = \(e,n) walk style args alts next ->
              let lower e' n' = walk (e',n')
              in case (style,args) of
                (CaseMatch,[scrut]) -> caseArmsWith lower False next e n scrut alts
                (FunctionMatch owner,_) -> functionArmsWith lower False next e n owner args alts
                _ -> throwError "typed region erasure: match arity"
          , Region.finishValue = finish
          , Region.saveArgument = fresh "$receive.arg"
          , Region.absentControls = throwError "typed region erasure: absent loop control cells" }
    capture env names uid = do
      n<-maybe (throwError "typed Core erasure: absent capture identity") pure (M.lookup uid env)
      unless (M.lookup n names==Just uid) (throwError "typed Core erasure: capture spelling is shadowed")
      pure (CVar n)
    bindPattern stem env names = Pattern.bindPattern (binding stem env names)
    binding stem env names = Pattern.Binding
      { Pattern.emit = go env names,
        Pattern.temporary = \role value k -> do
          tmp <- fresh (case role of Pattern.SavedHandle -> "$vec.handle"; Pattern.PatternValue -> stem)
          CLet tmp value <$> k (CVar tmp),
        Pattern.reader = \op -> do
          unless (M.notMember op names)
            (throwError "typed Core erasure: display spelling would capture a vector read operation")
          pure (foldl CApp (CVar op)),
        Pattern.badReadArity = throwError "typed lowering: vector read index arity",
        Pattern.matchValue = matchPat,
        Pattern.matchIrrefutable = Pattern.irrefutable patternTarget }
    project=Record.projectField recordTarget
    recordTarget=Record.RecordTarget
      { Record.shapesOf=recordLayouts layout, Record.slot=CProj, Record.pack=CMk,
        Record.onShape= \tid arity value->CIf (CTagEq tid arity value),
        Record.failure=CErr, Record.staleUpdate=throwError "typed Core layout: stale record update plan",
        Record.withRecord= \value body->do
          name<-fresh "r"
          pure (CLet name value (body (CVar name))) }
    matchPat=Pattern.match patternTarget
    patternTarget=Pattern.Target
      { Pattern.bind=CLet . binderName,
        Pattern.integer= \x n->equal x (CInt n),
        Pattern.string= \x s->equal x (CStr s),
        Pattern.branch=CIf, Pattern.tag=CTagEq, Pattern.project=CProj,
        Pattern.loadStored=loadField, Pattern.constructor=con, Pattern.storedFields=constructorStores layout,
        Pattern.badArity=throwError "typed Core constructor pattern layout arity",
        Pattern.recordBinding= \p name b scrut rest->do
          x<-project (Just (patType p)) scrut name
          CLet (binderName b) x <$> rest }
      where equal x y=CApp (CApp (CVar "==") x) y
    trivial (CRequireRep _ value) = trivial value
    trivial (CErr _) = True
    trivial _ = False
    arm (Alternative ps gs b)=(ps,gs,b)
    functionArms env names owner args alts = functionArmsWith go True (CErr ("no matching clause for "++owner)) env names owner args (map arm alts)
    functionArmsWith :: forall a. (M.Map BinderId String -> M.Map String BinderId -> a -> ExceptT String m Core)
      -> Bool -> Core -> M.Map BinderId String -> M.Map String BinderId -> String -> [Core]
      -> [([Pattern],[Guard],a)] -> ExceptT String m Core
    functionArmsWith emit makeJoins bottom env names owner args =
      Pattern.functionArms target matchPat args makeJoins bottom
      where
        target = armTarget emit env names join "typed Core function clause arity"
        join next build = do
          jn <- fresh (owner++"_fb")
          let params = [n | CVar n <- args]
          unless (length params == length args)
            (throwError "typed Core function match arguments must be entry variables")
          lift (registerJoin layout jn params next)
          build (foldl CApp (CVar jn) args)
    armTarget emit env names join arityError = Pattern.Arms trivial join guarded (throwError arityError)
      where
        guarded ps gs body failure = do
          let (e,n) = allScopes ps gs env names
              (pe,pn) = patScopes ps env names
          b <- emit e n body
          guards pe pn gs b failure
    guards _ _ [] ok _=pure ok
    guards env names (g:rest) ok fallback=do
      let (nextEnv,nextNames)=case g of PatternGuard p _ -> patScopes [p] env names; _ -> (env,names)
      inner<-guards nextEnv nextNames rest ok fallback
      case g of
        BoolGuard e -> do x<-go env names e; pure (CIf x inner fallback)
        PatternGuard p e -> bindPattern "gp" env names p e (pure inner) fallback
    caseArms env names scrut alts=caseArmsWith go True
      (CErr ("case: no matching pattern; arms were ["++intercalate "," [patDisplay p | Alternative [p] _ _<-alts]++"]")) env names scrut (map arm alts)
    caseArmsWith :: forall a. (M.Map BinderId String -> M.Map String BinderId -> a -> ExceptT String m Core)
      -> Bool -> Core -> M.Map BinderId String -> M.Map String BinderId -> Core
      -> [([Pattern],[Guard],a)] -> ExceptT String m Core
    caseArmsWith emit makeJoins fallback env names scrut alts=
      Pattern.caseArms target lowerPattern makeJoins fallback alts
      where
        target = armTarget emit env names join "typed Core case pattern arity"
        lowerPattern lastAfterEarlier = Pattern.matchCase patternTarget family lastAfterEarlier alts scrut
        join next build = do
          jn <- fresh "$case_fb"
          unit <- fresh "$case_unit"
          matched <- build (CApp (CVar jn) (CInt 0))
          pure (CLet jn (CLam [unit] next) matched)
        family tid=[c | c<-M.keys constructors,Just (t,_,_)<-[constructorLayout layout c],t==tid]
          where TypeContext _ constructors=types
