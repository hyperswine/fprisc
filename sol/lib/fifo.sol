# POSIX named pipes. The deadline covers opening the writer and delivery.
P = use "proc".
Unix = use "unix".
create path = mapOk (fn _ -> Unit) (Unix.run ["mkfifo","--",path]).
write timeoutMs path bytes | timeoutMs <= 0 = Err "FIFO writes require a positive timeout".
write timeoutMs path bytes =
  stage = P.spec ["/bin/sh","-c","test -p \"$1\" && exec cat > \"$1\"","sol-fifo",path];
  case Proc.pipeline (PipelineSpec [stage] (PipeBytes bytes) PipeDiscard (PipeCapture 4096) timeoutMs PipeFail) of
    Ok (PipelineResult 0 _ _ _) -> Ok Unit
  | Ok (PipelineResult code _ _ errors) -> Err "FIFO write to {path} exited {code}: {Utf8.decode (Bytes.concat errors)}"
  | Err why -> Err (str why).
