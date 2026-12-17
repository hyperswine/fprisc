# Immediate Unix filesystem operations. Each path is one argv element.
# Nonzero utility exits and process failures propagate through Result.
P = use "proc".
run argv = P.output (Proc.runNow (P.spec argv)).
mkdirParents path = mapOk (fn _ -> Unit) (run ["mkdir","-p","--",path]).
copyPreserving source destination =
  mapOk (fn _ -> Unit) (run ["cp","-p","--",source,destination]).
symlink target link = mapOk (fn _ -> Unit) (run ["ln","-s","--",target,link]).
# Strip only readlink's terminating newline. A target can contain whitespace.
readLink path = mapOk (fn out -> String.slice out 0 (String.len out - 1)) (run ["readlink","--",path]).
removeIfExists path = mapOk (fn _ -> Unit) (run ["rm","-f","--",path]).
# Fresh observations of files changed by children outside the Sol transaction.
testNow flag path = case Proc.runNow (P.spec ["test",flag,path]) of
  Ok (ProcessResult 0 _ _) -> Ok True
| Ok (ProcessResult 1 _ _) -> Ok False
| Ok (ProcessResult code _ err) -> Err "test {flag} exited {code}: {err}"
| Err why -> Err why.
existsNow path = testNow "-e" path.
isFileNow path = testNow "-f" path.
isDirNow path = testNow "-d" path.
