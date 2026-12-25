-- Intent: every place a program can run, behind one question: what came of it.
-- A target that cannot run here says why, so it is reported and never counted
-- as passed. The settings that switch an optimization off are targets of their
-- own, each with a cache of its own.
module Targets (Outcome (..), Target (..), targetsHere, configurations) where

import Data.List (isPrefixOf)
import Process
import System.Directory
import System.Environment (lookupEnv)
import System.FilePath
import System.Info (arch, os)

data Outcome
  = Printed [String]              -- it ran and ended well
  | Refused [String]              -- the compiler said no: its messages
  | Broke String Ending [String]  -- the phase that did neither, how it ended and what it had printed
  deriving (Eq, Show)

-- `compiles` and `answers` take the source and a stem for the files they leave,
-- `answers` also how many seconds the program may run
data Target = Target
  { title :: String
  , widths :: Bool               -- has the fixed widths, which Sol does not
  , missing :: Maybe String      -- why it cannot run here
  , compiles :: FilePath -> FilePath -> IO Outcome
  , answers :: Double -> FilePath -> FilePath -> IO Outcome
  }

-- what each setting switches off; the names are the compiler's own
configurations :: [(String, [(String, String)])]
configurations =
  [ ("unfused", off ["LIST_FUSE", "VEC_FUSE", "KEYED_LIST_FOLD", "SNOC_FOLD"])
  , ("no-interval", off ["INTERVAL"]), ("no-inline", off ["INLINE"]), ("no-spec", off ["SPEC"]), ("no-reuse", off ["REUSE"])
  , ("no-field-workers", off ["FIELD_WORKERS"]), ("no-vector-kernels", off ["VEC_FUSE", "VEC_FAST", "VEC_SIMD"])
  , ("no-fast-strings", off ["STR_FAST"]), ("no-regions", off ["LOOP_REGIONS", "CALL_REGIONS"])
  , ("no-shallow-stack", off ["SHALLOW_STACK"]), ("no-list-folds", off ["KEYED_LIST_FOLD", "SNOC_FOLD"])
  , ("shared-map", [("FPR_SHARED_MAP", "1")]), ("four-harts", [("FPR_HARTS", "4")])
  , ("assumptions-tested", [("FPR_ASSUME_CHECK", "1")]) ]
  where off names = [("FPR_NO_" ++ n, "1") | n <- names]

targetsHere :: FilePath -> FilePath -> IO [Target]
targetsHere root out = do
  createDirectoryIfMissing True (out </> "bin")
  -- the one binary is `sol` when it is called by that name
  linked <- doesPathExist sol
  if linked then pure () else createFileLink fpr sol
  rosetta <- if intelToo then (\(e, _, _) -> e) <$> call (Call "/usr/bin/arch" ["-x86_64", "/usr/bin/true"] [] 20 (out </> "bin" </> "rosetta")) else pure Late
  ci <- maybe False (not . null) <$> lookupEnv "CI"
  boards <- mapM (board ci) ["64", "32"]
  pure $ native "native" [] [] Nothing : interpreted
    : [native ("native/" ++ n) [] settings' Nothing | (n, settings') <- configurations]
    ++ [native "x86-64" ["--target=macos-x86_64"] [] (if rosetta == Exited 0 then Nothing else Just "no Rosetta to run it") | intelToo]
    ++ [native "x86-64" [] [] (Just "it is what native is here") | arch == "x86_64"]
    ++ [native "arm64" [] [] (Just (if arch == "aarch64" then "it is what native is here" else "this host is no ARM64 machine"))]
    ++ boards
  where
    fpr = root </> "fpr"
    sol = out </> "bin" </> "sol"
    intelToo = arch == "aarch64" && os == "darwin"

    -- One step of a target's work, in the target's own environment. The compiler
    -- may take 3 GiB (the largest night program takes 1.6): past that it ends and
    -- says so, instead of taking the machine down with it.
    step t more what limit at cmd args = do
      (e, o, r) <- call (Call cmd args (more ++ own) limit (at ++ "-" ++ what))
      pure (what, e, o, r)
      where own = [ ("FPR_HOME", root), ("FPR_PATH", root), ("SOL_STATE_DIR", out </> "state")
                  , ("XDG_CACHE_HOME", out </> "cache" </> map (\c -> if c == '/' then '-' else c) t), ("GHCRTS", "-M3g") ]
    after' built runIt = case compiled built of { Printed _ -> runIt; no -> pure no }

    interpreted = Target "sol" False Nothing
      (\src at -> compiled <$> step "sol" [] "check" 300 at fpr ["sol", "--check", src])
      (\limit src at -> ran (Just . lines) <$> step "sol" [] "run" limit at fpr ["sol", src])

    native t flags settings' why = Target t True why
      (\src at -> compiled <$> build src at)
      (\limit src at -> build src at >>= \built -> after' built (ran (Just . lines) <$> step t settings' "run" limit at (exe at) []))
      where build src at = step t settings' "build" 900 at fpr (["build"] ++ flags ++ [src, "-o", exe at])
            exe at = at ++ ".native-test"

    -- The Makefile's own image, booted under this runner's deadline: a hung
    -- emulator does not answer to anything gentler.
    board ci bits = do
      tools <- mapM findExecutable needed
      let lacking = [t | (t, Nothing) <- zip needed tools]
      if ci && not (null lacking) then fail ("CI has no " ++ unwords lacking) else
        pure (Target t True (if null lacking then Nothing else Just ("no " ++ unwords lacking)) (\src at -> compiled <$> make src at)
               (\limit src at -> make src at >>= \built -> after' built (ran console <$> boot limit at)))
      where
        t = "rv" ++ bits
        qemu = "qemu-system-riscv" ++ bits
        needed = ["riscv64-unknown-elf-gcc", qemu]
        image at = at ++ ".image" </> "image.elf"
        make src at = step t [] "build" 900 at "make"
          [ "-s", "-C", root, "-o", "fpr", "bare-metal", "XLEN=" ++ bits, "FPRC=" ++ fpr, "SOL=" ++ sol, "HARTS=2"
          , "PROG=" ++ src, "BUILD=" ++ takeDirectory (image at), "IMAGE=" ++ image at ]
        boot limit at = step t [] "run" limit at qemu
          [ "-accel", "tcg,thread=multi", "-machine", "virt", "-smp", "2", "-m", "256M", "-nographic", "-bios", "none", "-kernel", image at ]

    compiled (what, e, o, r) = case (e, filter ("  * " `isPrefixOf`) (lines (r ++ o))) of
      (Exited 0, _) -> Printed []
      (Exited 1, says@(_ : _)) -> Refused says
      _ -> Broke what e (printed (r ++ o))
    ran view (what, e, o, r) = case (e, view o) of
      (Exited 0, Just text) -> Printed text
      _ -> Broke what e (printed (o ++ r))
    printed = lines . filter (/= '\r')

-- A board has one stream for the program, the runtime's log and its last word,
-- and ends its lines as a terminal wants them. No last word: it did not end well.
console :: String -> Maybe [String]
console text
  | any ("[fpr] main =>" `isPrefixOf`) ls = Just [l | l <- ls, take 1 l `elem` map (: []) ['0' .. '9']]
  | otherwise = Nothing
  where ls = lines (filter (/= '\r') text)
