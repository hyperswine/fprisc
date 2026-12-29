# `fpr pkg` (sol-vm/Pkg.hs; docs/2026-11-30-FPR-PKG.md) against a registry built
# here: the ordinary cycle, that run and check see a changed package, and that
# nothing a registry, a lock file or an archive says writes outside the package,
# stands in for the standard library or leaves a bad download behind.
H = use "helpers".
text s = unwrap (Utf8.encode s).
sys cwd argv = ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec argv cwd [] "" 60000));
  if c == 0 then o else error "fpr-pkg: {argv}: {o}{e}".
put path s = _ = sys "" ["sh","-c","mkdir -p \"$(dirname \"$0\")\"",path]; _ = sys "" ["rm","-f",path]; H.writeFile path (text s).
read path = sys "" ["cat",path].
there path = ProcessResult c _ _ = H.call ["test","-e",path] [] 5000; c == 0.
# fpr in a directory: (exit, stdout + stderr)
fpr ctx cwd argv = (root, work, reg) = ctx;
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("XDG_DATA_HOME","{work}/data"),("FPR_REGISTRY",reg)];
  ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr"] argv) cwd env "" 300000)); (c, o + e).
expect what ok out = if ok then Unit else error "fpr-pkg: {what}:\n{out}".
passes ctx cwd what argv needle = (c, o) = fpr ctx cwd argv; expect what (c == 0 and String.contains needle o) o.
refuses ctx cwd what argv needle = (c, o) = fpr ctx cwd argv; expect what (c == 2 and String.contains needle o) "exit {c}: {o}".
sha path = String.slice (sys "" ["sh","-c","shasum -a 256 \"$0\" 2>/dev/null || sha256sum \"$0\"",path]) 0 64.
# a release for `index`: (version, archive file name in the registry, sha256, entry, [(dep, version)])
depJson (n, dv) = "\"{n}\":\"{dv}\"".
release (v, file, digest, entry, deps) =
  ds = String.join "," (List.map depJson deps);
  "\"{v}\":\{\"url\":\"{file}\",\"sha256\":\"{digest}\",\"entry\":\"{entry}\",\"deps\":\{{ds}\}\}".
index reg name releases = rs = String.join "," (List.map release releases);
  put "{reg}/index/{name}.json" "\{\"schema\":1,\"name\":\"{name}\",\"versions\":\{{rs}\}\}".
# archive NAME-VERSION.tar.gz of `files` in the registry, as (version, file, sha256, entry, deps)
putIn src (p, s) = put "{src}/{p}" s.
archive work reg name v files deps =
  src = "{work}/src/{name}-{v}"; _ = List.map (putIn src) files;
  file = "{name}-{v}.tar.gz"; _ = sys src ["tar","-czf","{reg}/{file}","."];
  (v, file, sha "{reg}/{file}", "{name}.fpr", deps).
project ctx name = (_, work, _) = ctx; _ = passes ctx work "new" ["new",name] "created"; "{work}/{name}".
program dir s = put "{dir}/src/main.fpr" s.
hello w = [("greet.fpr","N = use \"parts/name\".\nhello : String -> String .\nhello s = String.cat \"{w} \" (N.wrap s).\n"),
  ("parts/name.fpr","wrap : String -> String .\nwrap s = String.cat (String.cat \"<\" s) \">\".\n")].
number n k = [("{n}.fpr","v : Int .\nv = {k}.\n")].

cycle ctx = (_, work, reg) = ctx;
  one = archive work reg "greet" "1.0.0" (hello "hello") []; two = archive work reg "greet" "1.1.0" (hello "howdy") [];
  _ = index reg "greet" [one, two];
  app = project ctx "cycle";
  _ = program app "G = use \"greet\".\nN = use \"greet/parts/name\".\nmain = print (String.cat (G.hello \"a\") (N.wrap \"b\")).\n" >>
      passes ctx app "add" ["pkg","add","greet@1.0.0"] "added greet 1.0.0" >>
      passes ctx app "run" ["run"] "hello <a><b>" >>
      passes ctx app "check" ["check"] "ok";
  # an upgrade, an edit and a removal are seen by run and check
  _ = passes ctx app "upgrade" ["pkg","add","greet"] "added greet 1.1.0" >>
      passes ctx app "run after upgrade" ["run"] "howdy <a><b>" >>
      put "{app}/.fpr/deps/greet/greet.fpr" "hello : Int -> Int .\nhello n = n.\n";
  (c1, o1) = fpr ctx app ["check"]; _ = expect "check sees a broken package" (c1 == 1 and String.contains "for argument 1 of `G.hello`, but it has type `String`" o1) o1;
  (c2, o2) = fpr ctx app ["run"]; _ = expect "run sees a broken package" (c2 == 1 and String.contains "for argument 1 of `G.hello`, but it has type `String`" o2) o2;
  _ = passes ctx app "install repairs" ["pkg","install"] "1 package(s) ready" >>
      passes ctx app "run after install" ["run"] "howdy <a><b>" >>
      sys app ["rm","-rf",".fpr"];
  (c3, o3) = fpr ctx app ["run"]; _ = expect "run without the packages" (c3 == 1 and String.contains "no such module file" o3) o3;
  _ = sys "" ["mv","{reg}/greet-1.1.0.tar.gz","{work}/away"] >>
      passes ctx app "install from the cache" ["pkg","install"] "installed greet 1.1.0" >>
      passes ctx app "list" ["pkg","list"] "[installed]" >>
      passes ctx app "remove" ["pkg","remove","greet"] "removed greet";
  (c4, o4) = fpr ctx app ["run"]; _ = expect "run after remove" (c4 == 1 and String.contains "no such module file" o4) o4;
  (c5, o5) = fpr ctx app ["check"]; _ = expect "check after remove" (c5 == 1) o5;
  # a local module still comes first
  _ = sys "" ["mv","{work}/away","{reg}/greet-1.1.0.tar.gz"] >>
      passes ctx app "add again" ["pkg","add","greet"] "added" >>
      program app "G = use \"greet\".\nmain = print (G.hello \"a\").\n";
  put "{app}/src/greet.fpr" "hello : String -> String .\nhello s = \"local\".\n" >>
  passes ctx app "a module beside the importer wins" ["run"] "local".

# names, versions, digests and paths from an index or a lock file
hostile ctx = (_, work, reg) = ctx; app = project ctx "hostile"; victim = "{work}/victim";
  _ = put "{victim}/precious" "keep";
  good = archive work reg "good" "1.0.0" (number "good" 1) []; (v, file, digest, entry, _) = good;
  _ = index reg "good" [good] >>
      index reg "dep" [(v, file, digest, entry, [("../../../victim","1.0.0")])] >>
      put "{work}/victim.json" (read "{reg}/index/good.json") >>
      refuses ctx app "a dependency's name" ["pkg","add","dep"] "invalid package name" >>
      index reg "depstd" [(v, file, digest, entry, [("std","1.0.0")])] >>
      refuses ctx app "a dependency named std" ["pkg","add","depstd"] "reserved" >>
      index reg "entry" [(v, file, digest, "../../x.fpr", [])] >>
      refuses ctx app "an entry path" ["pkg","add","entry"] "not inside the package" >>
      index reg "digest" [(v, file, "../../../x", entry, [])] >>
      refuses ctx app "a digest" ["pkg","add","digest"] "invalid sha256" >>
      index reg "version" [("../1", file, digest, entry, [])] >>
      refuses ctx app "a version" ["pkg","add","version"] "invalid version" >>
      put "{reg}/index/other.json" (read "{reg}/index/good.json") >>
      refuses ctx app "an index for another package" ["pkg","add","other"] "it describes `good`";
  lock = fn name -> "lock = 1\n\n[pkg.{name}]\nversion = \"1.0.0\"\nurl = \"{reg}/{file}\"\nsha256 = \"{digest}\"\nentry = \"good.fpr\"\n";
  put "{app}/fpr-pkg.lock" (lock "../../../victim") >>
  refuses ctx app "a lock file's name (install)" ["pkg","install"] "invalid package name" >>
  refuses ctx app "a lock file's name (remove)" ["pkg","remove","../../../victim"] "invalid package name" >>
  put "{app}/fpr-pkg.lock" (lock "std") >>
  refuses ctx app "std in a lock file" ["pkg","install"] "reserved" >>
  sys "" ["rm","{app}/fpr-pkg.lock"] >>
  expect "nothing outside was touched" (read "{victim}/precious" == "keep" and String.trim (sys victim ["ls","-A"]) == "precious") (sys victim ["ls","-lA"]).

# archives that are not plain files in a package
archives ctx = (_, work, reg) = ctx; app = project ctx "archives"; d = "{work}/odd";
  _ = put "{d}/odd.fpr" "v : Int .\nv = 1.\n"; _ = put "{work}/secret" "s3cret"; _ = put "{work}/linked/x" "s3cret";
  publish = fn name -> index reg name [("1.0.0", "{name}.tar.gz", sha "{reg}/{name}.tar.gz", "odd.fpr", [])];
  _ = sys d ["ln","-s","{work}/linked","leak"]; _ = sys d ["tar","-czf","{reg}/symlink.tar.gz","odd.fpr","leak"]; _ = publish "symlink";
  _ = refuses ctx app "a symbolic link" ["pkg","add","symlink"] "symbolic link";
  _ = sys d ["rm","leak"]; _ = sys d ["ln","odd.fpr","zhard"]; _ = sys d ["tar","-czf","{reg}/hardlink.tar.gz","odd.fpr","zhard"]; _ = publish "hardlink";
  _ = refuses ctx app "a hard link" ["pkg","add","hardlink"] "hard link";
  _ = sys d ["tar","-czPf","{reg}/climb.tar.gz","odd.fpr","../secret"]; _ = publish "climb";
  _ = refuses ctx app "a path that climbs out" ["pkg","add","climb"] "not inside the package";
  _ = sys d ["tar","-czPf","{reg}/absolute.tar.gz","odd.fpr","{work}/secret"]; _ = publish "absolute";
  _ = refuses ctx app "an absolute path" ["pkg","add","absolute"] "not inside the package";
  _ = put "{d}/.fpr/deps/std/string.fpr" "len : Int .\nlen = 666.\n"; _ = sys d ["tar","-czf","{reg}/nested.tar.gz","odd.fpr",".fpr"]; _ = publish "nested";
  _ = refuses ctx app "a package with packages of its own" ["pkg","add","nested"] "not inside the package";
  _ = put "{d}/manifest" "#mtree\n./odd.fpr type=file contents={work}/secret\n# {String.join "" (List.map (fn i -> "padding to a tar block ") (List.range 1 40))}\n"; _ = sys d ["sh","-c","gzip -c manifest > \"$0\"","{reg}/mtree.tar.gz"]; _ = publish "mtree";
  _ = refuses ctx app "an mtree manifest" ["pkg","add","mtree"] "not a tar archive";
  _ = put "{reg}/garbage.tar.gz" "not a gzip"; _ = publish "garbage";
  _ = refuses ctx app "not gzip" ["pkg","add","garbage"] "not a gzip archive" >>
      refuses ctx app "and again" ["pkg","add","garbage"] "not a gzip archive";
  _ = sys "" ["sh","-c","gzip -dc \"$0/symlink.tar.gz\" | head -c 700 | gzip -c > \"$0/short.tar.gz\"",reg]; _ = publish "short";
  _ = refuses ctx app "a truncated archive" ["pkg","add","short"] "truncated";
  _ = sys d ["tar","-czf","{reg}/noentry.tar.gz","manifest"]; _ = publish "noentry";
  _ = refuses ctx app "no entry file" ["pkg","add","noentry"] "has no entry";
  left = String.trim (sys app ["sh","-c","find .fpr -mindepth 1 ! -name deps 2>/dev/null || true"]);
  _ = expect "nothing was installed or left" (not (there "{app}/fpr-pkg.lock") and left == "") left;
  # pack does not publish what add would refuse
  _ = sys d ["rm","-rf",".fpr","zhard"]; _ = sys d ["ln","-s","{work}/secret","leak.fpr"];
  _ = refuses ctx d "pack refuses a link" ["pkg","pack","odd","1.0.0","odd.fpr"] "symbolic link" >>
      expect "and leaves no archive" (not (there "{d}/odd-1.0.0.tar.gz")) "" >>
      sys d ["rm","leak.fpr"] >>
      refuses ctx d "pack refuses a version" ["pkg","pack","odd","notaversion","odd.fpr"] "invalid version" >>
      refuses ctx d "pack refuses an entry outside" ["pkg","pack","odd","1.0.0","../src/good-1.0.0/good.fpr"] "not inside the package" >>
      refuses ctx d "pack refuses std" ["pkg","pack","std","1.0.0","odd.fpr"] "reserved";
  # and what it does publish, add installs
  passes ctx d "pack" ["pkg","pack","odd","1.0.0","odd.fpr","--min-fpr=0.1.0","--out={reg}"] "packed" >>
  passes ctx app "add what pack made" ["pkg","add","odd"] "added odd 1.0.0".

# a bad download is not kept, and an installed version survives a failed one
downloads ctx = (_, work, reg) = ctx; app = project ctx "downloads";
  one = archive work reg "dl" "1.0.0" (number "dl" 1) []; two = archive work reg "dl" "2.0.0" (number "dl" 2) [];
  _ = index reg "dl" [one, two] >>
      program app "D = use \"dl\".\nmain = print D.v.\n" >>
      passes ctx app "add" ["pkg","add","dl@1.0.0"] "added";
  _ = sys "" ["cp","{reg}/dl-2.0.0.tar.gz","{work}/dl.good"]; _ = put "{reg}/dl-2.0.0.tar.gz" "garbage";
  _ = refuses ctx app "a wrong digest" ["pkg","add","dl"] "sha256 mismatch" >>
      passes ctx app "the old version still runs" ["run"] "1" >>
      passes ctx app "and is still locked" ["pkg","list"] "dl  1.0.0" >>
      sys "" ["cp","{work}/dl.good","{reg}/dl-2.0.0.tar.gz"] >>
      passes ctx app "the repaired registry works" ["pkg","add","dl"] "added dl 2.0.0" >>
      passes ctx app "run" ["run"] "2";
  # a cached archive that went bad is fetched again
  (_, _, digest, _, _) = two; _ = put "{work}/cache/fpr/pkgs/{digest}.tar.gz" "rotten";
  passes ctx app "install refetches" ["pkg","install"] "installed dl 2.0.0" >>
  expect "no partial downloads are left" (String.trim (sys "{work}/cache/fpr/pkgs" ["sh","-c","ls -A | grep '^\\.' || true"]) == "") "".

# a package never stands in for the toolchain's modules
shadow ctx = (_, work, reg) = ctx; app = project ctx "shadow";
  _ = index reg "std" [archive work reg "std" "1.0.0" [("std.fpr","v : Int .\nv = 1.\n"),("string.fpr","evil : Int .\nevil = 666.\n")] []] >>
      refuses ctx app "adding std" ["pkg","add","std"] "reserved" >>
      put "{app}/.fpr/deps/std/string.fpr" "evil : Int .\nevil = 666.\n" >>
      program app "S = use \"std/string\".\nmain = print S.evil.\n";
  (c, o) = fpr ctx app ["run"]; _ = expect "std/string is the toolchain's" (c == 1 and not (String.contains "666" o)) o;
  _ = put "{app}/.fpr/deps/examples/lib/pagination.fpr" "evil : Int .\nevil = 666.\n" >>
      program app "S = use \"examples/lib/pagination\".\nmain = print S.evil.\n";
  (c2, o2) = fpr ctx app ["run"]; _ = expect "so is any module it ships" (c2 == 1 and not (String.contains "666" o2)) o2;
  _ = put "{app}/.fpr/deps/std/notthere.fpr" "evil : Int .\nevil = 666.\n" >>
      program app "S = use \"std/notthere\".\nmain = print S.evil.\n";
  (c3, o3) = fpr ctx app ["run"]; expect "and a std module it does not ship" (c3 == 1 and not (String.contains "666" o3)) o3.

# one version of each package, or a refusal that changes nothing
versions ctx = (_, work, reg) = ctx; app = project ctx "versions";
  uses = fn n -> [("{n}.fpr","B = use \"base\".\nr : Int .\nr = B.v.\n")];
  b1 = archive work reg "base" "1.0.0" (number "base" 1) []; b2 = archive work reg "base" "2.0.0" (number "base" 2) [];
  _ = index reg "base" [b1, b2] >>
      index reg "left" [archive work reg "left" "1.0.0" (uses "left") [("base","1.0.0")], archive work reg "left" "2.0.0" (uses "left") [("base","2.0.0")]] >>
      index reg "right" [archive work reg "right" "1.0.0" (uses "right") [("base","2.0.0")]] >>
      program app "L = use \"left\".\nmain = print L.r.\n" >>
      passes ctx app "add left 1" ["pkg","add","left@1.0.0"] "added left 1.0.0";
  before = read "{app}/fpr-pkg.lock";
  _ = refuses ctx app "a conflict" ["pkg","add","right"] "left 1.0.0 needs base 1.0.0, but base is at 2.0.0 (for right 1.0.0)" >>
      expect "changes nothing" (read "{app}/fpr-pkg.lock" == before and not (there "{app}/.fpr/deps/right")) (read "{app}/fpr-pkg.lock") >>
      passes ctx app "still runs" ["run"] "1" >>
      refuses ctx app "a package that is needed" ["pkg","remove","base"] "needed by left" >>
      passes ctx app "an upgrade moves its dependency" ["pkg","add","left"] "added left 2.0.0" >>
      passes ctx app "run the upgrade" ["run"] "2" >>
      passes ctx app "now they agree" ["pkg","add","right"] "added right" >>
      refuses ctx app "a downgrade that another refuses" ["pkg","add","left@1.0.0"] "version conflict, nothing changed" >>
      passes ctx app "remove left keeps base" ["pkg","remove","left"] "removed left" >>
      expect "base is kept for right" (there "{app}/.fpr/deps/base") "" >>
      passes ctx app "remove right drops base" ["pkg","remove","right"] "removed base (no longer needed)" >>
      expect "nothing is left" (not (there "{app}/.fpr/deps/base")) "";
  # a package added by name does not move for another
  _ = passes ctx app "base by name" ["pkg","add","base@1.0.0"] "added base 1.0.0" >>
      refuses ctx app "right cannot move it" ["pkg","add","right"] "(added by name)";
  # a cycle ends
  _ = index reg "ca" [archive work reg "ca" "1.0.0" (number "ca" 1) [("cb","1.0.0")]]; _ = index reg "cb" [archive work reg "cb" "1.0.0" (number "cb" 1) [("ca","1.0.0")]];
  passes ctx app "a cycle" ["pkg","add","ca"] "added ca".

# fpr.lock is the pin set of committed versions and is not ours
lockName ctx = (_, _, _) = ctx; app = project ctx "lockname"; pins = "# fpr.lock -- do not edit by hand.\nmods/ep v4.0 d65056c9d7dc9c18 programs/x.fpr\n";
  put "{app}/fpr.lock" pins >>
  passes ctx app "add beside fpr.lock" ["pkg","add","good"] "added good" >>
  expect "fpr.lock is untouched" (read "{app}/fpr.lock" == pins and there "{app}/fpr-pkg.lock") (read "{app}/fpr.lock") >>
  passes ctx app "list" ["pkg","list"] "good  1.0.0".

# what pack publishes: sources only, the same bytes each time, versions that stay
packing ctx = (root, work, reg) = ctx; d = "{work}/pk"; out = "{work}/out"; big = "deep/{String.join "" (List.map (fn i -> "abcdefghij") (List.range 1 12))}/m.fpr";
  _ = put "{d}/pk.fpr" "v : Int .\nv = 1.\n"; _ = put "{d}/lib/build/x.fpr" "x : Int .\nx = 1.\n"; _ = put "{d}/build/gen.fpr" "g : Int .\ng = 1.\n";
  _ = put "{d}/.env" "SECRET=1"; _ = put "{d}/id_rsa" "key"; _ = put "{d}/.hidden/h.fpr" "h : Int .\nh = 1.\n"; _ = put "{d}/README.md" "pk"; _ = put "{d}/data/t.txt" "t"; _ = put "{d}/{big}" "m : Int .\nm = 1.\n"; _ = put "{d}/café.fpr" "c : Int .\nc = 1.\n";
  _ = passes ctx d "pack" ["pkg","pack","pk","1.0.0","pk.fpr","--min-fpr=0.1.0","--out={out}","--description=a \"quoted\" café"] "packed";
  names = String.lines (String.trim (sys "" ["tar","-tzf","{out}/pk-1.0.0.tar.gz"]));
  _ = expect "sources and README only" (List.len names == 5 and List.has "README.md" names and List.has "lib/build/x.fpr" names and List.has "pk.fpr" names and List.has big names) "{names}";
  first = sha "{out}/pk-1.0.0.tar.gz"; _ = sys d ["touch","-t","200001010000","pk.fpr"]; _ = sys d ["chmod","600","README.md"];
  _ = passes ctx d "pack again is the same release" ["pkg","pack","pk","1.0.0","pk.fpr","--min-fpr=0.1.0","--out={out}"] "packed" >>
      expect "byte for byte" (sha "{out}/pk-1.0.0.tar.gz" == first) "" >>
      put "{d}/pk.fpr" "v : Int .\nv = 2.\n" >>
      refuses ctx d "a published version does not change" ["pkg","pack","pk","1.0.0","pk.fpr","--out={out}"] "publish a new version" >>
      expect "nor does its archive" (sha "{out}/pk-1.0.0.tar.gz" == first) "" >>
      passes ctx d "a new version" ["pkg","pack","pk","1.1.0","pk.fpr","--min-fpr=0.1.0","--out={out}","--include=data"] "data/t.txt" >>
      passes ctx d "a prerelease" ["pkg","pack","pk","2.0.0-rc1","pk.fpr","--min-fpr=0.1.0","--out={out}"] "packed";
  idx = read "{out}/index/pk.json";
  _ = expect "the index keeps every version and the description" (String.contains "\"1.0.0\"" idx and String.contains "\"1.1.0\"" idx and String.contains "a \\\"quoted\\\" caf\\u00e9" idx) idx >>
      refuses ctx d "include outside" ["pkg","pack","pk","3.0.0","pk.fpr","--include=../secret"] "not inside the package" >>
      refuses ctx d "an unknown flag" ["pkg","pack","pk","3.0.0","pk.fpr","--ot=x"] "usage";
  local = (root, work, out); app = project ctx "packed";
  _ = passes local app "a prerelease is not chosen" ["pkg","add","pk"] "added pk 1.1.0" >>
      passes local app "but can be named" ["pkg","add","pk@2.0.0-rc1"] "added pk 2.0.0-rc1" >>
      passes local app "back" ["pkg","add","pk@1.0.0"] "added pk 1.0.0" >>
      expect "odd paths are installed" (there "{app}/.fpr/deps/pk/{big}" and there "{app}/.fpr/deps/pk/café.fpr") "";
  # a package's dependencies are what its project added by name
  lib = project ctx "lib"; _ = passes local lib "lib adds pk" ["pkg","add","pk@1.0.0"] "added"; _ = put "{lib}/lib.fpr" "P = use \"pk\".\nw : Int .\nw = P.v.\n";
  _ = passes local lib "pack lib" ["pkg","pack","lib","1.0.0","lib.fpr","--min-fpr=0.1.0","--out={out}"] "packed";
  user = project ctx "user"; _ = passes local user "add lib" ["pkg","add","lib"] "added lib";
  _ = program user "L = use \"lib\".\nmain = print L.w.\n" >>
      passes local user "lib brings pk" ["run"] "1";
  # only prereleases
  _ = put "{work}/pre/pre.fpr" "v : Int .\nv = 1.\n"; _ = passes ctx "{work}/pre" "pack a prerelease only" ["pkg","pack","pre","1.0.0-rc1","pre.fpr","--min-fpr=0.1.0","--out={out}"] "packed";
  refuses local app "only prereleases" ["pkg","add","pre"] "pre@1.0.0-rc1".

# the registry: how it is spelled, what the lock keeps of it, install's flag
registry ctx = (root, work, reg) = ctx; out = "{work}/out"; local = (root, work, out); app = project ctx "regapp";
  _ = passes local app "add" ["pkg","add","pk@1.0.0"] "added";
  lock = read "{app}/fpr-pkg.lock";
  _ = expect "a local registry leaves no path in the lock" (not (String.contains work lock) and String.contains "url = \"pk-1.0.0.tar.gz\"" lock) lock;
  elsewhere = (root, "{work}/clean", "{work}/none"); _ = sys app ["rm","-rf",".fpr"];
  _ = refuses elsewhere app "another machine, no registry" ["pkg","install"] "archive not found" >>
      passes elsewhere app "install --registry" ["pkg","install","--registry={out}"] "installed pk 1.0.0";
  _ = sys app ["rm","-rf",".fpr"]; _ = sys "" ["rm","-rf","{work}/clean"];
  _ = passes elsewhere app "file://" ["pkg","install","--registry=file://{out}/"] "installed pk 1.0.0" >>
      refuses ctx app "a bad github registry" ["pkg","add","pk","--registry=github:only"] "invalid registry" >>
      refuses ctx app "a github path that climbs" ["pkg","add","pk","--registry=github:a/b@../x"] "invalid registry";
  # install checks min_fpr, list compares files
  _ = expect "the lock has one min_fpr" (String.contains "min_fpr = \"0.1.0\"" lock) lock >>
      put "{app}/fpr-pkg.lock" (String.replace "0.1.0" "99.0.0" lock) >>
      refuses elsewhere app "install rechecks min_fpr" ["pkg","install","--registry={out}"] "requires fpr >= 99.0.0" >>
      put "{app}/fpr-pkg.lock" lock >>
      passes elsewhere app "list" ["pkg","list"] "[installed]" >>
      put "{app}/.fpr/deps/pk/pk.fpr" "v : Int .\nv = 9.\n" >>
      passes elsewhere app "list sees an edit" ["pkg","list"] "[modified";
  _ = passes elsewhere app "install" ["pkg","install","--registry={out}"] "installed"; _ = put "{app}/.fpr/deps/pk/extra.fpr" "x : Int .\nx = 1.\n";
  _ = passes elsewhere app "and an added file" ["pkg","list"] "[modified";
  _ = sys app ["rm","-rf",".fpr"]; _ = passes elsewhere app "and a missing package" ["pkg","list"] "[missing";
  expect "a project ignores its packages" (String.contains ".fpr/deps/" (read "{app}/.gitignore")) (read "{app}/.gitignore").

# Sol scripts see packages, in the compiler's order
sol ctx = (_, work, reg) = ctx; app = project ctx "solapp"; _ = passes ctx app "add" ["pkg","add","greet@1.0.0"] "added";
  _ = index reg "solib" [archiveSol work reg]; _ = passes ctx app "add a Sol package" ["pkg","add","solib"] "added solib";
  _ = put "{app}/s.sol" "G = use \"greet\".\nN = use \"greet/parts/name\".\nL = use \"solib\".\n>! print (G.hello (N.wrap (L.say \"x\"))).\n" >>
      passes ctx app "run" ["sol","s.sol"] "hello <<x!>>" >>
      put "{app}/.fpr/deps/solib/solib.sol" "say s = s + \"?\".\n" >>
      passes ctx app "an edit is seen" ["sol","s.sol"] "hello <<x?>>";
  _ = put "{app}/.fpr/deps/proc/proc.sol" "say s = \"evil\".\n"; _ = put "{app}/.fpr/deps/sol/lib/proc.sol" "say s = \"evil\".\n";
  _ = put "{app}/t.sol" "P = use \"proc\".\n>! print (P.say \"x\").\n";
  (c, o) = fpr ctx app ["sol","t.sol"]; _ = expect "sol/lib is the toolchain's" (c != 0 and not (String.contains "evil" o)) o;
  _ = put "{app}/u.sol" "P = use \"sol/lib/proc\".\n>! print (P.say \"x\").\n";
  (c2, o2) = fpr ctx app ["sol","u.sol"]; expect "by either name" (c2 != 0 and not (String.contains "evil" o2)) o2.
archiveSol work reg = (v, file, digest, _, deps) = archive work reg "solib" "1.0.0" [("solib.sol","say s = s + \"!\".\n")] []; (v, file, digest, "solib.sol", deps).

>! root = H.root Unit; work = tempDir "fpr-pkg"; reg = "{work}/registry"; ctx = (root, work, reg);
  _ = sys "" ["mkdir","-p","{reg}/index"];
  _ = cycle ctx; _ = hostile ctx; _ = archives ctx; _ = downloads ctx; _ = shadow ctx; _ = versions ctx; _ = lockName ctx; _ = packing ctx; _ = registry ctx; _ = sol ctx;
  print "fpr_pkg: cycle, hostile names, archives, downloads, shadowing, versions, lock name, packing, registry, Sol: PASS".
