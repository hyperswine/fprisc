# Package the already-qualified native manager from a clean checkout.
#   macOS: fprmeta-V-macos-arm64.tar.gz + release.json + SHA256SUMS; the
#          binary may load only /usr/lib and /System libraries (otool) and
#          must pass codesign --verify.
#   Linux: fprmeta-V-linux-ARCH.tar.gz + release-linux-ARCH.json + SHA256SUMS
#          (ARCH x86_64 or arm64, from uname). The binary may name only glibc
#          and libarchive.so.13 directly (readelf NEEDED); everything ldd then
#          loads must come from /lib, /lib64 (the x86-64 loader) or /usr/lib. The manifest
#          adds minimumGlibc (this build system's glibc) and systemPackages
#          (the Debian packages owning that closure). Built in the bookworm
#          container by tools/linux-fprmeta.sol (docs/2026-11-29-FPRMETA-0.3.0.md).
profile sol, effects.
B = use "../sol/lib/build".
CLI = use "../sol/lib/cli".
D = use "../sol/lib/digest".
J = use "std/jsondoc".
E = use "toolchain-elf".
digits text = text != "" and List.all (fn c -> c >= 48 and c <= 57) (String.codes text).
stable reported = case String.split 32 reported of
    ["fprmeta",version] -> (case String.split 46 version of
        [a,b,c] -> if List.all digits [a,b,c] then version else error "expected stable manager version"
      | _ -> error "expected stable manager version")
  | _ -> error "expected fprmeta version".
# the names fprmeta's own `platform` reports for this host
hostPlatform system machine =
  if system == "Darwin" and machine == "arm64" then "macos-arm64"
  else if system == "Linux" and machine == "x86_64" then "linux-x86_64"
  else if system == "Linux" and (machine == "aarch64" or machine == "arm64") then "linux-arm64"
  else error "fprmeta is packaged for macOS arm64 and Linux x86_64/arm64, not {system} {machine}".
# glibc's own libraries and loader (toolchain-elf's system set) plus libarchive
linuxDirect = List.append E.systemNames ["libarchive.so.13"].
# one ldd line without its load address: "libc.so.6 => /lib/.../libc.so.6"
lddLine line = t = String.trim line; i = String.indexOf " (0x" t; if i >= 0 then String.slice t 0 i else t.
systemPath p = String.startsWith "/lib/" p or String.startsWith "/lib64/" p or String.startsWith "/usr/lib/" p.
lddOk line = case String.words line of
    name :: "=>" :: path :: _ -> systemPath path
  | [path] -> systemPath path
  | _ -> False.
# Linux checks; returns (nativeLibraries, systemPackages, minimumGlibc)
linuxDeps binary =
  direct = E.needed binary;
  _ = (if List.all (fn n -> List.has n linuxDirect) direct then Unit else error "manager links a library other than glibc and libarchive: {direct}");
  lines = List.filter (fn l -> l != "" and not (String.startsWith "linux-vdso" l)) (List.map lddLine (String.lines (B.query ["ldd",binary])));
  _ = (if List.all lddOk lines then Unit else error "manager loads a library outside /lib, /lib64 and /usr/lib: {lines}");
  owners = List.map (fn pair -> (name, path) = pair; E.packageOf path) (E.resolvedClosure binary);
  _ = (if List.has "" owners then error "a library the manager loads belongs to no Debian package" else Unit);
  packages = List.fold (fn acc p -> pkg = (String.split 58 p) ! 0; if List.has pkg acc then acc else List.append acc [pkg]) [] owners;
  glibc = (case String.words (B.query ["getconf","GNU_LIBC_VERSION"]) of [_, v] -> v | _ -> error "cannot read this system's glibc version");
  (lines, packages, glibc).
# macOS checks, as in 0.2.x
darwinDeps binary =
  ds = List.map String.trim (List.drop 1 (String.lines (B.query ["/usr/bin/otool","-L",binary])));
  _ = (if List.all (fn line -> String.startsWith "/usr/lib/" line or String.startsWith "/System/" line) ds then Unit else error "manager links a non-system library");
  _ = B.command ["/usr/bin/codesign","--verify",binary];
  (ds, [], "").
package : String -> String -> String -> Unit .
package root binary output =
  _ = (if B.query ["git","-C",root,"status","--porcelain"] != "" then error "commit source changes before packaging" else Unit);
  revision = B.query ["git","-C",root,"rev-parse","HEAD"];
  version = stable (B.query [binary,"--version"]);
  system = B.query ["uname","-s"];
  platform = hostPlatform system (B.query ["uname","-m"]);
  darwin = system == "Darwin";
  (deps, packages, glibc) = (if darwin then darwinDeps binary else linuxDeps binary);
  _ = B.command ["mkdir","-p",B.query ["dirname",output]];
  _ = B.command ["mkdir",output];
  name = "fprmeta-{version}-{platform}";
  prefix = "{output}/{name}";
  _ = B.command ["mkdir","-p","{prefix}/bin"];
  _ = B.command ["cp","-pL",binary,"{prefix}/bin/fprmeta"];
  _ = B.command ["cp","-pL","{root}/LICENSE","{root}/tools/fprmeta/release.pub",prefix];
  filename = "{name}.tar.gz";
  archive = "{output}/{filename}";
  _ = (if darwin then B.runWith [("COPYFILE_DISABLE","1")] ["tar","-czf",archive,"-C",output,name]
       else B.command ["tar","--owner=0","--group=0","--numeric-owner","-czf",archive,"-C",output,name]);
  hash = unwrap (D.sha256File archive);
  size = parseInt (B.query (if darwin then ["stat","-f","%z",archive] else ["stat","-c","%s",archive]));
  floor = if darwin then [] else [("minimumGlibc",J.JStr glibc)];
  owned = if darwin then [] else [("systemPackages",J.JArr (List.map J.JStr packages))];
  manifest = J.JObj (List.concat [
    [("format",J.JNum 1),("version",J.JStr version),("component",J.JStr "fprmeta"),("platform",J.JStr platform)],
    floor,
    [("sourceRevision",J.JStr revision),("archive",J.JStr filename),("sha256",J.JStr hash),("size",J.JNum size),
     ("nativeLibraries",J.JArr (List.map J.JStr deps))],
    owned,
    [("publicKey",J.JStr (String.trim (readPath "{prefix}/release.pub")))]]);
  text = J.pretty manifest;
  _ = writePath "{output}/SHA256SUMS" "{hash}  {filename}\n";
  _ = writePath "{output}/{if darwin then "release.json" else "release-{platform}.json"}" (text + "\n");
  print text.
main : Unit -> Unit .
>! argsParsed = unwrap (CLI.parse [CLI.Option "binary" "" CLI.One,CLI.Option "output" "" CLI.One] (args Unit));
  root = B.query ["git","rev-parse","--show-toplevel"];
  binary = CLI.valueOr "{root}/build/fprmeta/fprmeta" "binary" argsParsed;
  output = CLI.valueOr "" "output" argsParsed;
  if output == "" or CLI.operands argsParsed != [] then error "expected --output DIRECTORY [--binary FPRMETA]" else
    package root (B.query ["realpath",binary]) output.
