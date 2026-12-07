{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Struct.hs — ML-STYLE modules: sigs, structures, and compile-time
-- specialization (units of interface and dispatch). Not to be confused
-- with FILE modules — the content-addressed `use` mechanism in Mod.hs,
-- which is a unit of distribution. See README "Two kinds of module".
--
-- The design (per the stdlib discussion): signatures are named rows of
-- field names; structures are records that implement them; generic
-- functions take `(s : Sig)` params. Resolution is a compile-time search:
--
--   * `struct N : S1, S2 = {...}` expands to flat globals `N.f` (the same
--     discipline module aliases already use) plus a first-class record
--     global `N = {f = N.f, ...}`, after checking N's fields cover each
--     declared sig's row.
--   * a call `g N xs` where g's first param is `(s : Sig)` and N is a
--     known struct is MONOMORPHIZED: conformance of N against Sig is
--     checked structurally (fields ⊇ row — the row IS the sig), and the
--     call is rewritten to `g#N xs`, a specialized clone in which `s.f`
--     became the direct global `N.f` and bare `s` became `N`. Clones are
--     re-scanned, so generics calling generics specialize transitively
--     (the worklist bottoms out via a seen-set).
--   * a call whose sig-arg is NOT a struct literal is left alone: the
--     annotation erases to a plain param and the struct RECORD flows in
--     at runtime, dispatched by the existing record-shape machinery —
--     first-class fallback, no types needed.
--
-- This is deliberately name-level (no inference yet): the "row check" is
-- field-name coverage. When HM + row types land, conformance tightens to
-- type-level and the specializer's search becomes type-directed; the
-- pass structure stays the same.

module Struct where

import Data.Maybe (isJust)
import Data.List (foldl', intercalate, (\\))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax
import Frontend.Traverse (transformE,patVars)
import Precond (checkedName)

-- ---- tables -----------------------------------------------------------------

type Sigs = M.Map Name [(Name, Maybe Ty)] -- sig name -> row (fields, declared types)

type Structs = M.Map Name ([Name], [Name]) -- struct -> (declared sigs, fields)

type Generics = M.Map Name [(Int, Name)] -- fn -> sig-annotated param positions

sigTable :: [STop] -> Sigs
sigTable tops = M.fromList [(n, fs) | TSigDef n fs <- tops]

structTable :: [STop] -> Structs
structTable tops = M.fromList [(n, (sigs, map fst fs)) | TStruct n sigs fs <- tops]

genericTable :: [STop] -> Generics
genericTable tops =
  M.fromList
    [ (n, anns)
      | TBind n ps _ _ <- tops,
        let anns = [(i, sg) | (i, PSig _ sg) <- zip [0 ..] ps],
        not (null anns)
    ]

-- ---- struct expansion + declared-conformance check --------------------------

-- a struct's fields must cover every declared sig's row
conformErrs :: Sigs -> Name -> [Name] -> [Name] -> [String]
conformErrs sigs sname declared fields = concatMap one declared
  where
    one sg = case M.lookup sg sigs of
      Nothing -> ["struct " ++ sname ++ ": unknown sig " ++ sg]
      Just row0 -> let row = map fst row0 in case row \\ fields of
        [] -> []
        missing ->
          [ "struct " ++ sname ++ " does not satisfy sig " ++ sg
              ++ ": missing " ++ intercalate ", " missing
          ]

-- expand `struct N : ... = {f = e, ...}` into:
--   N.f = e.          (an n-ary function if e is a lambda, else a CAF)
--   N   = {f = N.f, ...}   (the first-class record — the fallback path)
expandStructs :: Sigs -> [STop] -> ([String], [STop])
expandStructs sigs tops = (errs, concatMap one tops)
  where
    errs =
      concat [conformErrs sigs n ss (map fst fs) | TStruct n ss fs <- tops]
        ++ dups
    dups =
      [ "duplicate struct/sig name: " ++ n
        | n <- M.keys (M.filter (> (1 :: Int)) counts)
      ]
    counts =
      foldl' (\m n -> M.insertWith (+) n 1 m) M.empty $
        [n | TSigDef n _ <- tops] ++ [n | TStruct n _ _ <- tops]
    one = \case
      TStruct n _ fs ->
        [fieldBind (qual n f) e | (f, e) <- fs]
          ++ [TBind n [] [] (SRec [(f, SVar (qual n f)) | (f, _) <- fs])]
      t@(TType n False [] ctors)
        | not (null ctors), all (null . snd) ctors ->
            t : enumHelpers n (map fst ctors)
      t -> [t]
    qual n f = n ++ "." ++ f
    -- a lambda field becomes a real n-ary global (direct CALLs, JITtable);
    -- anything else is a zero-arity CAF
    fieldBind g (SLam ps b) = TBind g (map PVar ps) [] b
    fieldBind g e = TBind g [] [] e
    -- Synthesize declaration-order helpers for payload-free ADTs (e.g. Color = Type (Red | Green | Blue)).
    enumHelpers :: Name -> [Name] -> [STop]
    enumHelpers _ [] = []
    enumHelpers tn ctors@(firstC : _) =
      let ty = TCon tn []
          optTy = TCon "Option" [ty]
          listTy = TCon "List" [ty]
          intTy = TCon "Int" []
          boolTy = TCon "Bool" []
          lastC = case reverse ctors of c : _ -> c; [] -> firstC
          nm op = "$enum." ++ tn ++ "." ++ op
          toIntN = nm "toInt"
          toIntTops =
            [ TSig toIntN ([ty], intTy) [],
              TBind toIntN [PVar "$e"] [] (SCase (SVar "$e") [(PCon c [], SInt i) | (i, c) <- zip [0 ..] ctors])
            ]
          ofIntTops =
            [ TSig (nm "ofInt") ([intTy], optTy) [],
              TBind
                (nm "ofInt")
                [PVar "$i"]
                []
                (SCase (SVar "$i") ([(PInt i, SApp (SVar "Some") (SVar c)) | (i, c) <- zip [0 ..] ctors] ++ [(PWild, SVar "None")]))
            ]
          allTops =
            [ TSig (nm "all") ([], listTy) [],
              TBind (nm "all") [] [] (SList (map SVar ctors))
            ]
          countTops =
            [ TSig (nm "count") ([ty], intTy) [],
              TBind (nm "count") [PWild] [] (SInt (fromIntegral (length ctors)))
            ]
          succArms =
            [(PCon c [], SApp (SVar "Some") (SVar nxt)) | (c, nxt) <- zip ctors (drop 1 ctors)]
              ++ [(PCon lastC [], SVar "None")]
          succTops =
            [ TSig (nm "succ") ([ty], optTy) [],
              TBind (nm "succ") [PVar "$e"] [] (SCase (SVar "$e") succArms)
            ]
          predArms =
            (PCon firstC [], SVar "None")
              : [(PCon c [], SApp (SVar "Some") (SVar prv)) | (prv, c) <- zip ctors (drop 1 ctors)]
          predTops =
            [ TSig (nm "pred") ([ty], optTy) [],
              TBind (nm "pred") [PVar "$e"] [] (SCase (SVar "$e") predArms)
            ]
          cmpTops op =
            [ TSig (nm op) ([ty, ty], boolTy) [],
              TBind (nm op) [PVar "$a", PVar "$b"] [] (SBin op (SApp (SVar toIntN) (SVar "$a")) (SApp (SVar toIntN) (SVar "$b")))
            ]
       in toIntTops ++ ofIntTops ++ allTops ++ countTops ++ succTops ++ predTops ++ concatMap cmpTops ["<", "<=", ">", ">="]

-- ---- specialization (compile-time search + monomorphization) ----------------

type CloneRecipes = M.Map Name (Name, [(Int, Name)])

specName :: Name -> [(Int, Name)] -> Name
specName f chosen = f ++ concat ["#" ++ s | (_, s) <- chosen]

-- binder-aware substitution for one specialized clone:
--   s.f ...rest  ->  (N.f) ...rest      (direct flat global)
--   s            ->  N                  (the record, for pass-through)
substStructWith :: (Name -> Name) -> M.Map Name Name -> SExpr -> SExpr
substStructWith entry sub = transformE step S.empty
  where
    -- transformE rewrites BOTTOM-UP: by the time the SProj node is seen,
    -- its head `s` has already become the struct name. So: rewrite vars
    -- first (guarded by bs — seeded empty, membership means locally
    -- shadowed), then flatten projections whose head is a substituted-in
    -- struct name into the flat global (`Num.add`) — the monomorphization.
    -- Struct names are uppercase, locals lowercase: no collision.
    targets = S.fromList (M.elems sub)
    step bs e = case e of
      SProj (SVar n) (f : rest)
        | S.member n targets ->
            let base = SVar (entry (n ++ "." ++ f))
             in if null rest then base else SProj base rest
      SVar s | Just n <- M.lookup s sub, not (S.member s bs) -> SVar n
      _ -> e

data SpecSt = SpecSt
  { spSeen :: S.Set Name, -- specialized names already generated
    spNew :: [STop], -- generated clones (worklist output)
    spErrs :: [String]
  }

specialize :: Sigs -> Structs -> [STop] -> ([String], [STop])
specialize = specializeSurface Nothing

-- Native compilation already has a verified clone catalogue. Materialize its
-- source clauses for the surface analyses without running another discovery loop.
projectSpecialization :: CloneRecipes -> Sigs -> Structs -> [STop] -> ([String], [STop])
projectSpecialization recipes = specializeSurface (Just recipes)

specializeSurface :: Maybe CloneRecipes -> Sigs -> Structs -> [STop] -> ([String], [STop])
specializeSurface plan sigs structs tops0
  | M.null generics0 = ([],tops0)
  | Just recipes <- plan =
      let projected = [(nm,mkClone f picks nm) | (nm,(f,picks)) <- M.toAscList recipes]
          missing = ["missing checked structure template for " ++ nm | (nm,Nothing) <- projected]
          (tops,st) = rewriteTops (tops0 ++ [t | (_,Just t) <- projected]) (SpecSt (M.keysSet recipes) [] [])
      in (missing ++ spErrs st,tops)
  | otherwise = go 0 tops0 (SpecSt S.empty [] [])
  where
    -- Preconditions have already been inserted before inference. Cloning
    -- a generic record projection must select the same checked function
    -- value held by the record, rather than synthesize a fresh unchecked
    -- call to its original global. Existing direct calls retain their
    -- statically discharged checks. Plain structPass callers that have
    -- not run Precond keep their original entry names.
    entries = S.fromList [n | TBind n _ _ _ <- tops0]
    checkedEntry n = let checked = checkedName n 0
                     in if S.member checked entries then checked else n
    generics0 = genericTable tops0
    -- bodies of generic functions, for cloning
    genBodies =
      M.fromList
        [(n, (ps, g, b)) | TBind n ps g b <- tops0, M.member n generics0]

    go :: Int -> [STop] -> SpecSt -> ([String], [STop])
    go depth tops st
      | depth > 32 = (spErrs st ++ ["specialize: recursion limit (generic call cycle through structs?)"], tops)
      | otherwise =
          let (tops', st') = rewriteTops tops st
           in case spNew st' of
                [] -> (spErrs st', tops')
                new ->
                  let (errs2, tops'') = go (depth + 1) (tops' ++ new) st' {spNew = []}
                   in (errs2, tops'')

    rewriteTops :: [STop] -> SpecSt -> ([STop], SpecSt)
    rewriteTops tops st = foldr top ([], st) tops
      where
        top t (acc, s) = let (t', s') = rwTop t s in (t' : acc, s')
        rwTop t s = case t of
          TBind n ps g b ->
            let bound=S.fromList (concatMap patVars ps)
                guardScope bs gd=case gd of GPat p _->bs `S.union` S.fromList (patVars p);_->bs
                (g', s1) =
                  foldr
                    ( \(bs,gd) (acc, sx) -> case gd of
                        GBool e -> let (e', sx') = rwE bs e sx in (GBool e' : acc, sx')
                        GPat p e -> let (e', sx') = rwE bs e sx in (GPat p e' : acc, sx')
                    )
                    ([], s)
                    (zip (scanl guardScope bound g) g)
                (b', s2) = rwE (foldl' guardScope bound g) b s1
             in (TBind n ps g' b', s2)
          o -> (o, s)

    -- bottom-up rewrite; state-threading version of transformE, spine-aware
    rwE :: S.Set Name -> SExpr -> SpecSt -> (SExpr, SpecSt)
    rwE bound e0 st = case e0 of
      SMark o e -> let (e', s) = rwE bound e st in (SMark o e', s)
      SApp {} -> rwSpine bound e0 st
      SVar {} -> rwSpine bound e0 st -- bare generic ref: 0-arg spine (no rewrite)
      SLam ps b -> let (b', s) = rwE (bound `S.union` S.fromList ps) b st in (SLam ps b', s)
      SBlock stmts fin ->
        let (stmts', s1) = foldr stmt ([], st) (zip (scanl scope bound stmts) stmts)
            (fin', s2) = rwE (foldl' scope bound stmts) fin s1
         in (SBlock stmts' fin', s2)
        where
          scope bs (SBind n _ _)=S.insert n bs
          scope bs (SBindPat p _)=bs `S.union` S.fromList (patVars p)
          scope bs (SUnit _)=bs
          stmt (bs,SBind n ps x) (acc, s) = let (x', s') = rwE (bs `S.union` S.fromList (n:ps)) x s in (SBind n ps x' : acc, s')
          stmt (bs,SBindPat p x) (acc, s) = let (x', s') = rwE bs x s in (SBindPat p x' : acc, s')
          stmt (bs,SUnit x) (acc, s) = let (x', s') = rwE bs x s in (SUnit x' : acc, s')
      SCase sc alts ->
        let (sc', s1) = rwE bound sc st
            (alts', s2) = foldr alt ([], s1) alts
         in (SCase sc' alts', s2)
        where
          alt (p, e) (acc, s) = let (e', s') = rwE (bound `S.union` S.fromList (patVars p)) e s in ((p, e') : acc, s')
      SBin op a b ->
        let (a', s1) = rwE bound a st; (b', s2) = rwE bound b s1 in (SBin op a' b', s2)
      SUnary op a ->
        let (a', s1) = rwE bound a st in (SUnary op a', s1)
      SProj e path -> let (e', s) = rwE bound e st in (SProj e' path, s)
      SRec fs ->
        let (fs', s) = foldr fld ([], st) fs in (SRec fs', s)
        where
          fld (n, e) (acc, s) = let (e', s') = rwE bound e s in ((n, e') : acc, s')
      SUpd m as ->
        let (m', s1) = rwE bound m st
            (as', s2) = foldr fld ([], s1) as
         in (SUpd m' as', s2)
        where
          fld (p, e) (acc, s) = let (e', s') = rwE bound e s in ((p, e') : acc, s')
      STup es -> let (es', s) = list es st in (STup es', s)
      SList es -> let (es', s) = list es st in (SList es', s)
      SStrI segs ->
        let (segs', s) = foldr seg ([], st) segs in (SStrI segs', s)
        where
          seg (SegExpr e) (acc, s) = let (e', s') = rwE bound e s in (SegExpr e' : acc, s')
          seg o (acc, s) = (o : acc, s)
      other -> (other, st)
      where
        list es s0 = foldr (\e (acc, s) -> let (e', s') = rwE bound e s in (e' : acc, s')) ([], s0) es

    -- an application spine `f a1 .. an`: if f is generic and every
    -- sig-annotated position within reach holds a struct literal, check
    -- conformance and monomorphize
    rwSpine :: S.Set Name -> SExpr -> SpecSt -> (SExpr, SpecSt)
    rwSpine bound e st =
      let (h, args) = spineS e
          (args', st1) = foldr (\a (acc, s) -> let (a', s') = rwE bound a s in (a' : acc, s')) ([], st) args
          rebuilt = foldl' SApp h args'
       in case h of
            SVar f
              | f `S.notMember` bound, Just anns <- M.lookup f generics0,
                all (\(i, _) -> i < length args') anns,
                Just chosen <- mapM (\(i, sg) -> (,) i . (,) sg <$> structArg (args' !! i)) anns ->
                  -- chosen :: [(Int, (SigName, StructName))]
                  let cerrs = concatMap (\(_, (sg, sn)) -> callConform f sg sn) chosen
                      picks = [(i, sn) | (i, (_, sn)) <- chosen]
                      nm = specName f picks
                      keep = [a | (i, a) <- zip [0 ..] args', i `notElem` map fst picks]
                      call = foldl' SApp (SVar nm) keep
                   in if not (null cerrs)
                        then (rebuilt, st1 {spErrs = spErrs st1 ++ cerrs})
                        else
                          if S.member nm (spSeen st1)
                            then (call, st1)
                            else if isJust plan then (rebuilt, st1) else case mkClone f picks nm of
                              Nothing -> (rebuilt, st1) -- no body (HAL?) — leave it
                              Just clone ->
                                ( call,
                                  st1
                                    { spSeen = S.insert nm (spSeen st1),
                                      spNew = clone : spNew st1
                                    }
                                )
            _ -> (rebuilt, st1)

    structArg (SVar n) | M.member n structs = Just n
    structArg _ = Nothing

    -- structural row check at the call site: the row IS the sig
    callConform f sg sn = case (M.lookup sg sigs, M.lookup sn structs) of
      (Nothing, _) -> ["call of " ++ f ++ ": unknown sig " ++ sg]
      (_, Nothing) -> []
      (Just row0, Just (_, fields)) -> let row = map fst row0 in case row \\ fields of
        [] -> []
        missing ->
          [ "call of " ++ f ++ " with struct " ++ sn
              ++ ": does not satisfy " ++ sg
              ++ " (missing " ++ intercalate ", " missing ++ ")"
          ]

    -- clone f's body with sig params at `picks` positions dropped and
    -- substituted by their struct
    mkClone :: Name -> [(Int, Name)] -> Name -> Maybe STop
    mkClone f picks nm = do
      (ps, g, b) <- M.lookup f genBodies
      let pickM = M.fromList picks
          sub =
            M.fromList
              [ (v, sn)
                | (i, PSig v _) <- zip [0 ..] ps,
                  Just sn <- [M.lookup i pickM]
              ]
          ps' = [p | (i, p) <- zip [0 ..] ps, not (M.member i pickM)]
          rep = substStructWith checkedEntry sub
      pure (TBind nm ps' (map (mapGuardE rep) g) (rep b))

spineS :: SExpr -> (SExpr, [SExpr])
spineS = go []
  where
    go acc (SApp a b) = go (b : acc) a
    go acc h = (h, acc)

-- after specialization, remaining sig annotations erase to plain params:
-- the first-class record flows in at runtime (shape-dispatched projection)
erasePSig :: [STop] -> [STop]
erasePSig = map top
  where
    top (TBind n ps g b) = TBind n (map ep ps) g b
    top (TSigDef _ _) = TSkip -- consumed by the tables; nothing downstream
    top t = t
    ep (PSig n _) = PVar n
    ep (PCon c ps) = PCon c (map ep ps)
    ep (PTup ps) = PTup (map ep ps)
    ep p = p
