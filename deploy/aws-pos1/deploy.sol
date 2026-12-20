# deploy/aws-pos1/deploy.sol -- build POS v1 for Graviton and put it, Caddy and
# Alloy on the instance.  Run from the fprisc checkout:
#
#   ./fpr sol deploy/aws-pos1/deploy.sol            build, back up the log, install, restart, check
#   SKIP_BUILD=1 ./fpr sol deploy/aws-pos1/deploy.sol
#
# Reads deploy/aws-pos1/state.env (provision.sol writes it).  EXTRA_HOSTS there
# (or in the environment) names a domain pointed at the Elastic IP; it goes
# first, so the public probe uses it.  Idempotent: every step installs over
# what is there.  The instance runs no script of ours: each step is one
# structured command over one kept ssh connection.  ssh joins a command's argv
# with spaces, so a value with spaces goes in a file sent over stdin instead.
K = use "kit".
B = use "../../sol/lib/build".

caddyVersion u = B.setting "CADDY_VERSION" "2.11.7".
stage = "/tmp/pos1-deploy".
serverFiles = ["pos1.service","caddy.service","Caddyfile","config.alloy","alloy-override.conf","grafana.repo"].

hostsOf st = extra = B.setting "EXTRA_HOSTS" (K.value "EXTRA_HOSTS" st);
  base = K.need "POS1_HOSTS" st "state.env";
  if extra == "" then base else "{extra}, {base}".
firstHost hosts = String.trim (case String.split 44 hosts of h :: _ -> h | [] -> hosts).

ensureUser st user home = if K.remoteOk st ["id",user] then Unit else
  K.remote st ["sudo","useradd","--system","--home-dir",home,"--shell","/sbin/nologin",user].

# ---- caddy: the release binary, checked here against its published SHA-512
caddyCurrent st v = String.startsWith "v{v} " (if K.remoteOk st ["test","-x","/usr/local/bin/caddy"] then K.remoteQuery st ["/usr/local/bin/caddy","version"] else "").
sumFor file sums = case List.filter (fn l -> String.endsWith " {file}" l) (String.lines sums) of
    l :: _ -> (case String.words l of h :: _ -> h | [] -> "")
  | [] -> error "{file} is not in the published checksums".
caddyBinary v =
  out = "{K.dir}/out/caddy-{v}";
  file = "caddy_{v}_linux_arm64.tar.gz";
  base = "https://github.com/caddyserver/caddy/releases/download/v{v}";
  _ = B.command ["mkdir","-p",out];
  _ = B.command ["curl","-fsSL","-o","{out}/{file}","{base}/{file}"];
  _ = B.command ["curl","-fsSL","-o","{out}/sums","{base}/caddy_{v}_checksums.txt"];
  want = sumFor file (readPath "{out}/sums");
  got = case String.words (B.query ["shasum","-a","512","{out}/{file}"]) of h :: _ -> h | [] -> "";
  _ = (if got == want then Unit else error "caddy {v}: SHA-512 mismatch");
  _ = B.command ["tar","-xzf","{out}/{file}","-C",out,"caddy"];
  "{out}/caddy".
caddy st v = if caddyCurrent st v then print "caddy v{v}: already installed" else installCaddy st v.
installCaddy st v =
  bin = caddyBinary v;
  _ = K.copyUp st [bin] "{stage}/";
  K.remote st ["sudo","install","-m","0755","{stage}/caddy","/usr/local/bin/caddy"].

alloy st = if K.remoteOk st ["rpm","-q","alloy"] then Unit else installAlloy st.
installAlloy st =
  _ = K.remote st ["sudo","install","-m","0644","{stage}/grafana.repo","/etc/yum.repos.d/grafana.repo"];
  K.remote st ["sudo","dnf","-y","-q","install","alloy"].

# the shop log, kept on the instance before each restart
backup st = if K.remoteOk st ["sudo","test","-f","/var/lib/pos1/pos1.log"] then copyLog st else Unit.
copyLog st =
  stamp = B.query ["date","+%Y%m%d-%H%M%S"];
  _ = K.remote st ["sudo","cp","-p","/var/lib/pos1/pos1.log","/var/lib/pos1/pos1.log.bak-{stamp}"];
  print "shop log backed up as pos1.log.bak-{stamp}".

install st hosts =
  i = fn argv -> K.remote st (["sudo"] + argv);
  _ = ensureUser st "pos1" "/var/lib/pos1";
  _ = ensureUser st "caddy" "/var/lib/caddy";
  # pos1: the new binary is renamed over the old, never written in place
  _ = i ["install","-d","-m","0755","/opt/pos1"];
  _ = i ["install","-m","0755","{stage}/pos1","/opt/pos1/pos1.new"];
  _ = i ["mv","-f","/opt/pos1/pos1.new","/opt/pos1/pos1"];
  _ = i ["install","-m","0644","{stage}/pos1.service","/etc/systemd/system/pos1.service"];
  # caddy
  _ = caddy st (caddyVersion Unit);
  _ = i ["install","-d","-o","caddy","-g","caddy","-m","0750","/var/lib/caddy"];
  _ = i ["install","-d","-m","0755","/etc/caddy"];
  _ = i ["install","-m","0644","{stage}/Caddyfile","/etc/caddy/Caddyfile"];
  _ = K.remoteFile st "0644" "/etc/caddy/caddy.env" "POS1_HOSTS={hosts}\n";
  _ = i ["install","-m","0644","{stage}/caddy.service","/etc/systemd/system/caddy.service"];
  # the host list has spaces, and ssh joins argv with spaces: Caddy reads it from the env file
  _ = i ["/usr/local/bin/caddy","validate","--envfile","/etc/caddy/caddy.env","--config","/etc/caddy/Caddyfile","--adapter","caddyfile"];
  # alloy
  _ = alloy st;
  _ = i ["usermod","-aG","pos1,systemd-journal","alloy"];
  _ = i ["install","-m","0644","{stage}/config.alloy","/etc/alloy/config.alloy"];
  _ = i ["install","-d","/etc/systemd/system/alloy.service.d"];
  _ = i ["install","-m","0644","{stage}/alloy-override.conf","/etc/systemd/system/alloy.service.d/override.conf"];
  _ = K.remoteFile st "0644" "/etc/alloy/pos1.env" "POS1_PUBLIC_URL=https://{firstHost hosts}/\n";
  # credentials are grafana-cloud.sol's: an empty file until it has run
  _ = (if K.remoteOk st ["sudo","test","-f","/etc/alloy/grafana-cloud.env"] then Unit else K.remoteFile st "0600" "/etc/alloy/grafana-cloud.env" "");
  _ = K.remoteQuery st ["sudo","/usr/bin/alloy","fmt","/etc/alloy/config.alloy"];   # a syntax check; its echo is not wanted
  # start
  _ = i ["systemctl","daemon-reload"];
  _ = i ["systemctl","enable","-q","pos1","caddy","alloy"];
  _ = backup st;
  _ = i ["systemctl","restart","pos1"];
  _ = i ["systemctl","restart","caddy"];
  i ["systemctl","restart","alloy"].

check st url =
  _ = B.command ["sleep","3"];
  active = fn u -> "{u} {K.remoteQuery st ["systemctl","is-active",u]}";
  _ = print (String.join ", " (List.map active ["pos1","caddy","alloy"]));
  _ = print "pos1 loopback: HTTP {K.remoteQuery st ["curl","-fsS","-o","/dev/null","-w","%\{http_code}","http://127.0.0.1:6710/"]}";
  print "public: HTTP {B.query ["curl","-fsS","-o","/dev/null","-w","%\{http_code}","--max-time","20",url]} {url}".

>! st = K.state Unit;
   _ = (if B.setting "SKIP_BUILD" "" == "" then B.command ["./fpr","sol","{K.dir}/build.sol"] else Unit);
   hosts = hostsOf st;
   _ = K.remote st ["rm","-rf",stage];
   _ = K.remote st ["mkdir","-p",stage];
   _ = K.copyUp st (["{K.dir}/out/pos1"] + List.map (fn f -> "{K.dir}/server/{f}") serverFiles) "{stage}/";
   _ = install st hosts;
   check st "https://{firstHost hosts}/".
