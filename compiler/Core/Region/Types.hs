-- Copyability/boundedness over checked types and constructor schemes. No
-- source AST conversion or type inference belongs in a region consumer.
module Core.Region.Types (ValueModel,valueModel,copyable,copyableWithFunctions,bounded) where
import Core.Typed.Syntax (TypeContext(..))
import Type.Syntax
import Control.Monad (unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Variant=Variant [Int] [Type] deriving Eq
data ValueModel=ValueModel (S.Set String) (M.Map String [Variant]) deriving Eq

valueModel :: TypeContext -> Either String ValueModel
valueModel (TypeContext linears schemas)=do
  entries<-mapM variant (M.toList schemas)
  let model=M.fromListWith (++) [entry | Just entry<-entries]
  mapM_ (\vs->unless (length (S.fromList [length ps | Variant ps _<-vs])==1)
    (Left "region types: inconsistent nominal constructor arity")) (M.elems model)
  pure (ValueModel (S.fromList linears) model)
  where
    variant (name,Forall _ _ ty)=
      let (fields,result)=arrows ty
      in case spine result of
        (TC owner,args)->do
          ps<-mapM (\t->case t of TV n->Right n;_->Left ("region types: nonparametric constructor "++name)) args
          unless (length ps==S.size (S.fromList ps)) (Left ("region types: repeated constructor parameter "++name))
          pure (Just (owner,[Variant ps fields]))
        _->pure Nothing -- tuples and record aliases are structural types
    arrows (TFn a b)=let (as,r)=arrows b in (a:as,r)
    arrows t=([],t)

copyable,copyableWithFunctions,bounded :: ValueModel -> Type -> Bool
copyable=property False False
bounded=property True False
-- A pure loop's copy-out state may also hold functions inside its data (a
-- std/sortedmap value carries its comparator), as a function-typed loop parameter
-- already may: the runtime copies a closure with its captures, an owned
-- Vector among them by its move-or-copy rule.  A receive turn keeps the
-- first-order rule.
copyableWithFunctions=property False True

property :: Bool -> Bool -> ValueModel -> Type -> Bool
property finite functions (ValueModel linears declarations)=check S.empty
  where
    check seen ty=case ty of
      TTupT ts->all (check seen) ts
      TRec row->checkRow seen row
      -- Evidence describes one fixed element type throughout the activation;
      -- it is a compiler-generated immutable layout descriptor.
      TLayout _->True
      TFn _ _->functions
      _->case spine ty of
        (TC n,as)
          | n `elem` ["Int","Bool","Unit","I64","Word","F64","I32"]->null as
          | n=="String"->not finite && null as
          | n=="VectorLin"->length as==1 -- the existing move/copy-by-handle rule
          -- a MapLin is a vec_t too (runtime/vec.c, VR_MAP): its handle has
          -- one holder (it is linear), and the copier moves or copies it by
          -- the Vector rule, its keys and values with it
          | n=="MapLin"->length as==2 && all (check seen) as
          | n=="List"->not finite && length as==1 && all (check seen) as
          | n=="Result"->length as==2 && all (check seen) as
          | n `S.member` linears->False
          | Just variants<-M.lookup n declarations,
            all (\(Variant ps _)->length ps==length as) variants,
            all (check seen) as->
              if n `S.member` seen then not finite else
                all (\(Variant ps fields)->all (check (S.insert n seen) . substitute (M.fromList (zip ps as))) fields) variants
        _->False
    checkRow _ RNil=True
    checkRow seen (RExt _ t rest)=check seen t && checkRow seen rest
    checkRow _ _=False
    -- Substitute constructor parameters once. Substitution images belong to
    -- the caller and must not be substituted again through coincident IDs.
    substitute env t=case t of
      TV v->M.findWithDefault t v env
      TAp a b->TAp (substitute env a) (substitute env b)
      TFn a b->TFn (substitute env a) (substitute env b)
      TTupT xs->TTupT (map (substitute env) xs)
      TLayout x->TLayout (substitute env x)
      TRec r->TRec (row env r)
      _->t
    row env (RExt n t rest)=RExt n (substitute env t) (row env rest)
    row _ r=r

spine :: Type -> (Type,[Type])
spine=go [] where go as (TAp f a)=go (a:as) f;go as h=(h,as)
