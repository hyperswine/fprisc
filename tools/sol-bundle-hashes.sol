# Relative source paths are NUL-delimited so names can contain newlines.
profile sol, effects.
D = use "../sol/lib/digest".
Ops = use "../sol/lib/ops".
# Effect.traverse stops where a caller's handler exits (a fallback policy can refuse)
E = use "std/effect".
# Exact-byte streaming is a separate operation from reading inventory text.
FileDigest = Effect { sha256 : String -> Result String String }.

files : String -> List String | coeffect Ops.Workspace | effect Ops.FileRead.
files inventory =
  bundle = get Ops.Workspace;
  names = List.filter (fn path -> path != "") (String.split 0 (unwrap (perform Ops.FileRead.readText inventory)));
  "{bundle}/fpr" :: List.map (fn name -> "{bundle}/source/{name}") names.
# Streams require a regular file. Resolve links only when the direct open fails.
digest : String -> String | effect FileDigest, Ops.Process.
digest path = case perform FileDigest.sha256 path of
    Ok hash -> hash
  | Err why ->
      ProcessResult status out _ = unwrap (perform Ops.Process.run (ProcessSpec ["realpath",path] "" [] "" 0));
      if status != 0 then error "cannot resolve {path}: {why}" else
        resolved = String.sub out 0 (String.len out - 1);
        unwrap (perform FileDigest.sha256 resolved).
verify : List String -> List String -> Unit | effect FileDigest, Ops.Process.
verify paths expected =
  if List.len paths != List.len expected then error "bundle digest count mismatch" else
    _ = E.traverse (fn pair -> (path,want) = pair;
      if digest path == want then Unit else error "bundle digest mismatch: {path}") (List.zip paths expected);
    Unit.
>! handle
    FileDigest.sha256 path -> D.sha256File path
  | Ops.Process.run spec -> Ops.liveProcess spec
  | Ops.FileRead.readText path -> Ops.transactionalRead path
  | Ops.FileRead.exists path -> exists path
  in {
    case args Unit of
      [bundle,inventory] -> with bundle as Ops.Workspace in {
        _ = List.each (fn path -> print (digest path)) (files inventory); Unit
      }
    | ["verify",bundle,inventory,reference] -> with bundle as Ops.Workspace in {
        verify (files inventory) (String.split 10 (String.trim (unwrap (perform Ops.FileRead.readText reference))))
      }
    | _ -> error "expected BUNDLE INVENTORY or verify BUNDLE INVENTORY REFERENCE"
  }.
