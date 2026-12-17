B = use "../sol/lib/build".
systemLibrary path = String.startsWith "/usr/lib/" path or String.startsWith "/System/" path.
base path = List.last (String.split 47 path).
parent path = parts = String.split 47 path; dir = String.join "/" (List.take (List.len parts - 1) parts); if dir == "" then "/" else dir.
trimNewline out = if String.endsWith "\n" out then String.sub out 0 (String.len out - 1) else out.
isImage path =
  reader = unwrap (Stream.openRead path 4);
  (read,next) = Stream.readChunk reader;
  _ = unwrap (Stream.closeRead next);
  case unwrap read of EndBytes -> False | ChunkBytes bytes ->
    List.has (Hex.encode bytes) ["cffaedfe","cefaedfe","feedfacf","feedface","cafebabe","bebafeca","cafebabf","bfbafeca"].
architectures path = String.words (B.query ["lipo","-archs",path]).
otool arch flag path = List.drop 1 (String.lines (B.query ["otool","-arch",arch,flag,path])).
dependencies arch path =
  ids = List.map String.trim (otool arch "-D" path);
  rows = List.map (fn line -> entry = String.trim line; n = String.indexOf " (compatibility" entry;
    if n < 0 then entry else String.sub entry 0 n) (otool arch "-L" path);
  List.filter (fn dep -> dep != "" and not (List.has dep ids)) rows.
rpaths arch path =
  (_,paths) = List.fold (fn state raw ->
    (pending,found) = state;
    line = String.trim raw;
    if String.startsWith "cmd " line then (line == "cmd LC_RPATH",found)
    else if pending and String.startsWith "path " line then
      end = String.indexOf " (offset " line;
      if end < 5 then error "invalid LC_RPATH in {path}: {line}" else (False,String.sub line 5 (end - 5) :: found)
    else (pending,found)) (False,[]) (otool arch "-l" path);
  List.rev paths.
