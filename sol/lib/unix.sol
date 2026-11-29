# Immediate Unix filesystem operations. Each path is one argv element.
# Nonzero utility exits and process failures propagate through Result.
P = use "proc".
run argv = P.output (Proc.runNow (P.spec argv)).
mkdirParents path = mapOk (fn _ -> Unit) (run ["mkdir","-p","--",path]).
copyPreserving source destination =
  mapOk (fn _ -> Unit) (run ["cp","-p","--",source,destination]).
symlink target link = mapOk (fn _ -> Unit) (run ["ln","-s","--",target,link]).
# Strip only readlink's terminating newline. A target can contain whitespace.
readLink path = mapOk (fn out -> Str.slice out 0 (Str.len out - 1)) (run ["readlink","--",path]).
