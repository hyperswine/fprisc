module Main where

import Assembly
import Cases
import Checks
import Report
import qualified Wcet.Json as J
import Control.Exception (bracket, try, IOException, displayException)
import Control.Monad
import Data.List (intercalate, isPrefixOf, sort, stripPrefix)
import Data.Maybe (mapMaybe, fromMaybe, isJust)
import System.Directory
import System.Environment
import System.Exit
import System.FilePath
import System.IO
import System.Info
import System.Process
import System.Timeout
import Text.Read (readMaybe)

data Config = Config {family :: Family, compiler :: FilePath, baseline :: Maybe FilePath,
                      targets :: [String], shrink :: Bool, cycles :: Bool, root :: FilePath}

run :: FilePath -> FilePath -> [String] -> IO (String,String)
run dir exe args = do
  result <- timeout 90000000 $ readCreateProcessWithExitCode ((proc exe args){cwd=Just dir}) ""
  case result of
    Just (ExitSuccess,out,err) -> pure (out,err)
    Just (code,out,err) -> fail (unwords (exe:args) ++ show code ++ "\n" ++ take 3000 (err++out))
    Nothing -> fail ("timeout: " ++ unwords (exe:args))

assemble :: FilePath -> String -> FilePath -> IO ()
assemble dir target src = do
  let obj = ["-o",src++".o",src]
  case target of
    "rv64" -> do
      found <- findExecutable "riscv64-linux-gnu-as"
      void $ run dir (fromMaybe "riscv64-unknown-elf-as" found) ("-march=rv64gc":obj)
    _ -> void $ run dir "clang" (["-target",triple,"-c"] ++ obj)
  where triple = case target of
          "a64" -> "aarch64-linux-gnu"
          "x64" -> "x86_64-linux-gnu"
          "a64mac" -> "arm64-apple-macos"
          _ -> error "invalid target"

compile :: FilePath -> FilePath -> String -> String -> IO (Stats,Stats)
compile dir exe target suffix = do
  let file = target ++ suffix ++ ".s"
  void $ run dir exe ["compile","--system=posix","--target="++target,"case.fpr",file]
  assemble dir target file
  asm <- readFile' (dir </> file)
  either fail pure $ (,) <$> measure "base" asm <*> measure "probe" asm

-- Keep the warning identity, including which backend and comparison triggered it.
type Finding = (String,String,String)
inspectCase :: Config -> FilePath -> Int -> Expr -> IO [Finding]
inspectCase cfg dir seed e = do
  createDirectoryIfMissing True dir
  let (source,answer) = program (family cfg) seed e
  writeFile (dir </> "case.fpr") source
  writeFile (dir </> "case.tsv") $ unlines
    ["family\tversion\tseed\trule\toperations\ttargets",
     intercalate "\t" [show (family cfg),"1",show seed,rule seed,unwords (map show (operations e)),unwords (targets cfg)]]
  writeFile (dir </> "expected.txt") answer
  (out,_) <- run dir (compiler cfg) ["run","case.fpr"]
  writeFile (dir </> "actual.txt") out
  unless (words out == words answer) $ fail "wrong native result"
  fmap concat $ forM (targets cfg) $ \target -> do
    (a,b) <- compile dir (compiler cfg) target ""
    old <- traverse (\exe -> withBaselineHome $ compile dir exe target "-old") (baseline cfg)
    let pairs = [("pair",a,b)] ++ case old of
          Nothing -> []
          Just (oa,ob) -> [("revision-base",oa,a),("revision-probe",ob,b)]
        metrics = [(kind,k,u,v,v-u) | (kind,x,y) <- pairs,(k,u) <- x,Just v <- [lookup k y]]
        findings = [(target,kind,k) | (kind,x,y) <- pairs,k <- warnings (changes x y)]
    writeFile (dir </> target <.> "tsv") $ unlines $
      "comparison\tmetric\tbefore\tafter\tdelta" :
      [intercalate "\t" [kind,k,show u,show v,show d] | (kind,k,u,v,d) <- metrics]
    pure findings

-- Mutate only a program that already ran correctly. Require exit 1 and
-- exactly the requested diagnostic at the deletion, independently of prose.
checkMutation :: Config -> FilePath -> Int -> String -> IO ()
checkMutation cfg dir seed source = do
  let rows = lines source
      (kind,broken,col) = case reverse (last rows) of
        '.':')':rest | odd seed -> ("MissingClosingParen", reverse rest ++ ".", length rest)
        '.':rest | even seed -> ("MissingPeriod", reverse rest, length rest)
        _ -> error "expected a generated main with its terminator"
      line = length rows - 1
      expected = (False, [("parse",kind,toInteger line,toInteger col)])
      issue d = do
        code <- J.field "code" d >>= J.text
        name <- J.field "kind" d >>= J.text
        pos <- J.field "start" d
        l <- J.field "line" pos >>= J.natural
        c <- J.field "character" pos >>= J.natural
        pure (code,name,l,c)
      readReport raw = do
        r <- J.parse raw
        ok <- J.field "ok" r >>= J.bool
        ds <- J.field "diagnostics" r >>= J.list issue
        pure (ok,ds)
  writeFile (dir </> "invalid.fpr") (unlines (init rows ++ [broken]))
  writeFile (dir </> "invalid.expected") (show expected)
  let cmd = (proc (compiler cfg) ["compile","--editor-json","invalid.fpr","invalid.s"]){cwd=Just dir}
  result <- timeout 90000000 $ readCreateProcessWithExitCode cmd ""
  case result of
    Nothing -> fail "timeout checking invalid.fpr"
    Just (status,out,err) -> do
      writeFile (dir </> "invalid.json") err
      writeFile (dir </> "invalid.txt") out
      unless (status == ExitFailure 1 && readReport err == Right expected) $
        fail ("wrong refusal: " ++ show (status, readReport err) ++ ", expected " ++ show expected)

minimize :: Config -> FilePath -> Int -> Finding -> Expr -> IO Expr
minimize cfg dir seed wanted = go
  where
    go e = attempt e (smaller e)
    attempt e [] = pure e
    attempt e (x:xs) = do
      hits <- inspectCase cfg (dir </> "trial") seed x
      if wanted `elem` hits then go x else attempt e xs

bench :: Config -> FilePath -> String -> IO ()
bench cfg dir source = do
  let build name = do
        let code = takeWhile (not . isPrefixOf "main =") (lines source) ++
              ["drive : (n : Int | measure n) -> Int -> Int .",
               "drive n acc = if n <= 0 then acc else drive (n - 1) (acc + "++name++" n 7).",
               "main = print \"{drive 200000 0}\"."]
        writeFile (dir </> name <.> "fpr") (unlines code)
        void $ run dir (compiler cfg) ["build",name++".fpr","--with",root cfg </> "tests/asm-probes/cycles.c","-o",name]
      sample name = do
        (out,err) <- run dir (dir </> name) []
        case mapMaybe (stripPrefix "cycles=") (lines err) of
          [v] | Just n <- readMaybe v, n > (0::Integer) -> pure (out,n)
          _ -> fail ("hardware cycles unavailable: "++err)
  mapM_ build ["base","probe"]
  pairs <- forM [0..6::Int] $ \i -> do
    ((x,a),(y,b)) <- if even i then (,) <$> sample "base" <*> sample "probe"
                       else flip (,) <$> sample "probe" <*> sample "base"
    unless (x == y && not (null (words x))) $ fail "benchmark checksum mismatch"
    pure (a,b)
  let median f = sort (map f pairs) !! 3
  writeFile (dir </> "cycles.tsv") $ unlines ("base\tprobe":[show a++"\t"++show b | (a,b) <- pairs])
  print ("median process cycles",median fst,median snd)

one :: Config -> FilePath -> Int -> IO ()
one cfg out seed = do
  let dir = out </> show seed
      e = generate (family cfg) seed
  hits <- inspectCase cfg dir seed e
  when (family cfg == Composed) $ checkMutation cfg dir seed (fst (program Composed seed e))
  writeCase dir (targets cfg) (isJust (baseline cfg))
  writeFile (dir </> "warnings.txt") (unlines (map show hits))
  putStrLn $ unwords [show seed,rule seed,show hits]
  let revisions = filter (\(_,kind,_) -> kind /= "pair") hits
  case revisions ++ hits of
    [] -> pure ()
    wanted:_ -> do
      when (shrink cfg) $ do
        reduced <- minimize cfg dir seed wanted e
        let dest = dir </> "minimal"
        final <- inspectCase cfg dest seed reduced
        unless (wanted `elem` final) $ fail "unstable warning"
        writeCase dest (targets cfg) (isJust (baseline cfg))
        writeFile (dest </> "warnings.txt") (unlines (map show final))
        doesDirectoryExist (dir </> "trial") >>= flip when (removeDirectoryRecursive (dir </> "trial"))
        putStrLn $ render e ++ " -> " ++ render reduced ++ " preserving " ++ show wanted
  when (cycles cfg) $ bench cfg dir (fst (program (family cfg) seed e))
  let link suffix label = "<a href='" ++ show seed ++ "/" ++ suffix ++ "'>" ++ label ++ "</a> "
  appendFile (out </> "index.html") $ "<p>" ++ link "index.html" (show seed ++ " " ++ rule seed)
    ++ (if shrink cfg && not (null hits) then link "minimal/index.html" "Reduced" else "")
    ++ (if family cfg == Composed then link "invalid.fpr" "Mutation" ++ link "invalid.txt" "Diagnostic" else "")
    ++ (if cycles cfg then link "cycles.tsv" "Cycles" else "")
    ++ show hits ++ "</p>\n"
  appendFile (out </> "results.tsv") $ intercalate "\t" [show seed,rule seed,show hits] ++ "\n"

main :: IO ()
main = do
  selfTest
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let validate [] = pure ()
      validate (k:xs) | k `elem` ["--cycles","--shrink","--all-targets","--composed"] = validate xs
      validate (k:v:xs) | k `elem` ["--compiler","--baseline","--out","--seed","--count"]
                            && not ("--" `isPrefixOf` v) = validate xs
      validate xs = die ("unknown or incomplete arguments: " ++ show xs)
  validate args
  let opt k def = fromMaybe def (lookup k (zip args (drop 1 args)))
      native = if os == "darwin" then "a64mac" else if arch == "x86_64" then "x64" else "a64"
      ts = if "--all-targets" `elem` args then ["a64","x64","rv64"] else [native]
  (seed,count) <- case (readMaybe (opt "--seed" "0"),readMaybe (opt "--count" "16")) of
    (Just n,Just m) | n >= 0 && m >= 0 -> pure (n,m::Int)
    _ -> die "expected nonnegative seed and count"
  here <- getCurrentDirectory
  exe <- makeAbsolute (opt "--compiler" "./fpr")
  old <- traverse makeAbsolute (lookup "--baseline" (zip args (drop 1 args)))
  let suite = if "--composed" `elem` args then Composed else Classic
      cfg = Config suite exe old ts ("--shrink" `elem` args) ("--cycles" `elem` args) here
  out <- makeAbsolute (opt "--out" "build/asm-check")
  createDirectoryIfMissing True out
  entries <- listDirectory out
  unless (null entries) $ die "choose a new or empty --out directory"
  indexPage out
  let cache = out </> "cache"
  setEnv "XDG_CACHE_HOME" cache
  setEnv "FPR_HOME" here
  forM_ (("current",exe):[("baseline",p) | Just p <- [old]]) $ \(label,path) -> do
    (v,_) <- run here path ["--version"]
    (hash,_) <- run here "git" ["hash-object",path]
    writeFile (out </> label <.> "txt") (unlines [path,v,hash])
  let loop i = when (count == 0 || i < count) $ do
        let n = seed+i
        exists <- doesPathExist (out </> show n)
        when exists $ die ("seed already saved, choose a fresh --out: " ++ show n)
        -- Continuous sampling keeps the last complete batch and the live one.
        -- Only directories created by this invocation can be retired here.
        when (count == 0 && i > 0 && i `mod` 100 == 0) $ do
          doesDirectoryExist cache >>= flip when (removeDirectoryRecursive cache)
          when (i >= 200) $ do
            forM_ [n-200 .. n-101] $ \j -> removeDirectoryRecursive (out </> show j)
            indexPage out
            forM_ [n-100 .. n-1] $ \j ->
              appendFile (out </> "index.html") ("<p><a href='" ++ show j ++ "/index.html'>" ++ show j ++ " " ++ rule j ++ "</a></p>")
        result <- try (one cfg out n)
        case result of
          Left ex -> do
            writeFile (out </> "failure.txt") (show n ++ " " ++ displayException (ex::IOException))
            die (show n ++ " " ++ displayException ex)
          Right () -> do
            -- Never retain per-translation-unit prelude copies.
            forM_ [out </> show n, out </> show n </> "minimal"] $ \dir -> do
              let units = dir </> "units"
              doesDirectoryExist units >>= flip when (removeDirectoryRecursive units)
            loop (i+1)
  loop 0

-- A release launcher must resolve its own prelude, not the checkout's.
withBaselineHome :: IO a -> IO a
withBaselineHome action = bracket (lookupEnv "FPR_HOME") restore $ \_ -> do
  lookupEnv "ASM_BASELINE_HOME" >>= restore
  action
  where restore = maybe (unsetEnv "FPR_HOME") (setEnv "FPR_HOME")
