-- The selected-instruction vocabulary of M2 (docs/2026-10-21-TYPED-IR-M2-A64.md):
-- the constraint model carries x86-64's needs from its first commit, so
-- these shapes are written in it here, before any x86-64 selection exists:
-- tied two-address arithmetic, the fixed division registers, the shift
-- count in %rcx, the %rax result against the %rdi first argument at a
-- call, the call-alignment pseudo and the a6/a7 TLS argument cells.  The
-- validity rules refuse each malformation by name, conservative placement
-- honours the constraints, the bound analysis finds the missing safepoint,
-- and the AArch64 pipeline runs end to end on a hand-written function.
-- Run: cabal exec -- runghc -w -icompiler tests/SelectedIR.hs
import qualified Codegen.Calling as Calling
import qualified Codegen.Protocol as Protocol
import Codegen.Bounds
import Codegen.Frame
import Codegen.IR
import Codegen.Allocate
import Codegen.Policy (m2Policy, StackPolicy (..), Policy (..), Profile (..))
import Codegen.Target.Common (shallowEntry, noTune, shrinkWrap)
import qualified Codegen.Opcode as Opcode
import qualified Codegen.Opcode.A64 as AOp
import qualified Codegen.Opcode.RV as ROp
import qualified Codegen.Target.A64.Forms as AForms
import qualified Codegen.Target.RV.Forms as RForms
import Codegen.Target.X64.Forms (checkForms)
import qualified Codegen.Call as Call
import Codegen.Selected
import qualified Codegen.Annotation as Annotation
import qualified Codegen.Target.X64 as X64
import Codegen.Target.A64
import qualified Codegen.Target.RV as RV
import Control.Monad (unless, forM_)
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

check :: String -> Bool -> IO ()
check name yes = unless yes (error ("FAIL: " ++ name))

refused :: String -> String -> Either String a -> IO ()
refused name needle r = case r of
  Left msg | needle `isInfixOf` msg -> pure ()
  Left msg -> error ("FAIL: " ++ name ++ ": refused for another reason: " ++ msg)
  Right _ -> error ("FAIL: " ++ name ++ ": accepted")

-- the x86-64 register file as a backend would declare it
x64 :: RegisterFile
x64 = RegisterFile classOf [Phys "rsp", Phys "rbp"]
  where
    gprs = ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp"] ++ ["r" ++ show n | n <- [8 .. 15 :: Int]]
    classOf (Phys r)
      | r `elem` gprs = Just GPR
      | "xmm" `isPrefixOf` r = Just FPR
      | otherwise = Nothing

r :: String -> Phys
r = Phys

v :: Int -> VReg
v = VReg

gpr :: Int -> Operand
gpr n = OV (v n) (Any GPR)

sysvClobbers :: [Phys]
sysvClobbers = map r ["rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11"]

fn :: [Item] -> SFn
fn = SFn "probe" [v 0, v 1]

-- two-address arithmetic: the destination is the first use's register
tiedAdd :: SInstr
tiedAdd = (plain "addq" [OV (v 2) (Tied 0)] [gpr 0, gpr 1]) {siFlags = FlagsDef}

-- idivq: the dividend in rax (rdx holds its sign extension), the quotient
-- in rax and the remainder in rdx, the divisor anywhere else
idiv :: SInstr
idiv = (plain "idivq" [OV (v 3) (Fix (r "rax")), OV (v 4) (Fix (r "rdx"))] [OV (v 0) (Fix (r "rax")), gpr 1])
  {siImplicitUses = [r "rdx"], siFlags = FlagsDef}

-- shlq %cl, %reg: the count in rcx, the value tied
shl :: SInstr
shl = (plain "shlq" [OV (v 5) (Tied 0)] [gpr 0, OV (v 1) (Fix (r "rcx"))]) {siFlags = FlagsDef}

-- a generated call: first argument in rdi, result in rax, the SysV
-- caller-saved set destroyed, the callee's entry ticks
callF :: SInstr
callF = (plain "call" [OV (v 6) (Fix (r "rax"))] [OCode (CodeSymbol "fpr_fn_f"), OV (v 0) (Fix (r "rdi")), OV (v 1) (Fix (r "rsi"))])
  {siClobbers = sysvClobbers, siFlags = FlagsDef, siCalls = [Call (CodeSymbol "fpr_fn_f") (CalleeEntry Calling.TicksFuel)]}

-- the stack alignment around a call and the a6/a7 cells of a wide call
align :: SInstr
align = (plain "x64.callalign" [] []) {siImplicitDefs = [r "rsp"]}

storeA6 :: SInstr
storeA6 = plain "x64.store.cell" [] [gpr 0, OC Calling.Argument7]

main :: IO ()
main = do
  let header = Label "float.loop"
      alias = Label "float.loop.alias"
      exitLabel = Label "float.exit"
      branch targets = I ((plain "branch" [] []) {siControl=CondTo targets})
      readFloat = plainOpcode (Opcode.X64 (Opcode.FloatTest Opcode.WordBits Opcode.Float64)) []
                    [OV (VReg 0) (Any GPR),OV (VReg 0) (Any GPR)]
      loop target = SFn "float.loop" [VReg 0]
        [branch [target],ILabel header,ILabel alias,I readFloat,branch [header],ILabel exitLabel]
      hoist = X64.hoistFloatParams (==siOpcode readFloat)
      valid = loop exitLabel
      unsafeEntry = loop alias
      (hoisted,temps) = hoist valid
  check "float loop copies precede header aliases and dominate their uses"
    (temps == S.singleton (VReg 1) && case sfBody hoisted of
      _:I copy:ILabel h:ILabel a:I use:_ ->
        siUses copy == [OV (VReg 0) (Any GPR)] && h==header && a==alias &&
        siUses use == replicate 2 (OV (VReg 1) (Any GPR))
      _ -> False)
  check "conditional transfer from the preceding block can bypass header copies"
    (hoist unsafeEntry == (unsafeEntry,S.empty))
  nativeProtocols
  callingContracts
  let nativeTick=Protocol.selectProtocol Calling.X86_64 ((plainOpcode (Opcode.Common Opcode.EntryTick) [] [])
        {siAnnotation=EntryLabels (Label "annotation-entry"),siFlags=FlagsDef,
         siCalls=[Call.runtimeEvent Call.FuelEntry]})
      annotations=Annotation.checkAnnotations Annotation.AlwaysRestores "annotation-test"
      save=(plainOpcode (Opcode.A64 AOp.Save) [] []) {siAnnotation=SaveGroup 0}
      move=(plainOpcode (Opcode.A64 AOp.Move) [OP (Phys "x19")] [OP (Phys "x0")])
        {siAllocation=Just RegisterCopy}
      reload=(plainOpcode (Opcode.A64 AOp.FrameLoad) [OP (Phys "x19")] [OF (FrameRef 0) 0])
        {siAllocation=Just Reload}
  check "typed entry labels and allocator events satisfy native contracts"
    (checkForms "annotation-test" [I nativeTick]==Right ()
      && AForms.checkForms a64RegisterFile "annotation-test" [I move,I reload,I save]==Right ())
  refused "entry labels are required by native entry expansion" "annotation does not match"
    (checkForms "annotation-test" [I nativeTick {siAnnotation=NoAnnotation}])
  refused "entry labels cannot annotate ordinary computation" "annotation does not match"
    (AForms.checkForms a64RegisterFile "annotation-test" [I move {siAnnotation=EntryLabels (Label "copy")}])
  refused "implicit entry labels cannot capture a local block label" "captures or duplicates"
    (annotations [I nativeTick,ILabel (Label "annotation-entry_fuel")])
  refused "entry expansions cannot share a fuel label" "captures or duplicates"
    (annotations [I nativeTick,I nativeTick])
  refused "native save operations require a typed group index" "annotation does not match"
    (AForms.checkForms a64RegisterFile "annotation-test" [I save {siAnnotation=NoAnnotation}])
  refused "save group must belong to the actual frame" "outside this frame"
    (Annotation.checkSaveGroups "annotation-test" 1 [I save {siAnnotation=SaveGroup 1}])
  check "save group resolves within the checked frame"
    (Annotation.checkSaveGroups "annotation-test" 1 [I save]==Right ())
  refused "allocator reload accounting cannot attach to a copy" "allocation event"
    (AForms.checkForms a64RegisterFile "annotation-test" [I move {siAllocation=Just Reload}])
  refused "allocator events require physical operands" "allocation event"
    (AForms.checkForms a64RegisterFile "annotation-test" [I move {siDefs=[gpr 0]}])
  refused "an always-restore backend cannot inherit a shrink-wrap exit marker" "annotation does not match"
    (RForms.checkForms (RegisterFile (\(Phys p)->if p=="a0" then Just GPR else Nothing) []) "annotation-test"
      [I ((plainOpcode (Opcode.RV ROp.Ret) [] [OP (Phys "a0")]) {siControl=Return,siAnnotation=SkipRestores})])
  check "x86-64 shrink-wrapped exits may skip restores"
    (checkForms "annotation-test" [I ((plainOpcode (Opcode.X64 Opcode.Ret) [] [OP (Phys "rax")])
      {siControl=Return,siAnnotation=SkipRestores})]==Right ())
  let aOp op=plainOpcode (Opcode.A64 op)
      aFloat=(aOp (AOp.FloatBinary Opcode.FloatRegisters Opcode.Float64 FAdd)
        [OV (v 2) (Any FPR)] [OV (v 0) (Any FPR),OV (v 1) (Any FPR)])
      aBranch=(aOp (AOp.Branch Opcode.UnsignedBelow) [] [OL (Label "out")])
        {siFlags=FlagsUse,siControl=CondTo [Label "out"]}
      aForms=AForms.checkForms a64RegisterFile "forms"
      rvFile=RegisterFile (\(Phys p)->if p `elem` ["a0","a1","a2"] then Just GPR else Nothing) []
      rvOp op=plainOpcode (Opcode.RV op)
      rvAdd=rvOp ROp.Add [gpr 2] [gpr 0,gpr 1]
      rvForms=RForms.checkForms rvFile "forms"
  check "A64 word/FP boundaries and RV typed operations accept correct banks"
    (aForms [I aFloat,I aBranch]==Right () && rvForms [I rvAdd]==Right ())
  refused "A64 pooled arithmetic cannot receive a word operand" "register bank"
    (aForms [I aFloat {siUses=[gpr 0,OV (v 1) (Any FPR)]}])
  refused "A64 branch metadata preserves its target" "control effect"
    (aForms [I aBranch {siControl=Next}])
  refused "A64 entry metadata cannot lose its fuel event" "runtime event"
    (aForms [I ((plainOpcode (Opcode.Common Opcode.EntryTick) [] []) {siAnnotation=EntryLabels (Label "a64-tick"),siFlags=FlagsDef})])
  refused "A64 cannot render synthetic text" "opcode/operand"
    (aForms [I (plain "mov" [gpr 2] [gpr 0])])
  refused "A64 cannot render another ISA's instruction" "opcode/operand"
    (aForms [I rvAdd])
  refused "RV cannot render synthetic text" "opcode/operand"
    (rvForms [I (plain "mv" [gpr 2] [gpr 0])])
  refused "RV cannot render another ISA's instruction" "opcode/operand"
    (rvForms [I aFloat])
  refused "RV has no condition flag bank" "condition flags"
    (rvForms [I rvAdd {siFlags=FlagsDef}])
  refused "RV load operands cannot lose their offset" "opcode/operand"
    (rvForms [I (rvOp ROp.Load32 [gpr 2] [gpr 0])])
  refused "RV float tree nodes remain within scratch registers" "opcode/operand"
    (rvForms [I (rvOp (ROp.TreeNode Opcode.Float32 FAdd) [] [OI 7])])
  refused "RV call result must arrive in a0" "result register"
    (rvForms [I ((rvOp ROp.Call [OV (v 2) (Fix (Phys "a1"))] [OCode (CodeSymbol "callee")])
      {siCalls=[Call (CodeSymbol "callee") RuntimeC],siTransfer=Just (Calling.Transfer Calling.RuntimeCall 0 Calling.WordResult)})])
  refused "x64 cannot render an A64 operation" "opcode/operand"
    (checkForms "forms" [I aFloat])
  let typedMove=plainOpcode (Opcode.X64 Opcode.Move) [gpr 2] [gpr 0]
      typedCompare=plainOpcode (Opcode.X64 (Opcode.FloatCompare Opcode.WordBits Opcode.Float32 Ne)) [gpr 2] [gpr 0,gpr 1]
      typedBranch=(plainOpcode (Opcode.X64 (Opcode.Branch Opcode.UnsignedBelow)) [] [OL (Label "typed-out")])
        {siFlags=FlagsUse,siControl=CondTo [Label "typed-out"]}
  check "x64 constructors retain explicit width, predicate and branch condition"
    (checkForms "typed" [I typedMove,I typedCompare {siFlags=FlagsDef},I typedBranch]==Right ())
  refused "x64 rejects the transitional mnemonic vocabulary" "opcode/operand form"
    (checkForms "typed" [I (plain "movq" [gpr 2] [gpr 0])])
  refused "x64 catches a selected operand-count mismatch" "opcode/operand form"
    (checkForms "typed" [I typedMove {siUses=[]}])
  refused "x64 catches a selected operand-kind mismatch" "opcode/operand form"
    (checkForms "typed" [I typedMove {siUses=[OI 0]}])
  refused "x64 float comparison retains its flag effect" "flag effect"
    (checkForms "typed" [I typedCompare])
  refused "x64 branch labels agree with control metadata" "control effect"
    (checkForms "typed" [I typedBranch {siControl=Next}])
  refused "x64 scratch tree indices remain inside the physical bank" "opcode/operand form"
    (checkForms "typed" [I (plainOpcode (Opcode.X64 (Opcode.TreeLeaf Opcode.WordBits Opcode.Float64)) [] [gpr 0,OI 8])])
  let typedDivide=(plainOpcode (Opcode.X64 Opcode.Divide) [OV (v 2) (Fix (r "rax"))]
        [OV (v 0) (Fix (r "rax")),gpr 1]) {siImplicitDefs=[r "rdx"],siFlags=FlagsDef}
      typedAdd=(plainOpcode (Opcode.X64 Opcode.Add) [OV (v 2) (Tied 0)] [gpr 0,gpr 1]) {siFlags=FlagsDef}
  check "x64 division and two-address contracts accept their real constraints"
    (checkForms "typed" [I typedDivide,I typedAdd]==Right ())
  refused "x64 division requires its fixed dividend/result bank" "register constraint"
    (checkForms "typed" [I typedDivide {siDefs=[gpr 2]}])
  refused "x64 division declares its hidden remainder register" "register constraint"
    (checkForms "typed" [I typedDivide {siImplicitDefs=[]}])
  refused "x64 arithmetic cannot lose its two-address tie" "register constraint"
    (checkForms "typed" [I typedAdd {siDefs=[gpr 2]}])
  refused "x64 calls require a complete transfer contract" "missing transfer contract"
    (checkForms "typed" [I ((plainOpcode (Opcode.X64 Opcode.Call) [] [OCode (CodeSymbol "target")]) {siFlags=FlagsDef})])
  let typedEntry=I (Protocol.selectProtocol Calling.X86_64 ((plainOpcode (Opcode.Common Opcode.EntryCheckTick) [] [])
        {siAnnotation=EntryLabels (Label "typed-entry"),siFlags=FlagsDef,siCalls=[Call.runtimeEvent Call.GrowStackEntry,Call.runtimeEvent Call.FuelEntry]}))
  check "shared shallow-entry rewriting retains the typed opcode"
    (case shallowEntry StackCheckShallow 32 [typedEntry] of
      (True,[I i])->siOpcode i==Opcode.Common Opcode.EntryTick && checkForms "typed" [I i]==Right ()
      _->False)
  forM_ [Calling.AArch64, Calling.X86_64, Calling.RiscV] $ \abi ->
    forM_ [False,True] $ \kept -> do
      let original = Protocol.entryInstruction abi Protocol.StackAndFuel (Label "split")
          instr = if kept then Protocol.keepingEntryWith False abi original else original
          grow = if kept && abi == Calling.X86_64 then Call.GrowStackSaveEntry else Call.GrowStackEntry
      check "loop entry preserves the selected grow wrapper and a saving fuel tick"
        (case Protocol.splitEntryChecks instr of
          Just ([stack],[fuel]) ->
            stack == instr {siOpcode=Opcode.Common Opcode.EntryCheck, siCalls=[Call.runtimeEvent grow]}
            && fuel == instr {siOpcode=Opcode.Common Opcode.EntryTick,
                              siCalls=[Call.runtimeEvent Call.FuelSaveEntry], siClobbers=[]}
          _ -> False)
  let entry = I ((plain "entry.check.tick" [] []) {siCalls = [Call.runtimeEvent Call.GrowStackEntry, Call.runtimeEvent Call.FuelEntry]})
      callItem = I callF
      tailItem = I callF {siControl = Return}
      shallow = shallowEntry StackCheckShallow
  check "shallow keeps the fuel event" (case shallow 1024 [entry] of
    (True, [I i]) -> siOp i == "entry.tick" && map callTarget (siCalls i) == [Call.runtimeSymbol Call.FuelSaveEntry] && null (siClobbers i)
    _ -> False)
  check "shallow rejects a large frame" (shallow 1040 [entry] == (False, [entry]))
  check "shallow keeps generated and generic call checks" (shallow 32 [entry, callItem] == (False, [entry, callItem]))
  let apply = I callF {siCalls = [Call.runtimeEvent Call.ApplyEntry]}
  check "generic apply without a bound reset still keeps its check" (shallow 32 [entry, apply] == (False, [entry, apply]))
  check "shallow admits a tail exit" (fst (shallow 32 [entry, tailItem]))
  check "every-entry policy stays exact" (shallowEntry StackCheckEveryEntry 32 [entry] == (False, [entry]))
  let good = fn [I tiedAdd, I idiv, I shl, I align, I storeA6, I callF, ILabel (Label "out"), I ((plain "jmp" [] [OL (Label "out")]) {siControl = JumpTo (Label "out")})]
  check "the x86-64 shapes are valid" (checkFn x64 good == Right ())
  refused "tied to a missing operand" "does not exist" (checkFn x64 (fn [I (plain "addq" [OV (v 2) (Tied 5)] [gpr 0])]))
  refused "tied to an immediate" "not a virtual register" (checkFn x64 (fn [I (plain "addq" [OV (v 2) (Tied 1)] [gpr 0, OI 1])]))
  refused "tied across classes" "different classes" (checkFn x64 (fn [I (plain "addsd" [OV (v 2) (Tied 0)] [OV (v 1) (Any FPR)]), I (plain "movq" [OV (v 2) (Any GPR)] [gpr 0])]))
  refused "a tied use" "a use operand is tied" (checkFn x64 (fn [I (plain "addq" [] [OV (v 0) (Tied 0)])]))
  refused "fixed to the stack pointer" "reserved" (checkFn x64 (fn [I (plain "movq" [OV (v 2) (Fix (r "rsp"))] [gpr 0])]))
  refused "fixed to a register that is not one" "not a register" (checkFn x64 (fn [I (plain "movq" [OV (v 2) (Fix (r "x9"))] [gpr 0])]))
  refused "a result both defined and clobbered" "clobbers it" (checkFn x64 (fn [I callF {siClobbers = r "rax" : sysvClobbers}]))
  refused "a call without clobbers" "without clobbers" (checkFn x64 (fn [I callF {siClobbers = []}]))
  refused "two uses fixed to one register" "two uses fix" (checkFn x64 (fn [I idiv {siUses = [OV (v 0) (Fix (r "rax")), OV (v 1) (Fix (r "rax"))]}]))
  refused "a branch to an undefined label" "undefined label" (checkFn x64 (fn [I ((plain "je" [] [OL (Label "nowhere")]) {siControl = CondTo [Label "nowhere"]})]))
  refused "a value never defined" "never defined" (checkFn x64 (fn [I (plain "movq" [gpr 2] [gpr 7])]))
  refused "a fixed use never defined" "never defined" (checkFn x64 (fn [I (plain "movq" [gpr 2] [OV (v 7) (Fix (r "rax"))])]))
  refused "one value in two classes" "two register classes" (checkFn x64 (fn [I (plain "movq" [gpr 2] [gpr 0]), I (plain "movsd" [OV (v 2) (Any FPR)] [OV (v 1) (Any FPR)])]))
  refused "a label defined twice" "defined twice" (checkFn x64 (fn [ILabel (Label "l"), ILabel (Label "l")]))
  -- conservative placement under the x86-64 constraints
  let pl = Placement
        { plScratch = \c -> if c == GPR then [r "r10", r "r11", r "rbx"] else [r "xmm1"],
          plLoad = \p ref -> plain "load" [OP p] [OF ref 0],
          plStore = \p ref -> plain "store" [] [OP p, OF ref 0],
          plSlot = \(VReg n) -> frameObj n 8 8 (SpillSlot n) False }
  (placed, objs) <- either (error . ("FAIL: placement: " ++)) pure (placeInSlots pl (fn [I tiedAdd, I idiv, I shl, I callF]))
  let instrs = [i | I i <- sfBody placed]
      ops = map siOp instrs
      noVirtual = null [() | i <- instrs, (_, _) <- instrVRegs i]
  check "placement leaves no virtual operand" noVirtual
  check "every virtual register has one slot" (length objs == 7 && length (S.fromList (map foRef objs)) == 7)
  check "a use is loaded before and a definition stored after" (take 4 ops == ["load", "load", "addq", "store"])
  let [addq] = [i | i <- instrs, siOp i == "addq"]
  check "a tied definition reuses its use's register" (case (siDefs addq, siUses addq) of ([OP d], OP a : _) -> d == a; _ -> False)
  let [idivq] = [i | i <- instrs, siOp i == "idivq"]
  check "fixed operands take their registers" (siDefs idivq == [OP (r "rax"), OP (r "rdx")] && head (siUses idivq) == OP (r "rax"))
  check "a scratch register never collides with a fixed or implicit one" (siUses idivq !! 1 `elem` [OP (r "r10"), OP (r "r11"), OP (r "rbx")])
  let [shlq] = [i | i <- instrs, siOp i == "shlq"]
  check "the shift count is loaded into rcx" (siUses shlq !! 1 == OP (r "rcx") && siDefs shlq == [head (siUses shlq)])
  let [callq] = [i | i <- instrs, siOp i == "call"]
  check "the call's arguments are in rdi and rsi, its result in rax" (siUses callq == [OCode (CodeSymbol "fpr_fn_f"), OP (r "rdi"), OP (r "rsi")] && siDefs callq == [OP (r "rax")])
  refused "placement runs out of scratch" "no scratch register" (placeInSlots pl {plScratch = const []} (fn [I tiedAdd]))
  refused "flag-clobbering slot loads" "slot transfer changes flags"
    (placeInSlots pl {plLoad = \p ref -> (plain "badload" [OP p] [OF ref 0]) {siFlags = FlagsDef}} (fn [I tiedAdd]))
  refused "flag-clobbering slot stores" "slot transfer changes flags"
    (placeInSlots pl {plStore = \p ref -> (plain "badstore" [] [OP p, OF ref 0]) {siFlags = FlagsDef}} (fn [I tiedAdd]))
  -- frame layout: the legacy shape, 16-aligned, objects below the link area
  let ly = layout 16 16 [frameObj 0 8 8 (SpillSlot 0) True, frameObj 1 8 8 (SpillSlot 1) True, frameObj 2 8 8 (SpillSlot 2) False]
  check "slots follow the link area downward" (M.toList (lyOffset ly) == [(FrameRef 0, -24), (FrameRef 1, -32), (FrameRef 2, -40)])
  check "the frame is a multiple of 16" (lyBytes ly == 48)
  -- the bound: a loop without a safepoint is UNBOUNDED, with one it is finite
  let ins c f rs cc = TIns c f rs cc
      loopNoTick = [TLabel "top", ins 3 FNext False 0, ins 1 (FJump "top") False 0]
      loopTick = [TLabel "top", ins 3 FNext False 0, ins 9 FNext True 1, ins 1 (FJump "top") False 0]
      straight = [ins 2 FNext False 0, ins 5 FNext True 0, ins 4 FNext False 1, ins 1 FExit False 0]
  check "a cycle without a safepoint is UNBOUNDED" (rSegMax (analyse loopNoTick) == Nothing)
  check "a cycle through a safepoint is bounded by its length" (rSegMax (analyse loopTick) == Just 13 && rCCalls (analyse loopTick) == 1)
  check "a straight function: the entry run and the exit tail" (analyse straight == Report (Just 7) (Just 5) 1)
  let bypassTick = [TLabel "top", ins 1 (FCond ["top"]) False 0, ins 9 FNext True 1, ins 1 FExit False 0]
      forkTick = [ins 1 (FCond ["out"]) False 0, ins 5 FNext True 0,
                  TLabel "out", ins 4 FNext False 0, ins 1 FExit False 0]
  check "a conditional back-edge before a reset is UNBOUNDED" (rSegMax (analyse bypassTick) == Nothing)
  check "a conditional exit bypassing a reset retains its exit tail" (analyse forkTick == Report (Just 6) (Just 6) 0)
  check "an undefined bound target is not silently dropped" (rSegMax (analyse [ins 1 (FJump "missing") False 0]) == Nothing)
  check "fuel weights reject negative costs" (tickWeights [(ins (-1) FExit False 0, True)] == Nothing)
  check "fuel follows a conditional back-edge even before an unlabelled tick"
    (tickWeights [(t, case t of TIns {} -> tReset t; _ -> False) | t <- bypassTick] == Nothing)
  check "fuel preserves tick order across label aliases and internal-looking names"
    (tickWeights [(ins 2 FNext False 0, False), (ins 3 (FJump "%bound0:1") True 0, True),
                  (TLabel "%bound0:1", False), (TLabel "alias", False), (ins 4 FExit True 0, True)] == Just [5,4])
  check "duplicate bound labels are refused" (rSegMax (analyse [TLabel "same", TLabel "same"]) == Nothing)
  -- the AArch64 pipeline end to end on a hand-written IR function:
  -- one (n) = n < 2 ? n : n - 1, with the entry sequence
  let one = Fn "one" ["n"] TVal (BId 0)
        [ Block (BId 0) [(VId 0, TVal)]
            [ Instr Nothing OStackCheck, Instr Nothing OSafepoint,
              Instr (Just (VId 1, TInt)) (OUntag (VId 0)),
              Instr (Just (VId 2, TInt)) (OConstInt 2),
              Instr (Just (VId 3, TPred)) (OCmp Lt (VId 1) (VId 2)) ]
            (TCondBr (VId 3) (BId 1) [] (BId 2) []),
          Block (BId 1) [] [] (TRet (VId 0)),
          Block (BId 2) []
            [ Instr (Just (VId 4, TInt)) (OConstInt 1),
              Instr (Just (VId 5, TInt)) (OArith Sub (VId 1) (VId 4)),
              Instr (Just (VId 6, TVal)) (OTag (VId 5)) ]
            (TRet (VId 6)) ]
      cfg = A64Config MachO HartX28 m2Policy (S.singleton "one") False True False False noTune
  refused "A64 cannot consume RV32 policy" "64-bit word policy" (emitFnA64 cfg {cfgPolicy = m2Policy {polProfile = Rv32}} one)
  refused "X64 cannot consume RV32 policy" "64-bit word policy" (X64.emitFnX64 (X64.X64Config (m2Policy {polProfile = Rv32}) S.empty False True False noTune X64.HartTls False) one)
  nf <- either (error . ("FAIL: a64: " ++)) pure (emitFnA64 cfg one)
  let text = unlines (nfLines nf)
      has s = s `isInfixOf` text
  check "the function is exported under its generated symbol" (has ".globl _fpr_fn_one" && has "_fpr_fn_one:")
  check "the parameter is moved to a saved register before the entry calls (M3)" (has "stur x19, [x29, #-24]\n    mov x19, x0\n" && has "bl _fpr_stack_grow" && has "bl fpr_fuel_save_local")
  check "the saved register comes back before every return" (length (filter (== "    ldur x19, [x29, #-24]") (lines text)) == 2 && has "saved=x19 ")
  check "the hart is read from x28" (has "mov x9, x28")
  check "the subtraction's slow path re-enters the primitive with retagged operands, tagged straight into the argument registers" (has "bl _fpr_prim_fn__x2d" && has "orr x0, x9, #1\n" && has "orr x1, x9, #1\n    bl _fpr_prim_fn__x2d")
  check "the result is tagged straight into x0 before the epilogue" (has "orr x0, x9, #1\n    ldur x19, [x29, #-24]\n")
  check "the epilogue restores sp from the frame pointer" (has "ldur x29, [x29, #-16]\n    mov sp, x9\n    ret")
  check "the bound is finite and named native-insns-v1" (rSegMax (nfReport nf) /= Nothing && has "# native-insns-v1: one segmax=")
  let elf = A64Config ELF HartTlsElf m2Policy S.empty False True False False noTune
  nfe <- either (error . ("FAIL: a64 elf: " ++)) pure (emitFnA64 elf one)
  check "ELF syntax: no underscore, local-exec TLS" ("bl fpr_stack_grow" `isInfixOf` unlines (nfLines nfe) && "tprel_hi12:fpr_posix_hart" `isInfixOf` unlines (nfLines nfe))
  let tlv = A64Config MachO HartTlvMachO m2Policy S.empty False True False False noTune
  nft <- either (error . ("FAIL: a64 tlv: " ++)) pure (emitFnA64 tlv one)
  check "Mach-O TLV: the descriptor call saves x0 and x30 around it" ("stp x0, x30, [sp]" `isInfixOf` unlines (nfLines nft) && "_fpr_posix_hart@TLVPPAGE" `isInfixOf` unlines (nfLines nft))
  -- a loaded QOS app (docs/2026-10-22-TYPED-IR-QOS.md): its profile is
  -- admitted, and qa64single reads the global hart cell (ELF and Mach-O)
  let qos = m2Policy {polProfile = QosApp}
  nfq <- either (error . ("FAIL: a64 qos: " ++)) pure (emitFnA64 (A64Config ELF HartX28 qos S.empty False True False False noTune) one)
  check "QOS app: x28 is the hart" ("mov x9, x28" `isInfixOf` unlines (nfLines nfq))
  nfg <- either (error . ("FAIL: a64 qos single: " ++)) pure (emitFnA64 (A64Config ELF HartGlobal qos S.empty False True False False noTune) one)
  check "QOS single: the global hart cell, ELF" ("adrp x9, fpr_posix_hart\n    ldr x9, [x9, #:lo12:fpr_posix_hart]" `isInfixOf` unlines (nfLines nfg))
  nfgm <- either (error . ("FAIL: a64 qos single mach-o: " ++)) pure (emitFnA64 (A64Config MachO HartGlobal qos S.empty False True False False noTune) one)
  check "QOS single: the global hart cell, Mach-O" ("adrp x9, _fpr_posix_hart@PAGE\n    ldr x9, [x9, _fpr_posix_hart@PAGEOFF]" `isInfixOf` unlines (nfLines nfgm))
  refused "a QOS app without fuel is refused" "without fuel" (emitFnA64 (A64Config ELF HartX28 (qos {polFuel = False}) S.empty False True False False noTune) one)
  nfx <- either (error . ("FAIL: x64: " ++)) pure (X64.emitFnX64 (X64.X64Config m2Policy (S.singleton "one") False True False noTune X64.HartTls False) one)
  nfqx <- either (error . ("FAIL: qx64: " ++)) pure (X64.emitFnX64 (X64.X64Config qos S.empty False True False noTune X64.HartBorrow False) one)
  check "QOS x64: borrowed hart, no app TLS" ("movq fpr_g_tlsoff(%rip), %r10\n    movq %fs:0(%r10), %r10" `isInfixOf` unlines (nfLines nfqx) && not ("@tpoff" `isInfixOf` unlines (nfLines nfqx)))
  let xt = unlines (nfLines nfx)
  check "direct x64: SysV parameter moved to rbx, rbx saved, TLS hart" ("movq %rbx, -24(%rbp)\n    movq %rdi, %rbx\n" `isInfixOf` xt && "%fs:fpr_posix_hart@tpoff" `isInfixOf` xt && "saved=rbx " `isInfixOf` xt)
  check "direct x64: aligned primitive call" ("subq $8, %rsp\n    call fpr_prim_fn__x2d\n    addq $8, %rsp" `isInfixOf` xt)
  check "direct x64: frame-based return and native bound" ("leaq -8(%r11), %rsp\n    ret" `isInfixOf` xt && rSegMax (nfReport nfx) /= Nothing)
  -- C9 stage 1 (docs/perf/2026-11-17-REGALLOC-DESIGN.md): the entry check
  -- preserves registers, so the parameter stays in its arrival register
  nfr <- either (error . ("FAIL: x64 frames: " ++)) pure (X64.emitFnX64 (X64.X64Config m2Policy (S.singleton "one") False True False noTune X64.HartTls True) one)
  let xr = unlines (nfLines nfr)
  check "x64 frames: the entry check calls the preserving wrapper and the parameter stays in rdi" ("call fpr_stack_grow_local" `isInfixOf` xr && not ("%rbx" `isInfixOf` xr) && "movq %rdi, %rax\n    sarq $1, %rax" `isInfixOf` xr)
  check "x64 frames: short epilogue and a native bound" ("leaq -16(%rbp), %rsp\n    popq %rbp\n    ret" `isInfixOf` xr && rSegMax (nfReport nfr) /= Nothing)
  -- the same function through direct RV64: the subtraction is now inline
  -- (the fit-check fast path), and the C primitive survives only as the
  -- slow path with retagged operands, the A64/X64 contract
  nrv <- either (error . ("FAIL: rv64: " ++)) pure (RV.emitFnRV (RV.RVConfig W64 (m2Policy {polProfile = HostedBase}) RV.HartTp (S.singleton "one") False False) one)
  -- An inlined call immediately after the entry owes its own tick.
  -- Count extra emitted slow paths relative to the same function on each ABI.
  let extraTicks = [Instr Nothing OSafepoint, Instr Nothing (OSafepointN 3)]
      addTicks b | bId b == fnEntry one =
                     let (prefix, body) = splitAt 2 (bInstrs b)
                     in b {bInstrs = prefix ++ extraTicks ++ body}
                 | otherwise = b
      extra = one {fnBlocks = map addTicks (fnBlocks one)}
      slowPaths = length . filter (isInfixOf "fpr_fuel_save_local") . nfLines
  forM_ [ ("A64", emitFnA64 cfg)
        , ("X64", X64.emitFnX64 (X64.X64Config m2Policy S.empty False True False noTune X64.HartTls False))
        , ("RV64", RV.emitFnRV (RV.RVConfig W64 m2Policy RV.HartTp S.empty False False))
        , ("RV32", RV.emitFnRV (RV.RVConfig W32 (m2Policy {polProfile = Rv32}) RV.HartTp S.empty False False))
        ] $ \(target, compile) -> do
    baseline <- either error pure (compile one)
    additional <- either error pure (compile extra)
    check (target ++ " preserves adjacent unit and counted ticks") (slowPaths additional == slowPaths baseline + 2)
  let rt = unlines (nfLines nrv)
  check "direct rv64: the subtraction is inline with the fit check" ("sub " `isInfixOf` rt && "slli " `isInfixOf` rt)
  check "direct rv64: the slow path re-enters the primitive" ("call fpr_prim_fn__x2d" `isInfixOf` rt)
  check "direct rv64: native bound survives the cold slow path" (rSegMax (nfReport nrv) /= Nothing)
  let pairFn n = Fn "pair" ["base"] TVal (BId 0)
        [Block (BId 0) [(VId 0,TAddr)]
          [Instr Nothing OStackCheck, Instr Nothing OSafepoint,
           Instr Nothing (OSimdPair False (iterate (\e -> SFloat FAdd e SLane) SLane !! n) [] (VId 0)),
           Instr (Just (VId 1,TVal)) (ONullary 0 0)] (TRet (VId 1))]
      pairCfg = X64.X64Config m2Policy S.empty False True False noTune X64.HartTls False
  pair7 <- either error pure (X64.emitFnX64 pairCfg (pairFn 7))
  check "SSE2 pair uses its last reserved temporary" ("addpd %xmm8, %xmm15" `isInfixOf` unlines (nfLines pair7))
  refused "SSE2 pair exceeds reserved bank" "seven scratch temporaries" (X64.emitFnX64 pairCfg (pairFn 8))
  let wrapper = Fn "wrapper" ["a", "b"] TVal (BId 0)
        [Block (BId 0) [(VId 0, TVal), (VId 1, TVal)]
          [Instr Nothing OStackCheck, Instr Nothing OSafepoint]
          (TTailCall (Callee "callee" Imported [TVal, TVal] TVal) [VId 1, VId 0])]
  fw <- either error pure (emitFnA64 cfg {cfgForwardParams = True} wrapper)
  fx <- either error pure (X64.emitFnX64 (X64.X64Config m2Policy S.empty False True True noTune X64.HartTls False) wrapper)
  forM_ [("a64", fw), ("x64", fx)] $ \(target, result) -> do
    let asm = unlines (nfLines result)
    check (target ++ " forwarding needs no callee-save parking") ("forward=yes saved=none" `isInfixOf` asm)
    check (target ++ " forwarding retains both slow calls") ("fpr_stack_grow" `isInfixOf` asm && "fpr_fuel_save_local" `isInfixOf` asm)
    check (target ++ " forwarding keeps its native bound") (rSegMax (nfReport result) /= Nothing)
  -- Exercise exact aligned limits and the first frame that crosses them.
  let frameAt target policy size = nativeFrame target policy [frameObj 0 size 1 Temporary False]
  forM_ [StackCheckEveryEntry,StackCheckShallow,StackStatic] $ \policy -> do
    check "32 KiB frame fits exactly" (fmap (\f -> (frameReserved f,lyBytes (frameLayout f)))
      (frameAt A64X64Frame policy 32752) == Right (False,32768))
    forM_ [(W32,4),(W64,8)] $ \(width,word) -> do
      let rv = frameAt (RVFrame width) policy
      check "RV frame at threshold" (fmap frameReserved (rv (1024-2*word)) == Right False)
      let grows = policy /= StackStatic
      check "RV oversized frame respects fixed-stack policy and word width"
        (fmap (\f -> (frameReserved f,lyLinkBytes (frameLayout f))) (rv (1025-2*word)) ==
          Right (grows,(if grows then 3 else 2)*word))
  forM_ [(W32,4),(W64,8)] $ \(width,word) -> do
    let plan = frameAt (RVFrame width) StackCheckEveryEntry (32768-2*word)
    check "RV foreign-stack window uses the size before adding the segment link"
      (fmap (\f -> (ordinaryFrameBytes f,lyBytes (frameLayout f))) plan == Right (32768,32784))
  refused "fixed stack above 32 KiB" "32784 bytes exceeds the 32768-byte ceiling"
    (frameAt A64X64Frame StackStatic 32753)
  check "hosted oversized frame reserves a third link word"
    (fmap (\f -> (frameReserved f,lyLinkBytes (frameLayout f))) (frameAt A64X64Frame StackCheckEveryEntry 32753)
      == Right (True,24))
  -- 4200 values live at once (every constant is consumed only after all
  -- are defined): more than the budget and the caller-saved pool, so they
  -- spill to 4200 distinct slots, beyond the 32768-byte ceiling
  let wide = Fn "wide" [] TVal (BId 0)
        [ Block (BId 0) []
            ([Instr Nothing OStackCheck, Instr Nothing OSafepoint]
              ++ [Instr (Just (VId n, TInt)) (OConstInt (fromIntegral n)) | n <- [0 .. 4199]]
              -- consumed by an add each (a tag of a literal is one literal
              -- and keeps nothing live), then the last answer tagged
              ++ [Instr (Just (VId (4200 + n), TInt)) (OArithU Add (VId n) (VId n)) | n <- [0 .. 4199]]
              ++ [Instr (Just (VId 8400, TVal)) (OTag (VId 8399))])
            (TRet (VId 8400)) ]
  wideX64 <- either (error . ("FAIL: sized x64 frame: " ++)) pure
    (X64.emitFnX64 (X64.X64Config m2Policy S.empty False True False noTune X64.HartTls False) wide)
  check "sized x64 frame reserves before entry" ("reserve=yes" `isInfixOf` unlines (nfLines wideX64) &&
    "call fpr_stack_reserve" `isInfixOf` unlines (nfLines wideX64) && rSegMax (nfReport wideX64) /= Nothing)
  wideA64 <- either (error . ("FAIL: sized A64 frame: " ++)) pure (emitFnA64 cfg wide)
  check "sized A64 frame reserves before entry" ("reserve=yes" `isInfixOf` unlines (nfLines wideA64) &&
    "bl _fpr_stack_reserve" `isInfixOf` unlines (nfLines wideA64) && rSegMax (nfReport wideA64) /= Nothing)
  let staticWide = wide {fnBlocks = [b {bInstrs = drop 2 (bInstrs b)} | b <- fnBlocks wide]}
      staticCfg = cfg {cfgPolicy = m2Policy {polProfile=Builtin,polFuel=False,polStackCheck=StackStatic}}
  refused "A64 builtin profile remains RISC-V-only" "builtin native lowering requires RISC-V" (emitFnA64 staticCfg staticWide)
  forM_ [("one", nf)] $ \(n, f) -> check ("no legacy bound label on " ++ n) (not ("# wcet:" `isInfixOf` unlines (nfLines f)))
  -- FPR_TYPED_IR_SHRINK_WRAP (docs/2026-10-22-TYPED-IR-FIB.md) on hand-built
  -- physical streams: s1 is a saved register
  let s1 = Phys "x19"
      op o ds us = plain o (map OP ds) (map OP us)
      ret' = (plain "ret" [] [OP (Phys "x0")]) {siControl = Return}
      br l = (plain "bz" [] [OP (Phys "x0"), OL (Label l)]) {siControl = CondTo [Label l]}
      jmp l = (plain "jump" [] [OL (Label l)]) {siControl = JumpTo (Label l)}
      callS = (op "call" [] []) {siCalls = [Call (CodeSymbol "f") (CalleeEntry Calling.TicksFuel)]}
      notes xs = [(siOp i, siAnnotation i) | I i <- xs]
      -- entry branches: the leaf returns at once, the other arm uses s1 around a call
      arms = [ I (op "entry" [] []), I (br "leaf"),
               I (op "mv" [s1] [Phys "x0"]), I callS, I (op "mv" [Phys "x0"] [s1]), I ret',
               ILabel (Label "leaf"), I ret' ]
  case shrinkWrap False [s1] arms of
    Just wrapped -> do
      check "the saves move to the arm that uses the register"
        (take 3 (map fst (notes wrapped)) == ["entry", "bz", "saves.here"])
      check "only the returns that arm dominates restore"
        ([n | (o, n) <- notes wrapped, o == "ret"] == [NoAnnotation, SkipRestores])
    Nothing -> error "FAIL: shrink-wrap declined the two-arm stream"
  check "a register used in the entry block keeps the prologue saves"
    (shrinkWrap False [s1] (I (op "mv" [s1] [Phys "x0"]) : arms) == Nothing)
  check "a save point on a cycle is refused"
    (shrinkWrap False [s1] [ I (op "entry" [] []), I (br "out"), ILabel (Label "loop"), I (op "mv" [s1] [Phys "x0"]), I callS,
                       I (br "out"), I (jmp "loop"), ILabel (Label "out"), I ret' ] == Nothing)
  check "an exit the save point does not dominate is refused"
    (shrinkWrap False [s1] [ I (op "entry" [] []), I (br "join"), I (op "mv" [s1] [Phys "x0"]), I callS,
                       ILabel (Label "join"), I ret' ] == Nothing)
  let alias l = ILabel (Label l)
      aliases = [I (br "workA"), I (br "workB"), I ret', alias "workA",alias "workB",
                 I (op "mv" [s1] [Phys "x0"]), I ret']
  check "every alias enters before the shared save instruction"
    (case shrinkWrap False [s1] aliases of
       Just (_:_:_:ILabel (Label "workA"):ILabel (Label "workB"):I save:_) -> siOp save=="saves.here"
       _ -> False)
  check "no saved register, no change" (shrinkWrap False [] arms == Nothing)
  check "a use in a block the entry cannot reach keeps the prologue saves"
    (shrinkWrap False [s1] (arms ++ [ILabel (Label "dead"), I (op "mv" [s1] [Phys "x0"]), I ret']) == Nothing)
  putStrLn "SelectedIR: x86-64 constraints and refusals, flag-neutral placement, frame layout, conditional-path bounds, A64 pipeline (Mach-O x28, ELF TLS, Mach-O TLV), direct x64 pipeline, sized A64 frames and explicit profile/x64 limits, shrink-wrap placement and refusals: PASS"

-- The contract checker runs on both sides of allocation. These cases exercise
-- the ABI boundaries independently of renderer spelling and allocation choices.
callingContracts :: IO ()
callingContracts = do
  let native=Calling.FprCall Calling.TicksFuel
      quiet=Calling.FprCall Calling.NoFuel
      abiBank Calling.X86_64=map Phys ["rdi","rsi","rdx","rcx","r8","r9"]
      abiBank Calling.AArch64=map (Phys . ("x"++) . show) [0::Int ..7]
      abiBank Calling.RiscV=map (Phys . ("a"++) . show) [0::Int ..7]
      transfers abi=Calling.checkTransfers abi "calling-test"
      select abi convention result n= either error id (Calling.selectTransfer abi convention result (CodeSymbol "callee")
        (map VReg [0..n-1]) (if result==Calling.WordResult then Just (VReg n) else Nothing)
        (plainOpcode (if result==Calling.TailTransfer then Opcode.Common Opcode.TailJump else case abi of
          Calling.X86_64->Opcode.X64 Opcode.Call
          Calling.AArch64->Opcode.A64 AOp.Call
          Calling.RiscV->Opcode.RV ROp.Call) [] []))
      -- Hard-code the established cell positions rather than regenerating them
      -- from the contract under test.
      stores abi n= [I (plainOpcode (Opcode.Common Opcode.StoreCell) [] [gpr j,OC cell])
                    | abi==Calling.X86_64,(j,cell)<-[(6,Calling.Argument7),(7,Calling.Argument8)],j<n]
                 ++ [I (plainOpcode (Opcode.Common Opcode.StoreSpill) [] [gpr j,OI (toInteger (j-8))]) | j<-[8..n-1]]
      physical i=i {siUses=map placed (siUses i),siDefs=map placed (siDefs i)}
      placed (OV _ (Fix p))=OP p
      placed other=other
  check "logical callee kinds retain their ABI through lowering"
    (all ((==Calling.FprWords) . calleeConvention) [Callee "a" Local [] TVal,Callee "b" Imported [] TVal,Callee "c" (Generated "entry") [] TVal]
      && calleeConvention (Callee "d" (Foreign "c_entry") [] TVal)==Calling.CWords)
  forM_ [Calling.X86_64,Calling.AArch64,Calling.RiscV] $ \abi->do
    check "argument registers have the established ABI order" (Calling.argumentRegisters abi==abiBank abi)
    forM_ [native,quiet] $ \convention->
      forM_ [0,6,7,8,9,64] $ \n->
        forM_ [Calling.WordResult,Calling.DiscardResult,Calling.TailTransfer] $ \result->do
          let selected=select abi convention result n
          check "native arity boundaries survive selection and physical placement"
            (transfers abi (stores abi n++[I selected])==Right ()
             && transfers abi (stores abi n++[I (physical selected)])==Right ())
    let expectedResults = case abi of
          Calling.X86_64 -> map Phys ["rax","rdx","rcx","rsi","rdi","r8","r9","r10"]
          Calling.AArch64 -> map (Phys . ("x"++) . show) [0::Int ..7]
          Calling.RiscV -> map (Phys . ("a"++) . show) [0::Int ..7]
        productCall convention n = Calling.selectProductTransfer abi convention (CodeSymbol "product")
          (map VReg [0..8]) (map VReg [9..8+n]) (select abi native Calling.WordResult 9)
    check "private product register bank is explicit" (Calling.productRegisters abi == expectedResults)
    forM_ [native, quiet] $ \convention -> forM_ [2..length expectedResults] $ \n -> do
      let selected = either error id (productCall convention n)
          defs = siDefs selected
      check "every result survives selection and physical placement"
        (transfers abi (stores abi 9 ++ [I selected]) == Right ()
         && transfers abi (stores abi 9 ++ [I (physical selected)]) == Right ())
      check "all result registers leave the clobber set"
        (not (any (`elem` siClobbers selected) (take n expectedResults)))
      refused "missing product result is rejected" "result register"
        (transfers abi (stores abi 9 ++ [I selected {siDefs=drop 1 defs}]))
      refused "result register order is authoritative" "result register"
        (transfers abi (stores abi 9 ++ [I selected {siDefs=reverse defs}]))
      refused "result registers cannot also be clobbered" "clobber set"
        (transfers abi (stores abi 9 ++ [I selected {siClobbers=head expectedResults:siClobbers selected}]))
      refused "foreign product metadata is rejected" "private FPR"
        (Calling.resultPlaces abi Calling.RuntimeCall (Calling.ProductResult n))
      if abi==Calling.X86_64 then do
        let returned rs=(plainOpcode (Opcode.X64 Opcode.Ret) [] (map OP rs)) {siControl=Return}
        check "x64 returns validate every ordered result"
          (checkForms "product" [I (returned (take n expectedResults))]==Right ())
        refused "x64 rejects reordered result registers" "register"
          (checkForms "product" [I (returned (reverse (take n expectedResults)))])
        else pure ()
    forM_ [-1,0,1,length expectedResults+1] $ \n ->
      refused "unsupported widths do not truncate" "unsupported product result count"
        (Calling.resultPlaces abi native (Calling.ProductResult n))
    refused "product results cannot use scalar selection" "needs product selection"
      (Calling.selectTransfer abi native (Calling.ProductResult 3) (CodeSymbol "p") [] Nothing (select abi native Calling.DiscardResult 0))
    refused "product definitions are distinct" "duplicate product"
      (Calling.selectProductTransfer abi native (CodeSymbol "p") [] [VReg 0,VReg 0] (select abi native Calling.DiscardResult 0))
    let c=select abi Calling.RuntimeCall Calling.WordResult (length (abiBank abi))
    check "supported runtime calls use the native register bank" (transfers abi [I c]==Right ())
    refused "runtime C stack arguments are not private FPR cells" "unsupported argument count"
      (Calling.argumentPlaces abi Calling.RuntimeCall (1+length (abiBank abi)))
    refused "generated call cannot exceed the runtime arity ceiling" "unsupported argument count"
      (Calling.argumentPlaces abi native 65)
    refused "negative arity is not an empty signature" "unsupported argument count"
      (Calling.argumentPlaces abi native (-1))
    let wide=select abi native Calling.WordResult 9
        staged=stores abi 9
        small=select abi native Calling.WordResult 1
    refused "wide calls cannot lose a cell store" "staged argument cells"
      (transfers abi (drop 1 staged++[I wide]))
    refused "duplicate argument cells are not accepted" "staged argument cells"
      (transfers abi (staged++staged++[I wide]))
    refused "staged arguments cannot cross a call" "staged argument cells"
      (transfers abi (staged++[I c,I wide]))
    refused "staged arguments cannot cross an entry safepoint" "staged argument cells"
      (transfers abi (staged++[I ((plain "tick" [] []) {siCalls=[Call (CodeSymbol "tick") (CalleeEntry Calling.TicksFuel)]}),I wide]))
    refused "staged arguments cannot cross a branch label" "staged argument cells"
      (transfers abi (staged++[ILabel (Label "elsewhere"),I wide]))
    refused "fixed argument bank is authoritative" "argument register"
      (transfers abi [I small {siUses=[OCode (CodeSymbol "callee"),gpr 0]}])
    refused "clobbers cannot lose a volatile register" "clobber set"
      (transfers abi [I small {siClobbers=drop 1 (siClobbers small)}])
    refused "runtime accounting cannot replace a generated fuel event" "call event"
      (transfers abi [I small {siCalls=[Call (CodeSymbol "callee") RuntimeC]}])
    refused "transfer result mode agrees with control flow" "tail/return"
      (transfers abi [I small {siControl=Return}])
    refused "call contract cannot annotate arithmetic" "non-transfer"
      (transfers abi [I small {siOpcode=Opcode.Common Opcode.Params}])
    refused "a direct call cannot lose its convention" "missing transfer"
      (transfers abi [I small {siTransfer=Nothing}])
  refused "linker symbols cannot masquerade as x64 argument cells" "opcode/operand"
    (checkForms "cells" [I (plainOpcode (Opcode.Common Opcode.LoadCell) [gpr 0] [OAddr (ExternalAddress "fpr_x64_a6")])])
  check "borrowed x64 cells keep the runtime TLS block offsets"
    (map Calling.cellOffset [Calling.Argument7,Calling.Argument8]==[8,16])
  refused "returning result is not silently discarded" "inconsistent result"
    (Calling.selectTransfer Calling.X86_64 native Calling.TailTransfer (CodeSymbol "callee") [] (Just (VReg 0)) (plain "call" [] []))

-- Embedded runtime boundaries are checked on virtual and physical streams.
-- The packet checks are independent of the emitter's own staging loop.
nativeProtocols :: IO ()
nativeProtocols=do
  forM_ [Calling.AArch64,Calling.X86_64,Calling.RiscV] $ \abi->do
    let opcode apply panic push=case abi of Calling.AArch64->Opcode.A64 apply;Calling.X86_64->Opcode.X64 panic;Calling.RiscV->Opcode.RV push
        applyOp=opcode AOp.ApplyN Opcode.ApplyN ROp.ApplyN
        pushOp=opcode AOp.Push Opcode.Push ROp.Push
        panicOp=opcode AOp.Panic Opcode.Panic ROp.Panic
        make op ds us=Protocol.selectProtocol abi (plainOpcode op ds us)
        tick=Protocol.selectProtocol abi ((plainOpcode (Opcode.Common Opcode.EntryTick) [] []) {siAnnotation=EntryLabels (Label "proto-tick")})
        headArg=make pushOp [] [gpr 0]
        arg=make pushOp [] [gpr 1]
        apply=make applyOp [OV (v 2) (Fix (Calling.resultRegister abi))] [OI 1]
        panic=make panicOp [] [OAddr (StaticObject "message")]
        checkProto=Protocol.checkProtocols abi "protocol-test"
        contract=Protocol.selectProtocol abi
        forwarded=contract ((plainOpcode (Opcode.Common Opcode.EntryCheckTick)
          [OV (v n) (Fix p) | (n,p)<-zip [0..1] (Calling.argumentRegisters abi)]
          [OV (v n) (Fix p) | (n,p)<-zip [0..1] (Calling.argumentRegisters abi)]) {siAnnotation=EntryLabels (Label "forwarded")})
        physical i=i {siDefs=map placed (siDefs i),siUses=map placed (siUses i)}
        placed (OV _ (Fix p))=OP p
        placed other=other
    check "embedded calls, entry preservation and physical result placement satisfy their contract"
      (checkProto [I tick,I forwarded,I headArg,I arg,I apply,I panic]==Right ()
       && checkProto (map (I . physical) [tick,forwarded,headArg,arg,apply,panic])==Right ())
    check "entry preservation excludes its parameter registers from clobbers"
      (all (`notElem` siClobbers forwarded) (take 2 (Calling.argumentRegisters abi)))
    check "fuel and runtime calls have disjoint explicit accounting roles"
      (map callSafepoint (siCalls tick)==[True] && not (any callRuntime (siCalls tick))
       && map callRuntime (siCalls apply)==[True] && not (any callSafepoint (siCalls apply)))
    refused "embedded calls declare every volatile register" "caller clobber" (checkProto [I panic {siClobbers=drop 1 (siClobbers panic)}])
    check "a tick's slow path preserves every allocatable register" (null (siClobbers tick) && all callPreserves (siCalls tick))
    refused "a tick declares no clobbers" "caller clobber" (checkProto [I tick {siClobbers=siClobbers panic}])
    refused "entry scratch registers cannot disappear" "implicit register" (checkProto [I tick {siImplicitDefs=[]}])
    refused "runtime event cannot stand in for the fuel boundary" "runtime event" (checkProto [I tick {siCalls=[Call.runtimeEvent Call.ApplyEntry]}])
    refused "apply cannot lose its staged head" "argument packet" (checkProto [I arg,I apply])
    refused "apply cannot inherit extra staged arguments" "argument packet" (checkProto [I headArg,I arg,I arg,I apply])
    refused "apply staging cannot cross a safepoint" "argument packet" (checkProto [I headArg,I tick,I arg,I apply])
    refused "apply staging cannot cross a label" "argument packet" (checkProto [I headArg,ILabel (Label "branch"),I arg,I apply])
    refused "orphaned staged arguments are refused" "argument packet" (checkProto [I headArg])
    refused "panic takes a message object, not a callable entry" "operand/target" (checkProto [I panic {siUses=[OCode (CodeSymbol "message")]}])
    refused "panic cannot treat a code address as a string object" "operand/target" (checkProto [I panic {siUses=[OAddr (CodeAddress (CodeSymbol "message"))]}])
    let entryOp=plainOpcode (Opcode.Common Opcode.EntryStatic) [] []
    if abi==Calling.RiscV then check "only RISC-V supports the static entry contract" (checkProto [I entryOp]==Right ())
      else refused "hosted entries cannot become static" "operand/target" (checkProto [I entryOp])
  let code=CodeSymbol "same-spelling"
      addr=StaticObject "same-spelling"
      direct=right (Calling.selectTransfer Calling.X86_64 (Calling.FprCall Calling.TicksFuel) Calling.DiscardResult code [] Nothing
        ((plainOpcode (Opcode.X64 Opcode.Call) [] []) {siFlags=FlagsDef}))
      right=either error id
  refused "data references cannot be direct call targets" "code target"
    (Calling.checkTransfers Calling.X86_64 "roles" [I direct {siUses=[OAddr addr]}])
  check "code addresses preserve spelling without becoming direct-call operands" (addressName (CodeAddress code)==codeName code)
  refused "empty direct symbols are refused before rendering" "empty code symbol"
    (Calling.selectTransfer Calling.X86_64 (Calling.FprCall Calling.NoFuel) Calling.DiscardResult (CodeSymbol "") [] Nothing (plain "call" [] []))
