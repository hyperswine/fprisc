# Build and package the Linux fprmeta in a container, then smoke-test it
# (docs/2026-11-29-FPRMETA-0.3.0.md):
#   1. the image packaging/linux/Dockerfile (Debian bookworm, glibc 2.36), as
#      tools/linux-archive.sol uses for the toolchain;
#   2. in it: check out --rev, `make fprmeta`, then tools/package-fprmeta.sol,
#      which refuses a binary naming anything but glibc and libarchive.so.13
#      and writes fprmeta-V-linux-ARCH.tar.gz, release-linux-ARCH.json and
#      SHA256SUMS to OUT;
#   3. the archive alone in a fresh debian:bookworm-slim with only what a user
#      installs (libarchive13, curl, ca-certificates, openssh-client): every
#      library resolves, `fprmeta --version` reports the release, and
#      `fprmeta available` reads the public signed index.
#   ./fpr sol tools/linux-fprmeta.sol --platform linux/amd64 --rev HEAD --out DIR [--cache DIR]
# --out and --cache must be directories the container runtime shares (colima
# shares $HOME, not /tmp). --rev must be a clean commit (the packager records
# it). The build tree and
# cabal store are shared with linux-archive.sol under --cache (default
# ~/.cache/fprisc-linux/<arch>). Uses whatever `docker` context is set; pin
# one with DOCKER_CONTEXT.
B = use "../sol/lib/build".
LinuxCache = use "linux-cache".
CLI = use "../sol/lib/cli".
buildSteps = String.join " && " [
  "git config --global --add safe.directory /src", "git config --global --add safe.directory /src/.git",
  "git config --global --add safe.directory /build/fprisc",
  "if [ -d /build/fprisc/.git ]; then cd /build/fprisc && git fetch -q /src '+refs/heads/*:refs/remotes/src/*' && git checkout -q -f \"$REV\"; else git clone -q /src /build/fprisc && cd /build/fprisc && git fetch -q /src '+refs/heads/*:refs/remotes/src/*' && git checkout -q \"$REV\"; fi",
  "([ -f /root/.cabal/packages/hackage.haskell.org/01-index.tar ] || cabal update >/dev/null)",
  "make fprmeta", "./build/fprmeta/fprmeta --version", "rm -rf /tmp/fprmeta-release",
  "./fpr sol tools/package-fprmeta.sol --output /tmp/fprmeta-release",
  "rm -rf /out/fprmeta", "mkdir -p /out/fprmeta", "cp /tmp/fprmeta-release/*.tar.gz /tmp/fprmeta-release/*.json /tmp/fprmeta-release/SHA256SUMS /out/fprmeta/",
  "ls -l /out/fprmeta"].
smokeSteps = String.join " && " [
  "apt-get update >/dev/null",
  "apt-get install -y --no-install-recommends libarchive13 curl ca-certificates openssh-client >/dev/null",
  "mkdir -p '/x/with space'", "tar -xzf /out/fprmeta/fprmeta-*.tar.gz -C '/x/with space'",
  "P=$(ls -d '/x/with space'/fprmeta-*)",
  "if ldd \"$P/bin/fprmeta\" | grep 'not found'; then exit 1; fi",
  "export HOME=/tmp/home PATH=\"$P/bin:/usr/bin:/bin\" LANG=C.UTF-8", "mkdir -p $HOME",
  "fprmeta --version", "fprmeta available", "echo CLEAN-SMOKE-PASSED"].
>! parsed = unwrap (CLI.parse (List.map (fn n -> CLI.Option n "" CLI.One) ["platform","rev","out","cache"]) (args Unit));
  platform = CLI.valueOr "linux/amd64" "platform" parsed;
  arch = List.last (String.split 47 platform);
  root = B.query ["git","rev-parse","--show-toplevel"];
  rev = B.query ["git","rev-parse",CLI.valueOr "HEAD" "rev" parsed];
  given = CLI.valueOr "" "out" parsed;
  home = (case unwrap (Env.get "HOME") of EnvText h -> h | EnvMissing -> error "HOME is not set");
  packages = LinuxCache.packages home (CLI.valueOr "" "cache" parsed);
  cache = CLI.valueOr "{home}/.cache/fprisc-linux/{arch}" "cache" parsed;
  _ = (if given == "" then error "expected --out DIRECTORY [--platform linux/amd64|linux/arm64] [--rev REV] [--cache DIR]" else Unit);
  _ = B.command ["mkdir","-p",given];
  out = B.query ["realpath",given];
  common = B.query ["git","-C",root,"rev-parse","--path-format=absolute","--git-common-dir"];
  source = String.slice common 0 (String.len common - 5);
  _ = B.command ["mkdir","-p","{cache}/build","{cache}/cabal",packages];
  _ = print "linux-fprmeta: image for {platform}";
  _ = B.command ["docker","build","-q","--platform",platform,"-t","fprisc-linux-build","{root}/packaging/linux"];
  _ = print "linux-fprmeta: building and packaging {rev}";
  _ = B.command (["docker","run","--rm","--platform",platform,"-e","REV={rev}","-v","{source}:/src:ro","-v","{out}:/out",
                 "-v","{cache}/build:/build","-v","{cache}/cabal:/root/.cabal","-v",LinuxCache.mount packages,"fprisc-linux-build"] + LinuxCache.locked buildSteps);
  _ = print "linux-fprmeta: clean smoke test";
  _ = B.command ["docker","run","--rm","--platform",platform,"-v","{out}:/out:ro","debian:bookworm-slim","sh","-c",smokeSteps];
  print "linux-fprmeta: passed ({out}/fprmeta)".
