# Compare every generated C3 Wi-Fi layout field with the pinned Rust ABI.
#
#   fpr sol check_wifi_layout.sol ESP_WIFI_SYS_CHECKOUT [--prefix PREFIX] [--rustc RUSTC]
#
# --prefix is the RV32 GNU tool prefix (default riscv32-esp-elf-); rustc needs the
# riscv32imc-unknown-none-elf target.
A = use "audit".
G = use "generate_wifi".
CLI = use "../../../../../sol/lib/cli".

runChecked argv = status = unwrap (Proc.streamNow (ProcessSpec argv "" [] "" 0));
  if status == 0 then Unit else error "Command {argv} returned non-zero exit status {status}.".
resolved path = ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["realpath", path] "" [] "" 0));
  if code == 0 then String.trim out else error "realpath {path}: {String.trim err}".
word i blob = case Bytes.u32le (i * 4) blob of Some v -> str v | None -> "None".
bytesAt i blob = case Bytes.slice (i * 4) 4 blob of Ok b -> b | Err e -> Bytes.empty Unit.

check : unsafe String -> String -> String -> String -> Unit .
check package cc objcopy rustc =
  _ = A.verifyPackage (A.radioDir (A.findRoot Unit)) package;
  source = "{package}/esp-wifi-sys-esp32c3/src";
  b = G.bindingsOf package;
  perStruct = List.map (fn name -> fs = G.fields b name;
      (List.concat [["sizeof({name})", "_Alignof({name})"], List.map (fn f -> (field, ty) = f; "offsetof({name}, {field})") fs],
       List.concat [["size_of::<{name}>()", "align_of::<{name}>()"], List.map (fn f -> (field, ty) = f; "offset_of!({name}, {field})") fs])) G.structs;
  cTypes = List.concat (List.map (fn p -> (c, r) = p; c) perStruct);
  rustTypes = List.concat (List.map (fn p -> (c, r) = p; r) perStruct);
  work = tempDir "fpr-c3-wifi-abi-";
  _ = writeNow "{work}/wifi_config.h" (G.header b + "\n");
  _ = writeNow "{work}/layout.c" ("#include \"wifi_config.h\"\n"
        + "__attribute__((section(\".fpr_abi\"), used))\n"
        + "const uint32_t layout[] = \{\n    {String.join ",\n    " cTypes}\n};\n");
  _ = writeNow "{work}/layout.rs" ("#![no_std]\n#![allow(warnings)]\n"
        + "#[path = \"{source}/c_types.rs\"] mod c_types;\n"
        + "#[path = \"{source}/include.rs\"] mod bindings;\n"
        + "use bindings::*;\nuse core::mem::\{size_of, align_of, offset_of};\n"
        + "#[link_section = \".fpr_abi\"]\n#[no_mangle]\n#[used]\n"
        + "pub static LAYOUT: [u32; {List.len rustTypes}] = [\n    {String.join ",\n    " (List.map (fn x -> x + " as u32") rustTypes)}\n];\n");
  _ = runChecked [cc, "-std=c11", "-march=rv32imc", "-mabi=ilp32", "-ffreestanding",
                  "-Wall", "-Wextra", "-Werror", "-c", "{work}/layout.c", "-o", "{work}/c.o"];
  _ = runChecked [rustc, "--edition=2021", "--crate-type=lib", "--emit=obj",
                  "--target=riscv32imc-unknown-none-elf", "{work}/layout.rs", "-o", "{work}/rust.o"];
  observed = List.map (fn language -> blob = "{work}/{language}.bin";
      _ = runChecked [objcopy, "--dump-section", ".fpr_abi={blob}", "{work}/{language}.o"];
      unwrap (readBytes blob)) ["c", "rust"];
  cBlob = observed ! 0;
  rustBlob = observed ! 1;
  _ = (if Bytes.toList cBlob == Bytes.toList rustBlob then Unit else
        bad = List.filter (fn i -> Bytes.toList (bytesAt i cBlob) != Bytes.toList (bytesAt i rustBlob)) (List.range 0 (List.len cTypes - 1));
        case bad of
            i :: rest -> error "{cTypes ! i}: C {word i cBlob}, Rust {word i rustBlob}"
          | [] -> error "ABI section lengths differ");
  print "C3 Wi-Fi ABI PASS: {List.len G.structs} structs, {List.len cTypes} RV32 layout checks".

usage = "usage: check_wifi_layout.sol [-h] [--prefix PREFIX] [--rustc RUSTC] package".
help = "{usage}\n\nCompare every generated C3 Wi-Fi layout field with the pinned Rust ABI.\n\npositional arguments:\n  package\n\noptions:\n  -h, --help       show this help message and exit\n  --prefix PREFIX\n  --rustc RUSTC".
usageError message = A.die 2 "{usage}\ncheck_wifi_layout.sol: error: {message}".

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse [CLI.Option "help" "h" CLI.Switch, CLI.Option "prefix" "" CLI.One, CLI.Option "rustc" "" CLI.One] (args Unit) of
      Ok p -> p | Err e -> usageError e);
  prefix = CLI.valueOr "riscv32-esp-elf-" "prefix" parsed;
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [package] -> check (resolved package) "{prefix}gcc" "{prefix}objcopy" (CLI.valueOr "rustc" "rustc" parsed)
    | [] -> usageError "the following arguments are required: package"
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 1 more)}".

>! entry Unit.
