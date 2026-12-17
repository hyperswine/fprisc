# Use NUL delimiters for filenames, and order by path component for manifest parity.
canonical path =
  ProcessResult status out err = unwrap (Proc.runNow (ProcessSpec ["realpath",path] "" [] "" 0));
  if status == 0 and String.endsWith "\n" out then String.sub out 0 (String.len out - 1) else error "cannot resolve {path}: {err}".
# SDKs, GHC documentation and package caches can all be read-only. Streams
# leave no transaction lock alongside an input.
readFileBytes path =
  reader = unwrap (Stream.openRead path 65536);
  (result,next) = Stream.foldChunks (fn acc b -> b :: acc) [] reader;
  _ = unwrap (Stream.closeRead next);
  Bytes.concat (List.rev (unwrap result)).
readText path = unwrap (Utf8.decode (readFileBytes (canonical path))).
key path = Hex.encode (unwrap (Utf8.encode (String.replace "/" (String.fromCode 0) path))).
fromKey text = String.replace (String.fromCode 0) "/" (unwrap (Utf8.decode (unwrap (Hex.decode text)))).
ordered names =
  ProcessResult status sorted why = unwrap (Proc.runNow (ProcessSpec ["sort"] "" [("LC_ALL","C")] (String.join "\n" (List.map key names)) 0));
  if status != 0 then error "sorting toolchain paths failed: {why}" else
    List.map fromKey (List.filter (fn s -> s != "") (String.split 10 sorted)).
files prefix =
  ProcessResult code paths err = unwrap (Proc.runNow (ProcessSpec ["find",".","-type","f","-print0"] prefix [] "" 0));
  if code != 0 then error "listing {prefix} failed: {err}" else
    ordered (List.map (fn p -> String.sub p 2 (String.len p - 2)) (List.filter (fn p -> p != "") (String.split 0 paths))).
