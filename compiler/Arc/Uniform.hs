-- Keep a tagged-word entry for ARC exports and a private raw worker for
-- checked internal calls. Explicit --raw units never run this transform.
module Arc.Uniform (entries, entriesWithLayouts, entriesWithConstructors, prepareBodies, descriptorTid, convert, convertChecked) where
import Data.Functor.Identity (Identity(..))
import Core.Syntax
import Representation.Types
import Control.Monad (unless)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Map.Lazy as Lazy
import qualified Data.Set as S

entries :: S.Set String -> M.Map String CallSignature -> Prog ->
  Either String (M.Map String CallSignature, Prog)
entries=entriesWithLayouts M.empty

-- A compiler-private chain must not collide with List Word under rollback.
descriptorTid :: Int
descriptorTid=0x1fff0001

entriesWithLayouts :: LayoutTable -> S.Set String -> M.Map String CallSignature -> Prog ->
  Either String (M.Map String CallSignature, Prog)
entriesWithLayouts layouts = entriesWithConstructors layouts M.empty

-- Only source definitions are rewritten. Public wrappers already target
-- their private worker and carry their own boundary conversions.
entriesWithConstructors :: LayoutTable -> M.Map Name (Int,Int,Int) -> S.Set Name ->
  M.Map Name CallSignature -> Prog -> Either String (M.Map Name CallSignature, Prog)
entriesWithConstructors layouts constructors pinned declarations input
  | M.null selected=Right (declarations,prepareBodies constructors M.empty input)
  | otherwise=do
      mapM_ (\n->unless (M.notMember (worker n) input)
        (Left ("uniform boundary: reserved worker collision at "++n))) (M.keys selected)
      let workers=M.mapWithKey (\n _ -> worker n) selected
          renamed=prepareBodies constructors workers input
          signatures=M.mapKeys (\n -> M.findWithDefault n n workers) declarations
          wrappers=M.mapWithKey wrapper selected
          public=M.map (\sc->let (ps,r)=signatureParts sc in ClosedSignature (map uniform ps) (uniform r)) selected
      pure (public `M.union` signatures, wrappers `M.union` renamed)
  where
    selected=M.filterWithKey (\n sc->S.member n pinned && n `notElem` ["main","machineInterrupt"]
      && M.member n input && let (ps,r)=signatureParts sc in all known (r:ps) && any adapted (r:ps)) declarations
    closures=Lazy.mapWithKey (\key _ -> reachableLayouts layouts key) layouts
    closure key=M.findWithDefault (M.singleton key Nothing) key closures
    known Nothing=False
    known (Just (LayoutRep key))=all (maybe False fieldsKnown) (closure key)
    known _=True
    fieldsKnown def=all (all isJust) (snd (layoutParts def))
    raw (Just (ScalarRep k))=k/=Managed
    raw _=False
    adapted (Just LayoutRep {})=True
    adapted rep=raw rep
    uniform rep | adapted rep=Just UniformRep
                | otherwise=rep
    worker n="$uniform.raw."++n
    call n=foldl CApp (CVar n)
    adapt direction rep value=case rep of
      Just r | adapted rep->convertWith False layouts closure direction r value
      _->value
    wrapper n sc=
      let (ps,r)=signatureParts sc
          names=["$uniform.arg."++show i | i<-[0..length ps-1]]
          args=zipWith (adapt "unbox") ps (map CVar names)
      in (names,adapt "box" r (call (worker n) args))

-- Resolve exported globals and expose saturated constructor stubs in one
-- lexical walk. A constructor call uses the original symbol for admission.
prepareBodies :: M.Map Name (Int,Int,Int) -> M.Map Name Name -> Prog -> Prog
prepareBodies constructors workers input
  | M.null constructors && M.null workers = input
  | otherwise = M.fromList [(rename n,(ps,walk (S.fromList ps) b)) | (n,(ps,b)) <- M.toList input]
  where
    rename n = M.findWithDefault n n workers
    walk bound expr = case expr of
      CVar n | S.notMember n bound -> CVar (rename n)
      CApp {} | not (M.null constructors), (CVar n,args) <- spineOf expr,
                S.notMember n bound, Just (tid,v,arity) <- M.lookup n constructors,
                length args == arity -> CMk tid v (map (walk bound) args)
      _ -> runIdentity (traverseCoreChildren (\ns -> Identity . walk (foldr S.insert bound ns)) expr)

-- Keep missing definitions in the closure so entry admission can decline
-- incomplete layouts. Each reachable key, including a recursive one, is
-- expanded once. Map order is the descriptor format's stable key order.
reachableLayouts :: LayoutTable -> String -> M.Map String (Maybe LayoutDef)
reachableLayouts table root = go M.empty [root]
  where
    go seen [] = seen
    go seen (key:rest)
      | M.member key seen = go seen rest
      | otherwise =
          let def = M.lookup key table
           in go (M.insert key def seen) (maybe rest ((++ rest) . layoutReferences) def)

-- Physical conversions shared by public wrappers and generic call edges.
-- The caller supplies complete field evidence before graph serialization.
convert :: LayoutTable -> String -> Rep -> Core -> Core
convert layouts=convertWith False layouts (reachableLayouts layouts)

-- A value extracted from a uniform slot has no concrete representation
-- evidence. Check even managed leaves and non-copying aggregate subgraphs.
convertChecked :: LayoutTable -> String -> Rep -> Core -> Core
convertChecked layouts=convertWith True layouts (reachableLayouts layouts)

convertWith checked layouts closureFor direction rep value=adapt rep value
  where
    validating=checked && direction=="unbox"
    call n=foldl CApp (CVar n)
    suffix k=case k of RawWord->"Word";RawAddr->"Addr";RawF64->"F64";RawF32->"F32";Managed->"Managed"
    adapt rep value=case rep of
      ScalarRep k | k/=Managed->call ("$uniform."++direction++suffix k) [value]
      ScalarRep Managed | validating->call "$uniform.unboxTagged" [value]
      TextRep | validating->call "$uniform.unboxText" [value]
      DataRep tid | validating->call "$uniform.unboxData" [value,CInt (toInteger tid)]
      LayoutRep key ->
        let closure = M.mapWithKey requireDef (closureFor key)
         in if validating || any needs closure
              then let (plan,descriptors)=graph key closure
                    in call ("$uniform."++direction++"Aggregate") [value,CStr plan,descriptors]
              else call ("$uniform."++direction++"Managed") [value]
      UniformRep->value
      _->call ("$uniform."++direction++"Managed") [value]
    requireDef key Nothing = error ("uniform boundary: missing layout "++key)
    requireDef _ (Just def) = def
    needs ScalarLayoutDef {} = True
    needs (LayoutDef _ vs) = or [k /= Managed | fs <- M.elems vs, Just (ScalarRep k) <- fs]
    graph root closure=
      let keys=M.keys closure
          scalar=any ((/=Nothing) . scalarLayout) closure
          strict=validating || scalar
          base=if strict then 9 else 5
          indices=M.fromList (zip keys [base..])
          ref (Just (LayoutRep key))=indices M.! key
          ref (Just (ScalarRep k))=case k of Managed->if strict then 5 else 0;RawWord->1;RawAddr->2;RawF64->3;RawF32->4
          ref (Just TextRep) | strict=6
          ref (Just (DataRep 1)) | strict=7
          ref (Just (DataRep 0)) | strict=8
          ref _=0
          variants=[(tid,scalarLayout def/=Nothing,M.toAscList vs) | key<-keys,let def=closure M.! key,let (tid,vs)=layoutParts def]
          numbers=indices M.! root:length keys:concat
            [[tid]++[if immediate then 1 else 0 | scalar]++[length vs]++concat [v:length fs:map ref fs | (v,fs)<-vs] | (tid,immediate,vs)<-variants]
          strings=[CStr [case rep of Just (ScalarRep k)->kindTag k;Just (LayoutRep key)->either (const '?') kindTag (layoutKind layouts key);_->'t' | rep<-fs] | (_,_,vs)<-variants,(_,fs)<-vs]
          descriptors=foldr (\s rest->CMk descriptorTid 1 [s,rest]) (CMk descriptorTid 0 []) strings
      in ((if scalar then "U3 " else if validating then "U2 " else "U1 ")++unwords (map show numbers),descriptors)
