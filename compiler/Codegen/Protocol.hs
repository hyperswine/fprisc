{-# OPTIONS_GHC -Werror=incomplete-patterns #-}
-- Existing embedded runtime protocols. One owner supplies and checks their
-- effects; target renderers retain the actual instruction sequences.
module Codegen.Protocol (Embedded(..),EntryChecks(..),planBlockEntry,entryInstruction,countedTickInstruction,entryOpcode,splitEntryChecks,chargesFuel,embedded,protocolCalls,protocolFlags,protocolControl,selectProtocol,keepingEntryWith,keptCalls,checkProtocols) where
import qualified Codegen.IR as IR
import Codegen.Placement (EntryChecks(..), entryChecks, checkOps)
import Codegen.Policy (Policy(..))
import Codegen.Selected
import Codegen.Call
import Codegen.Calling (ABI(..),argumentRegisters,resultRegister,callerClobbers)
import qualified Codegen.Opcode as O
import qualified Codegen.Opcode.A64 as A
import qualified Codegen.Opcode.RV as R
import Control.Monad (unless,forM_,when)
import Data.List (sort,stripPrefix)

-- Only the obligations inserted for this entry belong to its prologue.
-- Adjacent inlined calls can have additional ticks at the same position.
planBlockEntry :: Policy -> Bool -> [IR.Instr] -> Either String (Maybe EntryChecks, [IR.Instr])
planBlockEntry policy isEntry instructions = do
  let checks = if isEntry then entryChecks policy else Nothing
      required = maybe [] checkOps checks
  body <- maybe (Left "entry disagrees with the profile stack/fuel obligations") Right
            (stripPrefix (map (IR.Instr Nothing) required) instructions)
  forM_ body $ \(IR.Instr _ op) -> case op of
    IR.OStackCheck -> Left "misplaced stack check"
    IR.OSafepoint -> requireFuel
    IR.OSafepointN _ -> requireFuel
    _ -> Right ()
  pure (checks, body)
  where requireFuel = unless (polFuel policy) (Left "a no-fuel profile contains a safepoint")

entryInstruction :: ABI -> EntryChecks -> Label -> SInstr
entryInstruction abi checks = labeledProtocol abi (entryOpcode checks) []

countedTickInstruction :: ABI -> Int -> Label -> SInstr
countedTickInstruction abi n = labeledProtocol abi O.TickN [OI (fromIntegral n)]

labeledProtocol :: ABI -> O.CommonOp -> [Operand] -> Label -> SInstr
labeledProtocol abi op uses label = selectProtocol abi
  ((plainOpcode (O.Common op) [] uses) {siAnnotation = EntryLabels label})

entryOpcode :: EntryChecks -> O.CommonOp
entryOpcode checks=case checks of StackAndFuel->O.EntryCheckTick;StackOnly->O.EntryCheck;FuelOnly->O.EntryTick

-- Separate the once-per-frame stack obligation from the fuel obligation
-- incurred on each entry. Preserve forwarded registers, labels and the
-- chosen stack-growth wrapper when splitting an allocated entry.
splitEntryChecks :: SInstr -> Maybe ([SInstr], [SInstr])
splitEntryChecks instr = case embedded (siOpcode instr) of
  Just (Entry StackAndFuel) -> Just ([stack], [fuel])
  Just (Entry StackOnly) -> Just ([instr], [])
  Just (Entry FuelOnly) -> Just ([], [instr])
  _ -> Nothing
  where
    stack = instr {siOpcode = O.Common (entryOpcode StackOnly),
                   siCalls = filter (not . callSafepoint) (siCalls instr)}
    fuel = instr {siOpcode = O.Common (entryOpcode FuelOnly),
                  siCalls = protocolCalls (Entry FuelOnly), siClobbers = []}

-- BumpAllocate: the inline bump allocation (docs/2026-11-03-INLINE-BUMP-ALLOC.md),
-- whose refill calls fpr_alloc through the unit's register-saving wrapper
data Embedded = Entry EntryChecks | CountedTick | StaticEntry | Apply | Panic | PushArgument | BumpAllocate deriving (Eq,Ord,Show)
embedded :: O.Opcode -> Maybe Embedded
embedded opcode=case opcode of
  O.Common op->case op of
    O.EntryCheckTick->Just (Entry StackAndFuel)
    O.EntryCheck->Just (Entry StackOnly)
    O.EntryTick->Just (Entry FuelOnly)
    O.TickN->Just CountedTick
    O.EntryStatic->Just StaticEntry
    O.BumpAlloc->Just BumpAllocate
    _->Nothing
  O.X64 O.ApplyN->Just Apply;O.X64 O.Panic->Just Panic;O.X64 O.Push->Just PushArgument
  O.A64 A.ApplyN->Just Apply;O.A64 A.Panic->Just Panic;O.A64 A.Push->Just PushArgument
  O.RV R.ApplyN->Just Apply;O.RV R.Panic->Just Panic;O.RV R.Push->Just PushArgument
  _->Nothing
protocolCalls :: Embedded -> [Call]
protocolCalls protocol=map runtimeEvent $ case protocol of
  Entry StackAndFuel->[GrowStackEntry,FuelEntry]
  Entry StackOnly->[GrowStackEntry]
  Entry FuelOnly->[FuelSaveEntry]
  CountedTick->[FuelSaveEntry]
  Apply->[ApplyEntry]
  Panic->[PanicEntry]
  StaticEntry->[]
  PushArgument->[]
  BumpAllocate->[AllocSaveEntry]

-- C9 stage 1 (x86-64): the entry check's slow path through a unit-local
-- wrapper that saves every allocatable caller-saved register around
-- fpr_stack_grow (fpr_stack_grow_local), next to the tick's
-- fpr_fuel_save_local. Nothing allocatable is clobbered, so the
-- parameters need no fixed registers or parking slots through the entry.
keptCalls :: Embedded -> Maybe [Call]
keptCalls protocol=map runtimeEvent <$> case protocol of
  Entry StackAndFuel->Just [GrowStackSaveEntry,FuelSaveEntry]
  Entry StackOnly->Just [GrowStackSaveEntry]
  _->Nothing
-- C9 stage 2 (lean): a kept fuel-only tick (hart read into r10, the
-- subtraction, the wrapper that pushes and pops rax..r11) never writes rax,
-- so with lean set it does not claim it: a value may stay in rax across
-- the loop's tick. The stack check's grow call does return in rax.
keepingEntryWith :: Bool -> ABI -> SInstr -> SInstr
keepingEntryWith lean X86_64 instr
  | Just protocol<-embedded (siOpcode instr),Just calls<-keptCalls protocol=
      instr {siDefs=[],siUses=[],siClobbers=[],siCalls=calls}
  | Just protocol<-embedded (siOpcode instr),lean && leanTick protocol=
      instr {siImplicitDefs=filter (/=Phys "rax") (siImplicitDefs instr)}
keepingEntryWith _ _ instr=instr
leanTick :: Embedded -> Bool
leanTick protocol=protocol `elem` [Entry FuelOnly,CountedTick]

chargesFuel :: Embedded -> Bool
chargesFuel protocol=protocol==Entry StackAndFuel || leanTick protocol

-- Definitions on forwarded entry pseudos are preserved around their slow
-- calls. A result definition is likewise not a clobbered value.
selectProtocol :: ABI -> SInstr -> SInstr
selectProtocol abi instr=case embedded (siOpcode instr) of
  Nothing->instr
  Just protocol->instr
    {siImplicitDefs=implicitDefs abi protocol,siImplicitUses=implicitUses abi protocol,
     siClobbers=clobbers abi protocol (siDefs instr),siFlags=protocolFlags abi protocol,
     siControl=protocolControl protocol,siCalls=protocolCalls protocol}

entry :: Embedded -> Bool
entry (Entry _) = True
entry protocol = protocol == CountedTick
implicitDefs :: ABI -> Embedded -> [Phys]
implicitDefs abi protocol=map Phys $ case protocol of
  StaticEntry->[]
  PushArgument->case abi of X86_64->["rsp"];_->["sp"]
  Apply->case abi of AArch64->["x1","x2","sp"];X86_64->["rdi","rsi","rdx","rsp"];RiscV->["a1","a2","sp","t6"]
  Panic->case abi of AArch64->["x0"];X86_64->["rdi","rsp"];RiscV->["a0"]
  -- the hart's slab, a scratch word, and the wrapper's size/cell register
  BumpAllocate->case abi of AArch64->["x16","x17"];X86_64->["r10","r11","rsp"];RiscV->["t3","t4","t5"]
  _->case abi of AArch64->["x9","x10","x11","sp"];X86_64->["r10","r11","rax","rsp"];RiscV->["t3","t4","t5","sp"]
implicitUses :: ABI -> Embedded -> [Phys]
implicitUses abi protocol
  | entry protocol || protocol==BumpAllocate=case abi of AArch64->[Phys "x28"];RiscV->[Phys "tp"];X86_64->[]
  | otherwise=[]
protocolFlags :: ABI -> Embedded -> Flags
protocolFlags abi protocol
  | abi/=RiscV && (entry protocol || protocol `elem` [Apply,BumpAllocate])=FlagsDef
  | otherwise=FlagsNone
protocolControl :: Embedded -> Control
protocolControl Panic=Return
protocolControl _=Next
physical :: Operand -> Maybe Phys
physical (OV _ (Fix p))=Just p
physical (OP p)=Just p
physical _=Nothing
clobbers :: ABI -> Embedded -> [Operand] -> [Phys]
clobbers abi protocol defs
  | protocol `elem` [StaticEntry,PushArgument]=[]
  -- a tick's slow path goes through the unit's register-saving wrapper
  -- (fpr_fuel_save_local): nothing allocatable is clobbered
  | leanTick protocol=[]
  -- so does the inline bump's refill (fpr_alloc_save_local)
  | protocol==BumpAllocate=[]
  | otherwise=filter (`notElem` [p | d<-defs,Just p<-[physical d]]) (callerClobbers abi)

checkProtocols :: ABI -> String -> [Item] -> Either String ()
checkProtocols abi owner items=do
  checkPackets owner items
  forM_ [(i,p) | I i<-items,Just p<-[embedded (siOpcode i)]] $ \(i,protocol)->do
      let bad why=Left ("selected runtime protocol "++owner++" "++siOp i++": "++why)
          require why yes=unless yes (bad why)
          fixed p operand=physical operand==Just p
          params ds=length ds<=length (argumentRegisters abi) && and (zipWith fixed (argumentRegisters abi) ds)
          shape=case protocol of
            PushArgument->null (siDefs i) && case siUses i of [OV _ _]->True;[OP _]->True;_->False
            StaticEntry->abi==RiscV && null (siDefs i) && null (siUses i)
            Apply->case (siDefs i,siUses i) of ([d],[OI n])->fixed (resultRegister abi) d && n>=1;_->False
            Panic->null (siDefs i) && case siUses i of [OAddr (StaticObject _)]->True;_->False
            CountedTick->null (siDefs i) && case siUses i of [OI n]->n>=1;_->False
            BumpAllocate->case (siDefs i,siUses i) of ([OV _ _],[OI n])->n>=8;([OP _],[OI n])->n>=8;_->False
            _->siDefs i==siUses i && params (siDefs i)
      let kept=abi==X86_64 && keptCalls protocol==Just (siCalls i)
      require "operand/target contract mismatch" (if kept then null (siDefs i) && null (siUses i) else shape)
      require "runtime event contract mismatch" (kept || siCalls i==protocolCalls protocol)
      let defsOk=sort (siImplicitDefs i)==sort (implicitDefs abi protocol)
            || (abi==X86_64 && leanTick protocol && sort (siImplicitDefs i)==sort (filter (/=Phys "rax") (implicitDefs abi protocol)))
      require "implicit register contract mismatch" (defsOk && sort (siImplicitUses i)==sort (implicitUses abi protocol))
      require "caller clobber contract mismatch" (if kept then null (siClobbers i) else sort (siClobbers i)==sort (clobbers abi protocol (siDefs i)))
      require "flag/control contract mismatch" (siFlags i==protocolFlags abi protocol && siControl i==protocolControl protocol)

-- Apply consumes the head plus every argument, each in a 16-byte cell. The
-- selector evaluates them first; allocation may insert neutral register/slot
-- transfers, but no call or control boundary may split the staged packet.
checkPackets :: String -> [Item] -> Either String ()
checkPackets owner=go 0
  where
    require why yes=unless yes (Left ("selected runtime protocol "++owner++": argument packet "++why))
    go pending []=require "is unterminated" (pending==0)
    go pending (ILabel _:rest)=require "crosses a label" (pending==0) >> go 0 rest
    go pending (I i:rest)=case embedded (siOpcode i) of
      Just PushArgument->go (pending+1) rest
      Just Apply->do
        require "does not match the apply count" (case siUses i of [OI n]->pending==n+1;_->False)
        go 0 rest
      _->do
        when (not (null (siCalls i)) || siControl i/=Next) (require "crosses a call/control boundary" (pending==0))
        go pending rest
