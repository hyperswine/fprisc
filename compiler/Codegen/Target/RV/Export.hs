{-# OPTIONS_GHC -Werror=incomplete-patterns #-}
-- Final assembly for an already checked RV64 C adapter. No source types,
-- argument-bank counting, arity admission or placement decisions live here.
module Codegen.Target.RV.Export (LoweredAdapter, lowerAdapter, lowerWord32, adapterAssembly, loweredStack, loweredHeap, renderAdapter, adapterStack, adapterHeap) where
import Codegen.Export.Plan
import Codegen.Selected (Phys(..),CodeSymbol(..))
import qualified Codegen.Stack as Stack
import qualified Codegen.Heap as Heap

-- Rendering and admission consume the same ordered adapter transfers. A
-- conversion that calls the runtime is visible to both resource analyses.
data Step = Asm String | Runtime CodeSymbol | Implementation CodeSymbol

-- Keep the transfer stream shared across the renderer and both proofs.
-- The evidence fields are lazy when a build only needs assembly.
data LoweredAdapter = LoweredAdapter
  { adapterAssembly :: [String]
  , loweredStack :: Stack.Frame
  , loweredHeap :: Heap.Equation
  }

lowerAdapter :: CheckedAdapter -> LoweredAdapter
lowerAdapter = lowerWith False

-- Only used after wordProgram has excluded stack, float and tagged transfers.
lowerWord32 :: CheckedAdapter -> LoweredAdapter
lowerWord32 = lowerWith True

lowerWith :: Bool -> CheckedAdapter -> LoweredAdapter
lowerWith narrow checked = LoweredAdapter (map render steps) stack heap
  where
    plan = adapterPlan checked
    CExportSymbol public = adapterPublic plan
    symbol = CodeSymbol public
    bytes = toInteger (frameBytes (adapterFrame plan))
    steps = adapterSteps narrow checked
    implementations = [target | Implementation target <- steps]
    runtime = [target | Runtime target <- steps]
    boundary target = "runtime:" ++ codeName target
    stack = Stack.Frame symbol bytes [Stack.Edge target bytes | target <- implementations]
      (map boundary runtime)
    demands = [(target,Heap.runtimeDemand target) | target <- runtime]
    heap = Heap.Equation (Heap.Entry symbol)
      (foldr Heap.plus Heap.zero [d | (_,Just d) <- demands])
      (map Heap.Entry implementations) [] [boundary target | (target,Nothing) <- demands]
    render (Asm line) = line
    render (Runtime target) = "    call " ++ codeName target
    render (Implementation target) = "    call " ++ codeName target

renderAdapter :: CheckedAdapter -> [String]
renderAdapter = adapterAssembly . lowerAdapter

adapterStack :: CheckedAdapter -> Stack.Frame
adapterStack = loweredStack . lowerAdapter

adapterHeap :: CheckedAdapter -> Heap.Equation
adapterHeap = loweredHeap . lowerAdapter

uniformHelper :: String -> CKind -> String
uniformHelper direction kind="fpr_fn__x24arc_x2euniform"++direction++case kind of
  KWord->"Word";KAddr->"Addr";KF64->"F64";KF32->"F32"
  _->error "checked RV64 export: non-raw uniform conversion"

adapterSteps :: Bool -> CheckedAdapter -> [Step]
adapterSteps narrow checked=
  map Asm [ "",
    "# export "++public++" -> "++entry++" ("++unwords (map show (signatureParams sig))++" -> "++show (signatureResult sig)++")",
    "    .section .text."++public++",\"ax\",@progbits",
    "    .balign 4", "    .globl "++public, public++":",
    "    addi sp, sp, -"++show bytes,
    (if narrow then "    sw ra, " else "    sd ra, ")++show saved++"(sp)"
  ]++(if adapterUniform plan then uniformArguments else concatMap argument (adapterArguments plan))
   ++[Implementation (CodeSymbol entry)]++result (adapterResult plan)
   ++map Asm [(if narrow then "    lw ra, " else "    ld ra, ")++show saved++"(sp)","    addi sp, sp, "++show bytes,"    ret"]
  where
    plan=adapterPlan checked
    CExportSymbol public=adapterPublic plan
    FprEntrySymbol entry=adapterEntry plan
    sig=adapterSignature plan
    AdapterFrame bytes saved=adapterFrame plan
    args=adapterArguments plan
    slot arg=16+8*argumentPosition arg
    -- Every C argument is saved before any allocating conversion can clobber
    -- either input bank. Every converted argument is then saved before the
    -- native register/hart-cell transfer, which runs without intervening calls.
    uniformArguments=concatMap stage args++concatMap box args++concatMap transfer args
    stage arg=map Asm $ (case argumentSource arg of
        FloatArgument n->["    "++(if argumentKind arg==KF32 then "fmv.x.w " else "fmv.x.d ")++"t0, fa"++show n]
        src->sourceWord "t0" src)
      ++["    sd t0, "++show (slot arg)++"(sp)"]
    box arg=[Asm ("    ld a0, "++show (slot arg)++"(sp)")]
      ++convert "a0" (argumentConversion arg)
      ++[Asm ("    sd a0, "++show (slot arg)++"(sp)")]
    transfer arg=map Asm $ case argumentDestination arg of
      NativeRegister (Phys dst)->["    ld "++dst++", "++show (slot arg)++"(sp)"]
      NativeCell j->["    ld t0, "++show (slot arg)++"(sp)","    sd t0, "++show (8*(1+j))++"(tp)"]
    argument arg=case argumentDestination arg of
      NativeCell j->map Asm (sourceWord "t1" (argumentSource arg))++convert "t1" (argumentConversion arg)
        ++[Asm ("    sd t1, "++show (8*(1+j))++"(tp)")]
      NativeRegister (Phys dst)->case argumentSource arg of
        FloatArgument n->[Asm ("    "++floatBits (argumentConversion arg)++dst++", fa"++show n)]
        src->map Asm (sourceWord dst src)++convert dst (argumentConversion arg)
    sourceWord dst source=case source of
      IntegerArgument n->["    mv "++dst++", a"++show n | dst/="a"++show n]
      StackWord n->["    ld "++dst++", "++show (bytes+8*n)++"(sp)"]
      FloatArgument _->error "checked RV64 export: floating source for a word load"
    floatBits F64Bits="fmv.x.d "
    floatBits F32Bits="fmv.x.w "
    floatBits _=error "checked RV64 export: non-float conversion for a floating source"
    convert reg c=case c of
      WordIdentity->[]
      TagInt->map Asm ["    slli "++reg++", "++reg++", 1","    ori "++reg++", "++reg++", 1"]
      BoxBool->map Asm ["    snez "++reg++", "++reg,"    slli "++reg++", "++reg++", 8","    ori "++reg++", "++reg++", 10"]
      BoxUnit->map Asm ["    li "++reg++", 2"]
      F64Bits->error "checked RV64 export: floating conversion for a word source"
      F32Bits->error "checked RV64 export: floating conversion for a word source"
      BoxRaw kind | reg=="a0"->[Runtime (CodeSymbol (uniformHelper "Box" kind))]
                  | otherwise->error "checked RV64 export: uniform argument was not staged"
    result c=case c of
      ReturnWord->[]
      UntagInt->map Asm ["    srai a0, a0, 1"]
      UnboxBool->map Asm ["    srai a0, a0, 8"]
      ReturnF64->map Asm ["    fmv.d.x fa0, a0"]
      ReturnF32->map Asm ["    fmv.w.x fa0, a0"]
      UnboxRaw kind rest->[Runtime (CodeSymbol (uniformHelper "Unbox" kind))]++result rest
