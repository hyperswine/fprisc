# The standalone RV64 image: `make bare-metal` links the core runtime with
# machine/virt, whose timer and doorbell are a raw FP-RISC unit, and QEMU boots
# it. Six things are held here that nothing else links:
#  - the image has every symbol it needs (memshim.c's strlen, rawunit.c's
#    adapters) and runs through `make bare-metal-run`;
#  - a raw unit's I32 operations agree with C for every pair of a table that
#    includes bit 31, plus signed Int division and promoted operands;
#  - the conversions stay inline, and the allocating ones stay refused;
#  - a hash map's sixteen-way nodes keep their shape on a 32-bit word: the same
#    program sends one to another actor and back on RV32 (`XLEN=32`) and RV64
#    (tests/baremetal/map_send.fpr), and reads the halves of an I64;
#  - clocks and deadlines go on when the count of milliseconds outgrows a small
#    Int on RV32, after 12.4 days (tests/baremetal/late_clock.fpr);
#  - the scripts that load and serve the Tang Nano still load: a name the prelude
#    took later stopped them, and no check runs a board.
# Needs riscv64-unknown-elf-gcc, qemu-system-riscv64 and qemu-system-riscv32.
# Under CI they must be there; elsewhere the check says it was skipped.
H = use "helpers".
have tool = ProcessResult code _ _ = H.call ["sh","-c","command -v {tool}"] [] 5000; code == 0.
ok what (ProcessResult code out err) = if code == 0 then out + err else error "{what}: exit {code}\n{out}{err}".
refuses root work env name body why =
  src = "{work}/{name}.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode ("profile builtin.\n" + body)));
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=bare-metal","--profile=builtin","--raw","--lib","--export=f",src,"{work}/{name}.s"] env 120000;
  if code != 0 and String.contains why (out + err) then Unit else error "raw {name}: want a refusal naming {why}, got exit {code}\n{out}{err}".
exports = ["floorDiv","promoteAdd","promoteSub","promoteMul","promoteDiv","signed","unsigned","register","store","truncated","add","sub","mul","andBits","orBits","xorBits","notBits","negate",
  "eq","ne","lt","gt","le","ge","ltU","gtU","leU","geU","shl","shr","sar","testBit"].
# what the unit may still call: everything else is selected in place
outOfLine = ["add","sub","mul","div","I32truncN","I32mul","I32shl","I32shrU","I32shr","I32testBit","memread32","memwrite32"].
called line = case String.split 32 (String.trim (String.replace "\t" " " line)) of
  "call" :: rest -> (case List.rev rest of sym :: _ -> [sym] | [] -> [])
| "tail" :: rest -> (case List.rev rest of sym :: _ -> [sym] | [] -> [])
| _ -> [].
checkIndexed root work env arch =
  src = "{root}/tests/tangnano20k_stress/sieve.fpr";
  asm = "{work}/sieve-{arch}.s";
  control = "{work}/boxed-{arch}.s";
  args path = ["{root}/fpr","compile","--system=bare-metal","--profile=builtin","--target={arch}",src,path];
  _ = ok "manual {arch} indexed sieve" (H.call (args asm) env 120000);
  enabled = readPath asm;
  _ = ok "manual {arch} boxed sieve" (H.call (args control) ([("FPR_NO_INDEXED_MEMORY","1")] + env) 120000);
  boxed = readPath control;
  adapters = ["_x24mem_x2eread8at","_x24mem_x2ewrite8at"];
  if String.contains "typed-ir {arch} " enabled and List.all (fn n -> String.contains n enabled and not (String.contains n boxed)) adapters
    then Unit else error "manual {arch} sieve did not select indexed byte reads and writes".
check u = root = H.root Unit; work = tempDir "fpr-bare-metal";
  sol = H.envOr "FPR_CHECK_SOL" "sol";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  _ = checkIndexed root work env "rv32";
  _ = checkIndexed root work env "rv64";
  _ = List.map (fn n -> ok "machine/tangnano20k/{n}.sol loads" (H.call [sol,"--check","{root}/machine/tangnano20k/{n}.sol"] env 60000)) ["board-host","examples"];
  raw = "{work}/raw_i32.s";
  _ = ok "raw I32 unit" (H.call ["{root}/fpr","compile","--system=bare-metal","--profile=builtin","--raw","--lib",
    "--export=" + String.join "," (List.map (fn n -> "{n}:ri_{n}") exports),"{root}/tests/baremetal/raw_i32.fpr",raw] env 240000);
  adapters = List.filter (fn s -> String.contains "x24arc" s) (List.concat (List.map called (String.lines (readPath raw))));
  extra = List.filter (fn s -> not (List.any (fn n -> String.endsWith ("x2e" + n) s) outOfLine)) adapters;
  _ = (if adapters != [] and extra == [] then Unit else error "raw I32 unit: adapter calls {extra} are not inline (of {adapters})");
  _ = refuses root work env "toIntU" "f : I64 -> Int .\nf x = I32.toIntU (I32.truncNI64 x).\n" "I32.toIntU";
  _ = refuses root work env "toF64" "f : I64 -> F64 .\nf x = I32.toF64 (I32.truncNI64 x).\n" "F32/F64";
  timed ms target prog tag more = H.call (["make","-C",root,target,"FPRC={root}/fpr","SOL={sol}","HARTS=2","PROG={prog}","BUILD={work}/{tag}","IMAGE={work}/{tag}.elf"] + more) env ms;
  make target prog tag more = timed 600000 target prog tag more;
  hello = ok "make bare-metal-run" (make "bare-metal-run" "tests/baremetal/hello.fpr" "hello" []);
  _ = (if String.contains "BARE METAL BOOTS" hello then Unit else error "the image did not print its line:\n{hello}");
  sent bits = ok "make bare-metal-run XLEN={bits}" (make "bare-metal-run" "tests/baremetal/map_send.fpr" "send{bits}" ["XLEN={bits}"]);
  _ = List.map (fn bits -> out = sent bits; if String.contains "300 300 True Some v3 None" out and String.contains "4294967295 2147483648 5" out and String.contains "MAPS SENT" out then Unit
    else error "rv{bits}: a map sent to another actor did not come back whole:\n{out}") ["32","64"];
  # with the old deadline it waits for ever, so not for long
  late = ok "make bare-metal-run, a late clock" (timed 180000 "bare-metal-run" "tests/baremetal/late_clock.fpr" "late"
    ["XLEN=32","EXTRA_RT=tests/baremetal/late_clock.c","FPR_LAYOUT_CFLAGS=-DFPR_SCHED_PROBE"]);
  _ = (if String.contains "True True True True True True True LATE CLOCK" late then Unit else error "rv32 after 12.4 days:\n{late}");
  probed = ok "raw I32 image" (make "bare-metal-run" "tests/baremetal/hello.fpr" "probe"
    ["EXTRA_RT={raw} tests/baremetal/raw_i32_probe.c","EXTRA_LDFLAGS=-Wl,--wrap=fpr_fn_main"]);
  if String.contains "RAW INT HOLDS" probed and String.contains "RAW I32 HOLDS" probed and String.contains "BARE METAL BOOTS" probed
    then print "bare metal: image links and boots, raw Int and I32 probes passed, conversions inline, maps whole on both widths, clocks past 12.4 days PASS"
  else error "raw I32 image:\n{probed}".
main : unsafe Unit -> Unit.
main u = missing = List.filter (fn t -> not (have t)) ["riscv64-unknown-elf-gcc","qemu-system-riscv64","qemu-system-riscv32"];
  if missing == [] then check Unit
  else if H.envOr "CI" "" == "" then print "bare metal: SKIPPED, no {missing}" else error "bare metal: CI has no {missing}".
>! main Unit.
