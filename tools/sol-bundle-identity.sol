# Existing bundle IDs hash ASCII JSON with sorted keys and a space after
# commas and colons. Keep that wire representation stable across installers.
profile sol, effects.
Ops = use "../sol/lib/ops".
hex n = String.sub "0123456789abcdef" n 1.
escaped16 n = "\\u{hex (n / 4096)}{hex (n / 256 % 16)}{hex (n / 16 % 16)}{hex (n % 16)}".
escape c = case c of
    8 -> "\\b" | 9 -> "\\t" | 10 -> "\\n" | 12 -> "\\f" | 13 -> "\\r"
  | 34 -> "\\\"" | 92 -> "\\\\"
  | _ -> if and (c >= 32) (c < 127) then String.fromCode c else
    if c <= 65535 then escaped16 c else
    n = c - 65536; escaped16 (55296 + n / 1024) + escaped16 (56320 + n % 1024).
quote text = "\"" + String.join "" (List.map escape (String.codes text)) + "\"".
identity runner pairs =
  encoded = "[" + quote runner + ", \{" + String.join ", " pairs + "}]";
  Hex.encode (Sha256.bytes (unwrap (Utf8.encode encoded))).
# A source snapshot can declare its own file order. Keep that order in both
# manifests and sort only the separate inventory used for the identity.
block open close lines =
  if lines == [] then open + close else open + "\n    " + String.join ",\n    " lines + "\n  " + close.
metadata : String -> String -> String -> String -> String -> List String -> List String -> Unit
  | coeffect Ops.Workspace | effect Ops.FileWrite.
metadata id version runner system machine named names =
  bundle = get Ops.Workspace;
  files = block "[" "]" (List.map quote names);
  hashes = block "\{" "}" named;
  source = "\{\n  \"files\": {files}\n}\n";
  manifest = String.join "\n" ["\{","  \"format\": 1,","  \"version\": {quote version},",
    "  \"bundle_id\": {quote id},","  \"binary_sha256\": {quote runner},","  \"source_sha256\": {hashes},",
    "  \"host\": \{","    \"system\": {quote system},","    \"machine\": {quote machine}","  },",
    "  \"libraries\": [","    \"core\",","    \"std\",","    \"sol\"","  ],",
    "  \"dependencies\": \"See docs/archive/2026-10-29-SOL-INSTALLATION.md\"","}",""];
  unwrap (perform Ops.FileWrite.writeText "{bundle}/source/bundle-source.json" source
    |>? (fn _ -> perform Ops.FileWrite.writeText "{bundle}/manifest.json" manifest)).
# Sort hex-encoded UTF-8 keys in the C locale. The space delimiter sorts
# before every hex digit, so a path prefix sorts before its extensions.
row pair = (name,digest) = pair; Hex.encode (unwrap (Utf8.encode name)) + " " + digest.
decode line = case String.split 32 line of
    [key,digest] -> quote (unwrap (Utf8.decode (unwrap (Hex.decode key)))) + ": " + quote digest
  | _ -> error "invalid sorted bundle entry".
entries rows = List.map decode (List.filter (fn s -> s != "") (String.split 10 rows)).
# "Sol 0.18.0-dev (scripting API 1)" names its bundles sol-0.18.0-dev-api1-...
release version = case String.split 32 version of
    ["Sol",number,"(scripting","API",api] -> "sol-{number}-api{String.slice api 0 (String.len api - 1)}"
  | _ -> error "unexpected runner version {version}".

build : String -> String -> String -> String -> String -> (String,String)
  | coeffect Ops.Workspace | effect Ops.FileRead, Ops.FileWrite, Ops.Process.
build version system machine paths reference =
  names = List.filter (fn path -> path != "") (String.split 0 (unwrap (perform Ops.FileRead.readText paths)));
  case String.split 10 (String.trim (unwrap (perform Ops.FileRead.readText reference))) of
    runner :: digests ->
      if List.len names != List.len digests then error "bundle digest count mismatch" else
        pairs = List.zip names digests;
        rows = String.join "\n" (List.map row pairs);
        # Repeated paths appear once in the hash object, in first-seen order.
        ProcessResult uniqueStatus unique uniqueErr = unwrap (perform Ops.Process.run (ProcessSpec ["awk","!seen[$1]++"] "" [("LC_ALL","C")] rows 0));
        spec = ProcessSpec ["sort"] "" [("LC_ALL","C")] unique 0;
        ProcessResult status out err = unwrap (perform Ops.Process.run spec);
        if uniqueStatus != 0 then error "deduplicating paths failed: {uniqueErr}" else if status != 0 then error "sort failed: {err}" else
          hash = identity runner (entries out);
          id = "{release version}-{String.lower system}-{machine}-{String.sub hash 0 16}";
          _ = metadata id version runner system machine (entries unique) names;
          (id,runner)
  | _ -> error "missing runner hash".
>! case args Unit of [bundle,version,system,machine,paths,reference] ->
    with bundle as Ops.Workspace in handle
        Ops.FileRead.readText p -> Ops.transactionalRead p
      | Ops.FileRead.exists p -> exists p
      | Ops.FileWrite.writeText p text -> Ops.transactionalWrite p text
      | Ops.FileWrite.remove p -> Ops.transactionalRemove p
      | Ops.Process.run spec -> Ops.liveProcess spec
    in {
      (id,runner) = build version system machine paths reference;
      _ = print id; print runner
    }
  | _ -> error "expected BUNDLE VERSION SYSTEM MACHINE PATHS DIGESTS".
