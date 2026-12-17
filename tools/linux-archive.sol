# Build a Linux toolchain archive in a container and qualify it
# (docs/2026-11-27-LINUX-RELEASE-ARCHIVE.md):
#   1. the image packaging/linux/Dockerfile: Debian bookworm (glibc 2.36),
#      GHC 9.8.2, libcurl from bookworm-backports, libgit2 1.9.1 from source;
#   2. in it: check out --rev, `make fpr`, then tools/archive-smoke.sol, which
#      stages with bundled libraries (tools/toolchain-elf.sol), packs with the
#      release tar flags and smoke-tests the extracted archive;
#   3. the archive alone in a fresh debian:bookworm-slim with only gcc: fpr and
#      sol run, a new project checks, tests and runs, and a Sol script runs.
#   ./fpr sol tools/linux-archive.sol --platform linux/amd64 --rev HEAD --out DIR [--cache DIR] [--version V]
# With --version (a version commit), step 2 also packages the release:
# tools/compiler-licenses.sol, tools/stage-toolchain.sol and
# tools/package-toolchain.sol write the archive, SHA256SUMS and release.json to
# OUT/release, and step 3 smoke-tests that archive.
# The build tree and cabal store persist under --cache (default
# ~/.cache/fprisc-linux/<arch>), which must be a directory the container
# runtime shares (colima shares $HOME). Uses whatever `docker` context is set.
profile sol, effects.
LinuxCache = use "linux-cache".
CLI = use "../sol/lib/cli".
Ops = use "../sol/lib/ops".

ArchiveConfig = Record {
  platform : String,
  rev : String,
  out : String,
  cache : String,
  packages : String,
  version : String,
  root : String,
  source : String
}.

ArchiveEnv = Coeffect ArchiveConfig.

buildSteps = String.join " && " [
  "git config --global --add safe.directory /src", "git config --global --add safe.directory /src/.git",
  "if [ -d /build/fprisc/.git ]; then cd /build/fprisc && git fetch -q /src '+refs/heads/*:refs/remotes/src/*' && git checkout -q -f \"$REV\"; else git clone -q /src /build/fprisc && cd /build/fprisc && git fetch -q /src '+refs/heads/*:refs/remotes/src/*' && git checkout -q -f \"$REV\"; fi",
  "([ -f /root/.cabal/packages/hackage.haskell.org/01-index.tar ] || cabal update >/dev/null)",
  "make fpr", "./fpr --version", "rm -rf /tmp/work",
  "./fpr sol tools/archive-smoke.sol --work /tmp/work", "cp /tmp/work/fprisc-*.tar.gz /out/"].

releaseSteps = String.join " && " [
  "cd /build/fprisc", "rm -rf /tmp/notices /tmp/stage /tmp/release",
  "./fpr sol tools/compiler-licenses.sol --plan dist-newstyle/cache/plan.json --output /tmp/notices",
  "./fpr sol tools/stage-toolchain.sol --output /tmp/stage",
  "./fpr sol tools/package-toolchain.sol --sdk /tmp/stage --version \"$VERSION\" --notices /tmp/notices --output /tmp/release",
  "rm -rf /out/release", "mkdir -p /out/release", "cp /tmp/release/* /out/release/", "ls -l /out/release"].

smokeSteps archive = String.join " && " [
  "apt-get update >/dev/null", "apt-get install -y --no-install-recommends gcc libc6-dev >/dev/null",
  "mkdir -p '/x/with space'", "tar -xzf {archive} -C '/x/with space'",
  "P=$(ls -d '/x/with space'/fprisc-*)",
  "export HOME= PATH=\"$P/bin:/usr/bin:/bin\" TMPDIR=/tmp SOL_STATE_DIR=/tmp/sol-state LANG=C.UTF-8",
  "fpr --version", "sol --version", "cd /tmp", "fpr new hello", "cd hello", "fpr check", "fpr test",
  "fpr run -- Ada",
  "printf 'Order = use \"std/order\".\\n> print (if Order.isLess (Order.int 2 3) then \"order: less\" else \"order: other\").\\n' > /tmp/o.sol",
  "sol /tmp/o.sol", "echo CLEAN-SMOKE-PASSED"].

buildImage : Unit -> Unit | coeffect ArchiveEnv | effect Ops.Process, Ops.Warning.
buildImage Unit =
  cfg = get ArchiveEnv;
  _ = Ops.runCommand ["mkdir","-p",cfg.out,"{cfg.cache}/build","{cfg.cache}/cabal",cfg.packages];
  _ = perform Ops.Warning.report "image for {cfg.platform}";
  Ops.runCommand ["docker","build","-q","--platform",cfg.platform,"-t","fprisc-linux-build","{cfg.root}/packaging/linux"].

buildArchive : Unit -> Unit | coeffect ArchiveEnv | effect Ops.Process, Ops.Warning.
buildArchive Unit =
  cfg = get ArchiveEnv;
  _ = perform Ops.Warning.report "building {cfg.rev}";
  steps = if cfg.version == "" then buildSteps else buildSteps + " && " + releaseSteps;
  [
    "docker","run","--rm","--platform",cfg.platform,
    "-e","REV={cfg.rev}","-e","VERSION={cfg.version}",
    "-v","{cfg.source}:/src:ro","-v","{cfg.out}:/out",
    "-v","{cfg.cache}/build:/build","-v","{cfg.cache}/cabal:/root/.cabal",
    "-v",LinuxCache.mount cfg.packages,"fprisc-linux-build"] + LinuxCache.locked steps |> Ops.runCommand.

smokeTestArchive : Unit -> Unit | coeffect ArchiveEnv | effect Ops.Process, Ops.Warning.
smokeTestArchive Unit =
  cfg = get ArchiveEnv;
  _ = perform Ops.Warning.report "clean smoke test";
  archive = if cfg.version == "" then "/out/fprisc-*.tar.gz" else "/out/release/fprisc-*.tar.gz";
  _ = Ops.runCommand ["docker","run","--rm","--platform",cfg.platform,"-v","{cfg.out}:/out:ro","debian:bookworm-slim","sh","-c",smokeSteps archive];
  perform Ops.Warning.report "passed ({cfg.out})".

resolveConfig : List String -> ArchiveConfig | effect Ops.Process, IO.
resolveConfig argv =
  parsed = unwrap (CLI.parse (List.map (fn n -> CLI.Option n "" CLI.One) ["platform","rev","out","cache","version"]) argv);
  platform = CLI.valueOr "linux/amd64" "platform" parsed;
  arch = List.last (String.split 47 platform);
  root = Ops.queryCommand ["git","rev-parse","--show-toplevel"];
  rev = Ops.queryCommand ["git","rev-parse","--short",CLI.valueOr "HEAD" "rev" parsed];
  out = CLI.valueOr "" "out" parsed;
  home = (case unwrap (Env.get "HOME") of EnvText h -> h | EnvMissing -> error "HOME is not set");
  packages = LinuxCache.packages home (CLI.valueOr "" "cache" parsed);
  cache = CLI.valueOr "{home}/.cache/fprisc-linux/{arch}" "cache" parsed;
  _ = (if out == "" then error "expected --out DIRECTORY [--platform linux/amd64|linux/arm64] [--rev REV] [--cache DIR]" else Unit);
  common = Ops.queryCommand ["git","-C",root,"rev-parse","--path-format=absolute","--git-common-dir"];
  source = String.slice common 0 (String.len common - 5);
  version = CLI.valueOr "" "version" parsed;
  { platform = platform, rev = rev, out = out, cache = cache, packages = packages, version = version, root = root, source = source }.

# Each stage is its own statement, so `sol --resume` skips the ones that
# finished. The configuration statement runs again on every resume.
cfg = >! handle Ops.Process.run spec -> Ops.liveProcess spec in { resolveConfig (args Unit) }.

# run `k` with its processes streamed live and its warnings printed
onLive : (Unit -> a | effect Ops.Process, Ops.Warning) -> a | effect IO .
onLive k = handle
    Ops.Process.run spec -> Ops.streamProcess spec
  | Ops.Warning.report msg -> print "linux-archive: {msg}"
  in { k Unit }.

>! stage "Build Image" { with cfg as ArchiveEnv in { onLive buildImage } }.

>! stage "Build Archive" { with cfg as ArchiveEnv in { onLive buildArchive } }.

>! stage "Clean Smoke Test" { with cfg as ArchiveEnv in { onLive smokeTestArchive } }.
