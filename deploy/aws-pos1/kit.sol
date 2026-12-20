# deploy/aws-pos1/kit.sol -- what provision, deploy, allow-my-ip and
# grafana-cloud share.  Every script runs from the fprisc checkout's root:
#
#   ./fpr sol deploy/aws-pos1/provision.sol
#
# Commands are structured argv all the way to exec(3): no shell on this side,
# and on the instance each step is its own ssh command (one kept connection).
# Anything secret or many-lined goes over a command's stdin, never its argv.
B = use "../../sol/lib/build".
P = use "../../sol/lib/proc".

dir = "deploy/aws-pos1".
stateFile = "{dir}/state.env".
secretsFile = "secrets.env".

# ---- KEY=VALUE files (state.env, secrets.env) ---------------------------------
# blank lines and # comments are skipped; a value may be quoted
pairs text = List.filter keepLine (String.lines text) |> List.map pairOf.
keepLine l = String.contains "=" l and not (String.startsWith "#" (String.trim l)).
pairOf l = i = String.indexOf "=" l;
  if i < 0 then (l, "") else (String.trim (String.slice l 0 i), unquote (String.trim (String.slice l (i + 1) (String.len l)))).
unquote v = if String.len v >= 2 and (String.startsWith "\"" v and String.endsWith "\"" v) then String.slice v 1 (String.len v - 1) else v.
keyOf kv = (k, v) = kv; k.
valueOf kv = (k, v) = kv; v.
value key ps = case List.filter (fn kv -> keyOf kv == key) ps of
    kv :: _ -> valueOf kv
  | [] -> "".
need key ps what = case value key ps of
    "" -> error "{key} is missing from {what}"
  | v -> v.
line kv = "{keyOf kv}={valueOf kv}\n".
render ps = String.join "" (List.map line ps).

load path = if B.testPath "-f" path then pairs (readPath path) else error "no {path}: run ./fpr sol {dir}/provision.sol first".
state u = load stateFile.

# ---- AWS (the CLI, its text output) ---------------------------------------------
region u = B.setting "REGION" "ap-southeast-2".
awsArgv argv = ["aws","--profile",B.setting "AWS_PROFILE" "fprisc","--region",region Unit,"--output","text"] + argv.
aws argv = B.query (awsArgv argv).
# a describe that answers "None" or fails is absence, not an error
awsMaybe argv = case Proc.runNow (P.spec (awsArgv argv)) of
    Ok (ProcessResult 0 out _) -> (case String.trim out of "None" -> "" | t -> t)
  | _ -> "".

myAddress u = B.query ["curl","-fsS","https://checkip.amazonaws.com"].

# ---- the instance ------------------------------------------------------------
sshOptions st = ["-i",need "SSH_KEY" st "state.env","-o","StrictHostKeyChecking=accept-new","-o","ConnectTimeout=10",
                 "-o","ControlMaster=auto","-o","ControlPath=/tmp/pos1-ssh-%C","-o","ControlPersist=120"].
login st = "ec2-user@{need "PUBLIC_IP" st "state.env"}".
ssh st argv = ["ssh"] + sshOptions st + [login st] + argv.
# run on the instance, its output shown; a failure stops the script
remote st argv = B.command (ssh st argv).
# its output, trimmed
remoteQuery st argv = B.query (ssh st argv).
# did it succeed (for `test`, `id`, `rpm -q`)
remoteOk st argv = P.succeeded (Proc.runNow (P.spec (ssh st argv))).
# write `content` to a root-owned file on the instance, over stdin
remoteFile st mode path content = case Proc.runNow (P.withStdin content (P.spec (ssh st ["sudo","install","-m",mode,"-o","root","-g","root","/dev/stdin",path]))) of
    Ok (ProcessResult 0 _ _) -> Unit
  | Ok (ProcessResult code out err) -> error "writing {path} on the instance: exit {code}: {err}"
  | Err why -> error "writing {path} on the instance: {why}".
copyUp st files target = B.command (["scp","-q"] + sshOptions st + files + ["{login st}:{target}"]).
