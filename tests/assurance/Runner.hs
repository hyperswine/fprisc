-- Intent: run the same standalone source on both backends. A refusal is
-- evidence only at compile time, with the requested diagnostic and exit 1.
module Runner where

import Control.Monad (unless, when)
import Data.List (isInfixOf)
import Programs
import System.Directory
import System.Exit
import System.FilePath
import System.Process
import System.Timeout (timeout)

data Backend = Native | Unfused | Sol deriving (Eq, Show)
data Failure = BuildFailed Int | RunFailed Int | WrongOutput | Accepted | WrongDiagnostic
  deriving (Eq, Show)
type Check = Variant -> Expr -> IO (Maybe Failure)

-- The pair of files is itself a conformance test. Write it before invoking
-- either backend so even a compiler crash leaves a standalone reproducer.
fixture :: FilePath -> Variant -> Expr -> IO ()
fixture stem variant expr = do
  let (src,expected) = program variant expr
  createDirectoryIfMissing True (takeDirectory stem)
  writeFile (stem <.> "fpr") src
  writeFile (stem <.> if variant == Valid then "expected" else "refused") expected

check :: FilePath -> FilePath -> Backend -> Check
check root stem backend variant expr = do
  fixture stem variant expr
  let src = stem <.> "fpr"
      fpr = root </> "fpr"
      exe = takeDirectory stem </> "native-test"
      logPath = stem <.> show backend
      expected = snd (program variant expr)
      invoke phase cmd args = do
        let path = logPath <.> phase
        result <- timeout 90000000 $ readCreateProcessWithExitCode (proc cmd args) ""
        case result of
          Nothing -> fail ("timeout in " ++ path)
          Just (status,out,err) -> do
            writeFile path (show status ++ "\nstdout\n" ++ out ++ "\nstderr\n" ++ err)
            pure (status,out,err)
  (code,out,err) <- case backend of
    Unfused -> invoke "build" "env" ["FPR_NO_LIST_FUSE=1","FPR_NO_VEC_FUSE=1","FPR_NO_KEYED_LIST_FOLD=1","FPR_NO_SNOC_FOLD=1",fpr,"build",src,"-o",exe]
    Native -> invoke "build" fpr ["build",src,"-o",exe]
    Sol -> invoke "build" fpr ["sol","--check",src]
  result <- case (variant,code) of
    (Valid,ExitSuccess) -> do
      (status,actual,_) <- case backend of
        Unfused -> invoke "run" exe []
        Native -> invoke "run" exe []
        Sol -> invoke "run" fpr ["sol",src]
      pure $ case status of
        ExitFailure n -> Just (RunFailed n)
        ExitSuccess | actual == expected -> Nothing
                    | otherwise -> Just WrongOutput
    (_,ExitSuccess) -> pure (Just Accepted)
    (Valid,ExitFailure n) -> pure (Just (BuildFailed n))
    (_,ExitFailure 1) -> pure $ if expected `isInfixOf` (out ++ err) then Nothing else Just WrongDiagnostic
    (_,ExitFailure n) -> pure (Just (BuildFailed n))
  when (backend /= Sol && code == ExitSuccess) (removeFile exe)
  pure result

-- Keep the backend, variant and failure category fixed. Rechecking the valid
-- sibling prevents a broken, ill-typed reduction from impersonating a bad
-- diagnostic. The budget also bounds repeated compiles on a failing runner.
reduce :: Check -> Variant -> Failure -> Expr -> IO Expr
reduce run variant wanted original = go (48 :: Int) original (smaller original)
  where
    go 0 best _ = pure best
    go _ best [] = pure best
    go budget best (e:rest) = do
      valid <- if variant == Valid then pure Nothing else run Valid e
      hit <- if valid == Nothing then run variant e else pure Nothing
      if hit == Just wanted
        then go (budget-1) e (smaller e)
        else go (budget-1) best rest

-- Reproduce before reducing and once more at the final size. Keep unstable
-- failures red, but never promote them as deterministic regression tests.
regression :: FilePath -> String -> Check -> Variant -> Failure -> Expr -> IO Expr
regression out name run variant wanted original = do
  let confirm e = do
        hit <- run variant e
        unless (hit == Just wanted) $ fail ("unstable failure: " ++ name ++ ", observed " ++ show hit)
  confirm original
  best <- reduce run variant wanted original
  confirm best
  fixture (out </> "regressions" </> name) variant best
  pure best
