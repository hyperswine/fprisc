# deploy/aws-pos1/grafana-cloud.sol -- connect the instance's Alloy to your
# Grafana Cloud stack and upload the POS v1 dashboard.  Run from the fprisc
# checkout:
#
#   ./fpr sol deploy/aws-pos1/grafana-cloud.sol
#
# Reads secrets.env at the checkout's root (gitignored; keep it mode 0600):
#
#   GRAFANA_URL=https://<stack>.grafana.net
#   GRAFANA_TOKEN=glsa_...         a service account token: reads the stack's
#                                  Prometheus/Loki endpoints, writes the dashboard
#   GRAFANA_WRITE_TOKEN=glc_...    an access policy token with metrics:write and
#                                  logs:write -- what Alloy pushes with
#
# A token never appears in a command line: curl reads its header from stdin,
# and the instance gets its env file over ssh's stdin (mode 0600, root).
K = use "kit".
B = use "../../sol/lib/build".
P = use "../../sol/lib/proc".
J = use "std/jsondoc".

base secrets = url = K.need "GRAFANA_URL" secrets K.secretsFile;
  if String.endsWith "/" url then String.slice url 0 (String.len url - 1) else url.

# curl with the service account's header on stdin; the body, or the reason
api secrets argv = header = "header = \"Authorization: Bearer {K.need "GRAFANA_TOKEN" secrets K.secretsFile}\"\n";
  unwrap (P.output (Proc.runNow (P.withStdin header (P.spec (["curl","-fsS","-K","-"] + argv))))).
json text = unwrap (J.parse text).
field key doc = case J.get key doc |>? J.text of
    Ok s -> s
  | Err _ -> (case J.get key doc |>? J.num of Ok n -> "{n}" | Err why -> error "grafana: {key}: {why}").

# a datasource's push target: its URL and numeric user
datasource secrets uid = doc = json (api secrets ["{base secrets}/api/datasources/uid/{uid}"]);
  (field "url" doc, field "basicAuthUser" doc).
trimSlash u = if String.endsWith "/" u then String.slice u 0 (String.len u - 1) else u.

dashboard secrets = doc = json (api secrets ["-X","POST","-H","Content-Type: application/json",
                                     "--data-binary","@{K.dir}/grafana/pos1-dashboard.json","{base secrets}/api/dashboards/db"]);
  print "dashboard: {field "status" doc} {base secrets}{field "url" doc}".

resultCount secrets path query = doc = json (api secrets ["-G","{base secrets}/api/datasources/proxy/uid/{path}","--data-urlencode","query={query}"]);
  case J.path ["data","result"] doc of
    Ok (J.JArr xs) -> List.len xs
  | _ -> 0.

alloyComplaints st = pid = K.remoteQuery st ["systemctl","show","-p","MainPID","--value","alloy"];
  lines = String.lines (K.remoteQuery st ["sudo","journalctl","_PID={pid}","--no-pager","-o","cat"]);
  List.len (List.filter (fn l -> String.contains "level=error" l or String.contains "level=warn" l) lines).

connect st secrets writeToken =
  (promUrl, promUser) = datasource secrets "grafanacloud-prom";
  (lokiUrl, lokiUser) = datasource secrets "grafanacloud-logs";
  _ = print "metrics -> {trimSlash promUrl}/push (user {promUser})";
  _ = print "logs    -> {trimSlash lokiUrl}/loki/api/v1/push (user {lokiUser})";
  env = K.render [("GCLOUD_PROM_URL","{trimSlash promUrl}/push"),("GCLOUD_PROM_USER",promUser),
                  ("GCLOUD_LOKI_URL","{trimSlash lokiUrl}/loki/api/v1/push"),("GCLOUD_LOKI_USER",lokiUser),
                  ("GCLOUD_TOKEN",writeToken)];
  _ = K.remoteFile st "0600" "/etc/alloy/grafana-cloud.env" env;
  _ = K.remote st ["sudo","systemctl","restart","alloy"];
  _ = print "waiting 90s for the first scrape and push...";
  _ = B.command ["sleep","90"];
  _ = print "metric jobs for instance=pos1: {resultCount secrets "grafanacloud-prom/api/v1/query" "count by (job) (\{instance=\"pos1\"})"}";
  _ = print "log streams for instance=pos1: {resultCount secrets "grafanacloud-logs/loki/api/v1/query" "count_over_time(\{instance=\"pos1\"}[10m])"}";
  # only the Alloy started above: the one it replaced may complain as it stops
  print "alloy errors/warnings since restart: {alloyComplaints st}".

>! secrets = K.load K.secretsFile;
   st = K.state Unit;
   _ = dashboard secrets;
   case K.value "GRAFANA_WRITE_TOKEN" secrets of
     "" -> _ = print "No GRAFANA_WRITE_TOKEN in {K.secretsFile}: Alloy is not connected.\nCreate one at grafana.com > Administration > Cloud access policies (scopes metrics:write, logs:write),\nadd GRAFANA_WRITE_TOKEN=glc_... to {K.secretsFile}, and run this again."; Script.exit 2
   | token -> connect st secrets token.
