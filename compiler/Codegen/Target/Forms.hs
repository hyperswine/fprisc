{-# OPTIONS_GHC -Werror=incomplete-patterns #-}
-- Shared operand and protocol checks. ISA form checkers retain responsibility
-- for their own operation/flag vocabulary and register-file authority.
module Codegen.Target.Forms
  (matches,register,immediate,index,symbol,label,frame,fixed,arguments,
   commonShape,CallForm(..),callMetadata) where
import qualified Codegen.Calling as Calling
import qualified Codegen.Protocol as Protocol
import Codegen.Selected
import qualified Codegen.Opcode as O

matches :: [a -> Bool] -> [a] -> Bool
matches ps xs=length ps==length xs && and (zipWith ($) ps xs)

register :: RegisterFile -> RegClass -> Operand -> Bool
register rf cls operand=case operand of
  OV _ (Any k)->k==cls
  OV _ (Fix p)->rfClassOf rf p==Just cls
  OP p->rfClassOf rf p==Just cls
  _->False

immediate :: Operand -> Bool
immediate (OI _)=True;immediate _=False

index :: Integer -> Integer -> Operand -> Bool
index lo hi (OI n)=n>=lo && n<=hi;index _ _ _=False

symbol :: Operand -> Bool
symbol (OAddr a)=not (null (addressName a));symbol _=False

label :: Operand -> Bool
label (OL _)=True;label _=False

frame :: Operand -> Bool
frame (OF _ 0)=True;frame _=False

fixed :: Phys -> Operand -> Bool
fixed wanted (OV _ (Fix actual))=wanted==actual
fixed wanted (OP actual)=wanted==actual
fixed _ _=False

arguments :: [Phys] -> [Operand] -> Bool
arguments bank args=length args<=length bank && and (zipWith fixed bank args)

commonShape :: Calling.ABI -> (Operand -> Bool) -> O.CommonOp -> [Operand] -> [Operand] -> Bool
commonShape abi word op ds us=case op of
  O.EntryCheckTick->entry
  O.EntryCheck->entry
  O.EntryTick->entry
  O.EntryStatic->abi==Calling.RiscV && null ds && null us
  O.TickN->null ds && matches [immediate] us
  O.TailJump->null ds && case us of OCode _:args->arguments bank args;_->False
  O.JumpLoop->null ds && matches [label] us
  O.LoadSpill->matches [word] ds && matches [immediate] us
  O.StoreSpill->null ds && matches [word,immediate] us
  O.Params->parameterWords ds && null us
  O.LoadCell->abi==Calling.X86_64 && matches [word] ds && matches [cell] us
  O.StoreCell->abi==Calling.X86_64 && null ds && matches [word,cell] us
  O.SavesHere->False -- an internal shrink-wrap marker, removed before emission
  O.BumpAlloc->matches [word] ds && matches [immediate] us -- the cell, its raw size
  where
    bank=Calling.argumentRegisters abi
    -- x64 admits word operands before register allocation. A64 and RV
    -- require the ABI argument registers at this stage.
    parameterWords xs | abi==Calling.X86_64 = length xs<=length bank && all word xs
                      | otherwise = arguments bank xs
    entry=ds==us && parameterWords ds
    cell (OC _)=True
    cell _=False

data CallForm=DirectCall | ApplyCall | PanicCall | NoCall deriving (Eq,Show)

-- Ordinary ISA call/return constructors are interpreted by the caller. Shared
-- protocol metadata is checked here, including the order of runtime events.
callMetadata :: O.Opcode -> CallForm -> [Operand] -> [Call] -> Bool
callMetadata opcode form us cs=case Protocol.embedded opcode of
  Just protocol->cs==Protocol.protocolCalls protocol || Just cs==Protocol.keptCalls protocol -- the second only on x86-64 (Protocol.checkProtocols)
  Nothing->case opcode of
    O.Common O.TailJump->target
    _ ->case form of DirectCall->target;ApplyCall->False;PanicCall->False;NoCall->null cs
  where target=case (us,cs) of (OCode name:_,[c])->callTarget c==name;_->False
