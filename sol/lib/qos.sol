# Immediate SDK commands for a project directory. Both streams are returned
# so callers can inspect host diagnostics as well as application output.
P = use "proc".
buildAt dir = P.output (Proc.runNow (P.withTimeout 900000 (P.inDir dir (P.spec ["qos","build"])))).
runAt dir options = Proc.runNow (P.withTimeout 900000 (P.inDir dir (P.spec (["qos","run","."] + options)))).
