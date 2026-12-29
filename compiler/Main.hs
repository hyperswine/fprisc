-- Main.hs — `fpr`: the ONE binary for the merged project.
--
-- Profiles are SUBCOMMANDS of one tool, not separate executables:
--
--   fpr compile [flags] in.fpr out.s     the AOT pipeline
--   fpr sol script.sol [args]            the HostedBytecode profile —
--                                        sol IS a set of configuration
--                                        options + libraries: the
--                                        bytecode VM/JIT (Sol.*), the
--                                        transactional runtime, the `>`
--                                        surface view, std auto-visible
--   fpr new|check|test|doctor           projects: an fpr.toml manifest
--                                        (Project.hs; build and run with no
--                                        file act on the project)
--   fpr stdcheck file.fpr               the std proof pass
--   fpr commit file.fpr [--major]       mint an immutable version into
--                                        .fpr (Commit.hs)
--   fpr versions [name]                 list committed versions
--
-- The sol pipeline links in as Sol.* modules (same GHC build, same
-- binary); its argv shape is preserved via withArgs, so everything sol
-- accepted, `fpr sol` accepts.  Flags and files follow a subcommand: on
-- their own they are refused, with what to type instead.
module Main (main) where

import qualified Publish
import qualified Project
import qualified Pkg
import qualified Build
import qualified BuildCache
import qualified Commit
import qualified Repin
import qualified Compile
import qualified Wcet
import qualified SRS.Main
import qualified Sol.Main
import qualified Sol.Http
import Data.List (isPrefixOf)
import Diagnostic.Suggest (closest)
import System.Environment (getArgs, getProgName, withArgs)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setLocaleEncoding, utf8)

-- keep in step with `version:` in fp-risc.cabal.  It is a constant rather
-- than Paths_fp_risc because the Makefile's fallback path builds with raw
-- ghc, where that module does not exist.
version :: String
version = "0.25.0-dev"

-- The subcommands, read off the usage text so the two cannot drift: a
-- mistyped one is answered with the one near it instead of the whole list.
subcommands :: [String]
subcommands = [w | l <- lines usage, ("fpr" : w : _) <- [words l]]

usage :: String
usage =
  unlines
    [ "fpr — the merged FP-RISC tool (one frontend, multiple execution profiles)",
      "",
      "  fpr new NAME [--template=cli|service|sol]  a project: fpr.toml, src/, tests/",
      "  fpr check [FILE...]                    type and safety check every module of the project (no main needed)",
      "  fpr build [--release]                  in a project: its entry point into build/ (build/release/)",
      "  fpr run [-- args...]                   in a project: build and run its entry point",
      "  fpr describe [--json] [--write]        in a project: its resolved roots, aliases, features, flags and target",
      "    check, build, run, test and describe take --feature=NAME=true|false for a feature of fpr.toml's [features]",
      "  fpr test [-v] [FILE...]                in a project: run tests/*.fpr|*.sol; exit 0 passes each",
      "  fpr pkg add|install|list|remove|pack   manage source-only library packages (.fpr/deps, fpr.lock)",
      "  fpr cache stats|doctor|compact|gc [--dry-run] [--max-mib=N]",
      "  fpr doctor                             toolchain, C compiler, SDK, caches and the project",
      "  fpr build <prog.fpr> [-o out] [--module]          an executable for this machine (the posix system)",
      "  fpr run <prog.fpr> [args...]           build and run it; a `profile sol.` program runs on the VM",
      "  fpr compile [flags] <in.fpr> <out.s>   AOT for a --system (bare-metal | qos-native | qos-portable | posix [--host=unix])",
      "    the file declares its profile: `profile builtin|base|extbase|sol.` (docs/2026-09-19-PROFILES.md)",
      "    --target=rv32                       scalar RV32 assembly for RV32IMC/ILP32 firmware",
      "    --profile=builtin --raw             the raw ABI: allocation-free, the C ABI of --lib/--export",
      "    --editor-json                      check only; versioned diagnostics, inputs and inferred types",
      "    --quiet                             refusals and warnings, without the checker's notes (compile; stderr)",
      "    --callables[=summary|json]          checked callable census/summaries (compile; stderr)",
      "    --trace-fn NAME                     native decisions for one function (compile; stderr)",
      "    --remarks[=hot|all|json]             native optimization remarks (compile/build; stderr)",
      "    --heap-budget=BYTES                 bound cumulative builtin C heap use at every RV64 --lib C export",
      "    --stack-report                      include native stack facts in assembly (automatic for C exports)",
      "    --stack-budget=BYTES                require bounded stack at every builtin RV64 --lib C export",
      "  fpr compile --target=bytecode <f>      the VM as a target: bytecode listing",
      "  fpr srs run|trace|replay|check MODEL.srs  simulate or verify a rewriting system",
      "  fpr sol <script.sol> [args]            HostedBytecode profile (the sol VM)",
      "  fpr stdcheck <file.fpr>                the std proof pass (intervals, measures, WCET); not `fpr check`",
      "  fpr wcet --target-manifest=M.json <p.fpr>  clock-cycle bounds of its Int functions on one RV32 machine",
      "  fpr commit <file.fpr> [--major]        mint an immutable version into .fpr/",
      "  fpr pin <file.fpr> [--deps] [--update[=spec,..]]  pin (or re-pin) its uses for commit",
      "  fpr repin [PATH ...]              move pins, .fpr/store and versions.db from fpr 0.23 or earlier to today's hashes",
      "  fpr versions [name]                    list committed versions (use \"name#hash\")",
      "  fpr publish <module.fpr>              publish an immutable host module; --stored NAME uses a commit",
      "  fpr watch [app.fpr] [--module SPEC...] [-- args]  hot-reload modules on saves (reads fpr.toml if omitted)",
      "  fpr push <name>                        push committed versions to a pkgstore",
      "  fpr pull <name>[.vX.Y]                 fetch a version into .fpr/store (PKGSTORE_URL)"
    ]

main :: IO ()
main = do
  setLocaleEncoding utf8
  -- paths and arguments too, in a container with no UTF-8 locale; bytes that are
  -- not UTF-8 still round-trip
  setFileSystemEncoding =<< mkTextEncoding "UTF-8//ROUNDTRIP"
  args <- getArgs
  invoked <- getProgName
  case args of
    ["sol-http-worker",request] -> Sol.Http.worker request
    _ | invoked == "srs" -> SRS.Main.main args
    ("srs" : rest) -> SRS.Main.main rest
    ("sol" : rest) -> withArgs rest Sol.Main.main
    _ | invoked `elem` ["sol", "launch-sol"] -> Sol.Main.main
    -- the VM as a TARGET: `fpr compile --target=bytecode f`
    -- routes the shared frontend's output into the
    -- Sol pipeline's bytecode emitter — the HostedBytecode profile is
    -- literally one more backend of the one compiler.
    ("compile" : rest) | "--target=bytecode" `elem` rest ->
      withArgs ("--asm" : [a | a <- rest, a /= "--target=bytecode"]) Sol.Main.main
    ("compile" : rest) -> withArgs rest Compile.compileMain
    ("new" : rest) -> Project.newMain version rest
    ("check" : rest) -> Project.checkMain version rest
    ("test" : rest) -> Project.testMain version rest
    ("pkg" : rest) -> Pkg.pkgMain version rest
    ("cache" : rest) -> BuildCache.command rest
    ("doctor" : rest) -> Project.doctorMain version rest
    ("describe" : rest) -> Project.describeMain version rest
    ("build" : rest) | Project.projectMode rest -> Project.buildMain version rest
    ("run" : rest) | Project.projectMode rest -> Project.runMain version rest
    ("build" : rest) -> Build.buildMain rest
    ("publish" : rest) -> Publish.publishMain rest
    ("watch" : rest) -> Publish.watchMain rest
    ("run" : rest) -> Build.runMain rest
    ("wcet" : rest) -> Wcet.wcetMain rest
    ("stdcheck" : rest) -> withArgs ("--stdcheck" : rest) Compile.compileMain
    ("commit" : rest) -> Commit.commitMain rest
    ("pin" : rest) -> Commit.pinMain rest
    ("repin" : rest) -> Repin.repinMain rest
    ("versions" : rest) -> Commit.versionsMain rest
    ("push" : rest) -> Commit.pushMain rest
    ("pull" : rest) -> Commit.pullMain rest
    ("help" : _) -> putStrLn usage
    ("--help" : _) -> putStrLn usage
    (v : _) | v `elem` ["--version", "-V", "version"] -> putStrLn ("fpr " ++ version)
    [] -> hPutStrLn stderr usage >> exitFailure
    -- A flag or a file on its own used to mean `compile`. Each refusal says
    -- what to type; a plain word is a mistyped subcommand, so it lists them.
    (a : _)
      | "-" `isPrefixOf` a -> refuse ("unknown option " ++ a ++ ": options follow a subcommand, as in `fpr compile " ++ a ++ "`")
      | '/' `elem` a || '.' `elem` a -> refuse ("which subcommand? `fpr run " ++ a ++ "`, `fpr check " ++ a ++ "` or `fpr compile " ++ a ++ " OUT.s`")
      | Just near <- closest a subcommands -> refuse ("unknown subcommand `" ++ a ++ "`. Did you mean `fpr " ++ near ++ "`?")
      | otherwise -> refuse ("unknown subcommand `" ++ a ++ "`\n\n" ++ usage)
  where refuse why = hPutStrLn stderr ("fpr: " ++ why) >> exitFailure
