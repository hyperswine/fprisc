# Shared compiler invocation for builtin images and exported libraries.
B = use "../../sol/lib/build".
compile compiler source target flags =
  parts = String.split 47 target;
  dir = String.join "/" (List.take (List.len parts - 1) parts);
  parent = (if dir == "" then (if String.startsWith "/" target then "/" else ".") else dir);
  _ = B.command ["mkdir","-p",parent];
  B.command ([compiler,"compile","--system=bare-metal","--profile=builtin"] + flags + [source,target]).
>! case args Unit of
    "image" :: compiler :: source :: target :: flags -> compile compiler source target flags
  | "library" :: compiler :: source :: target :: exports :: flags ->
      # the raw ABI comes from the flags: --raw, or a --heap-budget unit
      compile compiler source target (flags + ["--lib","--export={exports}"])
  | _ -> error "usage: compile.sol image|library COMPILER SOURCE OUTPUT [EXPORTS for library] [FLAGS...]".
