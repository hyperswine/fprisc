-- Project.hs -- FP-RISC projects: the fpr.toml manifest and the commands
-- that work inside a project (docs/archive/2026-10-31-PROJECT-WORKFLOW.md).
--
--   fpr new NAME [--template=cli|service|sol]   scaffold a project
--   fpr check [FILE...]                         check every module (no `main` needed)
--   fpr build [--release] [flags]               build the entry point into build/
--   fpr run [flags] [-- args]                   build and run it (Sol: on the VM)
--   fpr test [-v] [FILE...]                     run the programs in tests/
--   check, build, run and test take --feature=NAME=true|false (a [features] name)
--   fpr doctor                                  report toolchain, C tools, SDK, caches
--   fpr describe [--json] [--write]             the resolved project: roots, aliases, features, flags
--                                               (docs/2026-12-21-PROJECT-DESCRIPTION.md)
--
-- A project is the directory holding fpr.toml, found by walking up from
-- the current directory.  The name is not QOS's qos.toml, and the walk
-- stops at a qos.toml: neither tool picks up the other's project.  An
-- explicit file (`fpr build prog.fpr`, `fpr run prog.fpr`, `fpr sol x.sol`)
-- never consults a manifest; Main sends build/run here only when they are
-- given no file (projectMode).
module Project
  ( Kind (..), Manifest (..), ManifestExtras (..), ProjectDescription (..), Template (..),
    manifestFile, parseManifest, parseManifestExtras, renderManifest, compatible, parseVersion,
    projectMode, templateFiles,
    describeProject, renderProjectDescriptionJson, takeFeatures, compileTargetFlag,
    newMain, checkMain, buildMain, runMain, testMain, doctorMain, describeMain
  ) where

import Blake3 (readModuleHash, storeBlobName)
import Control.Exception (SomeException, try)
import Control.Monad (forM, forM_, unless, when)
import Data.Char (isAlphaNum, isControl, isDigit, isHexDigit, isLower, isSpace, ord)
import Data.List (intercalate, isPrefixOf, isSuffixOf, nub, sort)
import Diagnostic.Suggest (closest, closestOption, didYouMean)
import Data.Maybe (fromMaybe, isJust, isNothing)
import qualified Build
import qualified BuildCache
import qualified Compile
import qualified Compiler.Options as Options
import Frontend.ProjectProfile (parseProfileString)
import Frontend.Syntax (STop (..))
import Frontend.Traverse (stripPosTops)
import Home (fprHome, reservedPackage)
import qualified Data.IORef
import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (bracket_)
import qualified Data.Map.Strict as M
import qualified Sol.Cap
import qualified Sol.Cache
import qualified Sol.Txn
import System.Directory
  ( XdgDirectory (..), canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist,
    findExecutable, getCurrentDirectory, getXdgDirectory, listDirectory, makeAbsolute,
    renameFile, setCurrentDirectory )
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, setEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (isRelative, joinPath, makeRelative, normalise, searchPathSeparator, splitDirectories, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO (hFlush, hPutStrLn, readFile', stderr, stdout)
import qualified System.Info
import System.Process (proc, readCreateProcessWithExitCode, readProcessWithExitCode)
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Numeric (showFFloat, showHex)
import Text.Read (readMaybe)

-- ---- the manifest ---------------------------------------------------------

manifestFile :: FilePath
manifestFile = "fpr.toml"

-- the one format this toolchain reads; a newer one is refused, not guessed at
manifestFormat :: Int
manifestFormat = 1

data Kind = Cli | Service | SolScript deriving (Eq, Show)

data Manifest = Manifest
  { mFormat :: Int,
    mName :: String,
    mVersion :: String, -- the application's own version
    mKind :: Kind,
    mEntry :: FilePath, -- relative to the project root
    mToolchain :: String, -- the oldest compatible fpr (same series: see `compatible`)
    mTarget :: String, -- "host", or a Build --target name
    mDeps :: [(String, String)], -- name, "vX.Y#hash": a committed version (fpr commit / fpr pull)
    mProfile :: String -- the profile of files that declare none ("sol, effects"); "" when not given
  }
  deriving (Eq, Show)

kindName :: Kind -> String
kindName k = case k of Cli -> "cli"; Service -> "service"; SolScript -> "sol"

-- the targets `fpr build --target=` names (Build.plan), plus this machine
targets :: [String]
targets = ["host", "linux-aarch64", "linux-x86_64", "linux-riscv64", "macos-x86_64"]

-- A TOML subset: comments, [section] headers, and `key = value` where a value
-- is a "string", an integer, true/false, or a one-line ["string", ...] array.
-- Every key is known; an unknown one is an error with its line, so a typo or
-- a section from a newer toolchain is never silently ignored.
data Value = VStr String | VInt Int | VBool Bool | VList [String] deriving (Eq, Show)

parseToml :: String -> Either String [((String, String), (Int, Value))]
parseToml text = go "" (zip [1 ..] (lines text)) []
  where
    go _ [] acc = Right (reverse acc)
    go sec ((n, raw) : rest) acc =
      let l = trim (stripComment raw)
       in if null l then go sec rest acc
          -- [grants] has its own line shape ("script.sol" = ["serial=..."]),
          -- read and checked by Sol.Cap
          else if sec == "grants" && not ("[" `isPrefixOf` l) then go sec rest acc
          else if "[" `isPrefixOf` l then
            if "]" `isSuffixOf` l && length l > 2 && all keyChar (trim (init (drop 1 l)))
              then go (trim (init (drop 1 l))) rest acc
              else Left (at n "a section header is [name]")
          else case break (== '=') l of
            (k, '=' : v) | k' <- trim k, not (null k'), all keyChar k' ->
              case value (trim v) of
                Right x
                  | any ((== (sec, k')) . fst) acc -> Left (at n ("`" ++ k' ++ "` is given twice"))
                  | otherwise -> go sec rest (((sec, k'), (n, x)) : acc)
                Left why -> Left (at n why)
            _ -> Left (at n "expected `key = value`")
    at n why = manifestFile ++ ":" ++ show (n :: Int) ++ ": " ++ why
    keyChar c = isAlphaNum c || c == '_' || c == '-'
    value v
      | "\"" `isPrefixOf` v = case str (drop 1 v) of
          Right (s, "") -> Right (VStr s)
          Right _ -> Left "text after a string"
          Left why -> Left why
      | v == "true" = Right (VBool True)
      | v == "false" = Right (VBool False)
      | not (null v), all isDigit v = Right (VInt (read v))
      | "[" `isPrefixOf` v, "]" `isSuffixOf` v = VList <$> items (trim (init (drop 1 v)))
      | otherwise = Left ("not a value: " ++ v ++ " (strings are quoted)")
    items s
      | null s = Right []
      | otherwise = case s of
          '"' : r -> do
            (x, after) <- str r
            case trim after of
              "" -> Right [x]
              ',' : more -> (x :) <$> items (trim more)
              _ -> Left "array items are separated by commas"
          _ -> Left "array items are quoted strings"
    -- a basic string: \" \\ \n \t escapes
    str s = case s of
      [] -> Left "unterminated string"
      '"' : r -> Right ("", r)
      '\\' : c : r -> do
        e <- case c of '"' -> Right '"'; '\\' -> Right '\\'; 'n' -> Right '\n'; 't' -> Right '\t'; _ -> Left ("unknown escape \\" ++ [c])
        (x, after) <- str r
        Right (e : x, after)
      c : r -> do
        (x, after) <- str r
        Right (c : x, after)
    stripComment = scan False
      where
        scan _ [] = []
        scan q ('\\' : c : r) | q = '\\' : c : scan q r
        scan q ('"' : r) = '"' : scan (not q) r
        scan False ('#' : _) = []
        scan q (c : r) = c : scan q r

trim :: String -> String
trim = f . f where f = reverse . dropWhile isSpace

parseManifest :: String -> Either String Manifest
parseManifest text = do
  kvs <- parseToml text
  grants <- Sol.Cap.manifestGrants text
  forM_ (concatMap snd grants) (Sol.Cap.parseGrant "/")
  let known =
        [("", "manifest"), ("project", "name"), ("project", "version"), ("project", "kind"), ("project", "entry"), ("project", "profile"),
         ("toolchain", "fpr"), ("target", "name"), ("paths", "roots"), ("paths", "generated"),
         ("reload", "modules"), ("reload", "restart")]
      openSections = ["dependencies", "features", "feature_roots", "aliases", "providers", "metadata"]
      line k = maybe "" (\(n, _) -> manifestFile ++ ":" ++ show n ++ ": ") (lookup k kvs)
  forM_ kvs $ \((sec, k), (n, _)) ->
    unless ((sec, k) `elem` known || sec `elem` openSections) $
      Left (manifestFile ++ ":" ++ show n ++ ": unknown " ++ (if null sec then "key `" ++ k ++ "`" else "key `" ++ k ++ "` in [" ++ sec ++ "]")
            ++ " (this fpr reads manifest format " ++ show manifestFormat ++ "; a newer toolchain may know it)")
  case lookup ("reload", "modules") kvs of
    Nothing -> Right ()
    Just (_, VList _) -> Right ()
    Just _ -> Left (line ("reload", "modules") ++ "`modules` in [reload] is a list of module names or paths")
  case lookup ("reload", "restart") kvs of
    Nothing -> Right ()
    Just (_, VBool _) -> Right ()
    Just _ -> Left (line ("reload", "restart") ++ "`restart` in [reload] is true or false")
  _ <- parseExtrasFromKvs kvs
  format <- case lookup ("", "manifest") kvs of
    Just (_, VInt v) -> Right v
    Just _ -> Left (line ("", "manifest") ++ "`manifest` is the format number, an integer")
    Nothing -> Left (manifestFile ++ ": no `manifest = " ++ show manifestFormat ++ "` line (the format version)")
  when (format /= manifestFormat) $
    Left (line ("", "manifest") ++ "manifest format " ++ show format ++ " is not one this fpr reads (it reads " ++ show manifestFormat ++ ")")
  let need k = case lookup k kvs of
        Just (_, VStr s) -> Right s
        Just _ -> Left (line k ++ "`" ++ snd k ++ "` is a quoted string")
        Nothing -> Left (manifestFile ++ ": [" ++ fst k ++ "] has no `" ++ snd k ++ "`")
      opt k d = case lookup k kvs of Nothing -> Right d; _ -> need k
  name <- need ("project", "name")
  unless (validName name) $
    Left (line ("project", "name") ++ "a project name is lower-case letters, digits, - and _, starting with a letter")
  version <- need ("project", "version")
  unless (not (null version) && all (\c -> isAlphaNum c || c `elem` ".+-") version) $
    Left (line ("project", "version") ++ "a version is letters, digits and . + - (for example 0.1.0)")
  kindS <- need ("project", "kind")
  kind <- case kindS of
    "cli" -> Right Cli
    "service" -> Right Service
    "sol" -> Right SolScript
    _ -> Left (line ("project", "kind") ++ "kind is cli, service or sol")
  entry <- need ("project", "entry")
  let want = if kind == SolScript then ".sol" else ".fpr"
  unless (isRelative entry && ".." `notElem` splitDirectories entry && takeExtension entry == want) $
    Left (line ("project", "entry") ++ "the entry is a " ++ want ++ " file inside the project (a relative path)")
  profile <- opt ("project", "profile") ""
  case lookup ("project", "profile") kvs of
    Nothing -> Right ()
    Just _ -> either (\why -> Left (line ("project", "profile") ++ why)) (const (Right ())) (parseProfileString profile)
  tool <- need ("toolchain", "fpr")
  unless (isJust (toolchainVersion (pinVersion tool))) $
    Left (line ("toolchain", "fpr") ++ "the toolchain is a version: \"0.12.0\" (that or a later compatible release) or \"=0.12.3\" (exactly that release)")
  target <- opt ("target", "name") "host"
  unless (target `elem` targets) $
    Left (line ("target", "name") ++ "target is one of " ++ intercalate ", " targets)
  when (kind == SolScript && target /= "host") $
    Left (line ("target", "name") ++ "a sol project runs on this machine's VM: target is host")
  deps <- forM [(k, v) | (("dependencies", k), v) <- kvs] $ \(k, (n, v)) -> case v of
    VStr s | validDep s -> Right (k, s)
    _ -> Left (manifestFile ++ ":" ++ show n ++ ": a dependency is \"vX.Y#b3:HASH\", a committed version (fpr versions NAME); a 16-digit pre-1.0 hash is re-pinned by `fpr repin`")
  Right (Manifest format name version kind entry tool target deps profile)

validName :: String -> Bool
validName n = case n of
  c : r -> isLower c && all (\x -> isLower x || isDigit x || x == '-' || x == '_') r
  [] -> False

validDep :: String -> Bool
validDep s = case break (== '#') s of
  ('v' : v, '#' : h) -> isJust (parseVersion v) && isJust (readModuleHash h)
  _ -> False

renderManifest :: Manifest -> String
renderManifest m =
  unlines $
    [ "# " ++ manifestFile ++ " -- an FP-RISC project (docs/archive/2026-10-31-PROJECT-WORKFLOW.md in the fprisc repo)",
      "manifest = " ++ show (mFormat m),
      "",
      "[project]",
      "name = " ++ q (mName m),
      "version = " ++ q (mVersion m),
      note ("kind = " ++ q (kindName (mKind m))) "cli | service | sol",
      "entry = " ++ q (mEntry m)]
      ++ ["profile = " ++ q (mProfile m) | not (null (mProfile m))]
      ++ ["",
      "[toolchain]",
      note ("fpr = " ++ q (mToolchain m)) (if isExact (mToolchain m) then "exactly this fpr" else "this fpr or a later compatible one"),
      "",
      "[target]",
      note ("name = " ++ q (mTarget m)) (intercalate " | " targets),
      "",
      "[dependencies]",
      "# name = \"vX.Y#HASH\"     a committed version: fpr commit, fpr versions, fpr pull"
    ]
      ++ [k ++ " = " ++ q v | (k, v) <- mDeps m]
  where
    q s = show s
    note l n = l ++ replicate (max 1 (24 - length l)) ' ' ++ "# " ++ n

-- Numeric core for ordering and legacy short-version readers. Prerelease
-- identity is retained separately by compatible and by newly created projects.
releaseOf :: String -> String
releaseOf = takeWhile (/= '-')

-- "0.12.0" -> [0,12,0]; "0.13.0-dev" -> [0,13,0]
parseVersion :: String -> Maybe [Int]
parseVersion s0 = let s = releaseOf s0 in case splitOn '.' s of
  parts | not (null parts), length parts <= 3, all (\p -> not (null p) && all isDigit p) parts -> traverse readMaybe parts
  _ -> Nothing
  where
    splitOn c t = case break (== c) t of
      (a, _ : b) -> a : splitOn c b
      (a, []) -> [a]

-- Public toolchain pins use the same three-component syntax as the launchers.
-- parseVersion remains permissive for old vX.Y dependency references.
toolchainVersion :: String -> Maybe [Int]
toolchainVersion text = do
  parts <- parseVersion text
  let core = releaseOf text
      tag = drop (length core) text
      split s = case break (== '.') s of (a, []) -> [a]; (a, _:b) -> a : split b
      ascii c = c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '-'
      canonical = intercalate "." (map show parts) == core
      goodTag = case tag of [] -> True; '-' : rest -> all (\p -> not (null p) && all ascii p) (split rest); _ -> False
  if length parts == 3 && canonical && goodTag && all (\n -> n >= 0 && toInteger n <= 4611686018427387903) parts
    then Just parts else Nothing

-- A pin is "0.12.0" (that release or a later compatible one) or "=0.12.3"
-- (exactly that release; docs/2026-11-01-TOOLCHAIN-MANAGER.md).
isExact :: String -> Bool
isExact p = take 1 p == "="

pinVersion :: String -> String
pinVersion p = if isExact p then drop 1 p else p

-- `running` satisfies a manifest asking for `wanted`.  A compatible pin
-- wants the same release series (major.minor while the major is 0, else the
-- major) and not older. Stable pins never opt into prereleases; exact pins
-- distinguish tags. Installed compilers use the archive's recorded release
-- identity, since an rc archive may contain a compiler reporting the base version.
compatible :: String -> String -> Bool
compatible running wanted = case (toolchainVersion running, toolchainVersion (pinVersion wanted)) of
  (Just r, Just w) ->
    let pad v = take 3 (v ++ repeat 0)
        (r', w') = (pad r, pad w)
        series v = if take 1 v == [0] then take 2 v else take 1 v
        tag s = case dropWhile (/= '-') s of [] -> ""; _ : t -> t
        rt = tag running
        wt = tag (pinVersion wanted)
        prerelease a b
          | null a && null b = EQ
          | null a = GT
          | null b = LT
          | otherwise = compareTags (splitTag a) (splitTag b)
        splitTag s = case break (== '.') s of (x, []) -> [x]; (x, _ : more) -> x : splitTag more
        compareTags [] [] = EQ
        compareTags [] _ = LT
        compareTags _ [] = GT
        compareTags (x:xs) (y:ys) = case identifier x y of EQ -> compareTags xs ys; other -> other
        identifier x y
          | all isDigit x && all isDigit y = compare (read x :: Integer) (read y :: Integer)
          | all isDigit x = LT
          | all isDigit y = GT
          | otherwise = compare x y
     in if isExact wanted then r' == w' && rt == wt
        else series r' == series w' && (null rt || not (null wt))
          && (r' > w' || (r' == w' && prerelease rt wt /= LT))
  _ -> False

toolchainIdentity :: String -> IO String
toolchainIdentity fallback = do
  home <- fprHome
  metadata <- tryRead (home </> "toolchain.json")
  pure (fromMaybe fallback (metadata >>= jsonField "release"))

-- ---- finding the project --------------------------------------------------

data Project = Project {pRoot :: FilePath, pManifest :: Manifest}

-- walk up from `dir`: the first fpr.toml is the project; a qos.toml met
-- first is QOS's project, which this tool does not build
discover :: FilePath -> IO (Either String FilePath)
discover dir0 = canonicalizePath dir0 >>= go
  where
    go dir = do
      own <- doesFileExist (dir </> manifestFile)
      qos <- doesFileExist (dir </> "qos.toml")
      if own then pure (Right dir)
      else if qos then pure (Left ("this is a QOS project (" ++ (dir </> "qos.toml") ++ "): build it with `qos build`; fpr projects have an " ++ manifestFile))
      else if takeDirectory dir == dir then pure (Left ("no " ++ manifestFile ++ " here or in a parent directory: give a file (fpr build prog.fpr) or make a project (fpr new NAME)"))
      else go (takeDirectory dir)

-- the project around the current directory, its manifest read, checked
-- against this toolchain; any problem ends the command with status 2
loadProject :: String -> String -> IO Project
loadProject version cmd = do
  identity <- toolchainIdentity version
  here <- getCurrentDirectory
  found <- discover here
  root <- either (usageError cmd) pure found
  text <- readFile (root </> manifestFile)
  m <- either (\why -> usageError cmd (root </> why)) pure (parseManifest text)
  let pin = mToolchain m
      asked = if isExact pin then "exactly " ++ pinVersion pin else pin ++ " (a compatible release)"
  unless (compatible identity pin) $
    usageError cmd (root </> manifestFile ++ ": the project asks for fpr " ++ asked ++ "; this is fpr " ++ identity)
  pure (Project root m)

-- "unknown option --quite", with the one spelling near it when this command
-- takes one (Diagnostic.Suggest.closestOption).
unknownOption :: String -> [String] -> String
unknownOption option spellings = "unknown option " ++ option ++ maybe "" (\x -> "." ++ didYouMean (Just x)) (closestOption option spellings)

usageError :: String -> String -> IO a
usageError cmd why = hPutStrLn stderr ("fpr " ++ cmd ++ ": " ++ why) >> exitWith (ExitFailure 2)

-- Is this build/run meant for the project?  Only when no file is named: the
-- first positional argument (skipping flags and their values, before `--`)
-- is the explicit file of the existing commands, which stay unchanged.
projectMode :: [String] -> Bool
projectMode args = "--target=qos-portable" `notElem` args && go args
  where
    go [] = True
    go ("--" : _) = True
    go (a : _ : rest) | a `elem` valued = go rest
    go (a : rest) | "-" `isPrefixOf` a = go rest
    go _ = False

-- Build.plan's flags that take the next argument as their value
valued :: [String]
valued = ["-o", "--harts", "--cc", "--with", "--cflag", "--link", "--port"]

-- ---- fpr new --------------------------------------------------------------

data Template = TCli | TService | TSol deriving (Eq, Show)

newMain :: String -> [String] -> IO ()
newMain version args = do
  (template, path) <- case parseNew TCli Nothing args of
    Right (t, Just p) -> pure (t, p)
    Right (_, Nothing) -> usageError "new" newUsage
    Left why -> usageError "new" (why ++ "\n" ++ newUsage)
  let name = takeFileName (normalise path)
  unless (validName name) $ usageError "new" ("`" ++ name ++ "`: a project name is lower-case letters, digits, - and _, starting with a letter")
  exists <- doesDirectoryExist path
  when exists $ do
    entries <- listDirectory path
    unless (null entries) $ usageError "new" (path ++ " already exists and is not empty")
  isFile <- doesFileExist path
  when isFile $ usageError "new" (path ++ " is a file")
  identity <- toolchainIdentity version
  forM_ (templateFiles identity template name) $ \(rel, body) -> do
    let f = path </> rel
    createDirectoryIfMissing True (takeDirectory f)
    writeFile f body
  putStrLn ("created " ++ name ++ " (" ++ templateName template ++ ") in " ++ path)
  putStrLn ("  cd " ++ path ++ " && fpr check && fpr test && fpr run")
  where
    parseNew t p as = case as of
      [] -> Right (t, p)
      a : rest
        | "--template=" `isPrefixOf` a -> case drop (length "--template=") a of
            "cli" -> parseNew TCli p rest
            "service" -> parseNew TService p rest
            "sol" -> parseNew TSol p rest
            other -> Left ("unknown template `" ++ other ++ "`." ++ maybe " The templates are `cli`, `service` and `sol`." (\x -> didYouMean (Just x)) (closest other ["cli", "service", "sol"]))
        | "-" `isPrefixOf` a -> Left (unknownOption a ["--template=cli", "--template=service", "--template=sol"])
        | Nothing <- p -> parseNew t (Just a) rest
        | otherwise -> Left "one project at a time"

newUsage :: String
newUsage = "usage: fpr new NAME [--template=cli|service|sol]   (NAME may be a path; its last part names the project)"

templateName :: Template -> String
templateName t = case t of TCli -> "cli"; TService -> "service"; TSol -> "sol"

-- every file a template writes, relative to the new project's root
templateFiles :: String -> Template -> String -> [(FilePath, String)]
templateFiles version template name =
  [ (manifestFile, renderManifest manifest),
    (".gitignore", "build/\n.fpr/deps/\n")
  ]
    ++ body
  where
    manifest =
      Manifest manifestFormat name "0.1.0" kind entry version "host" [] ""
    (kind, entry) = case template of
      TCli -> (Cli, "src/main.fpr")
      TService -> (Service, "src/main.fpr")
      TSol -> (SolScript, "src/main.sol")
    body = case template of
      TCli ->
        [ ( "src/main.fpr",
            unlines
              [ "# main.fpr -- " ++ name ++ "'s entry point (" ++ manifestFile ++ ": entry).",
                "#   fpr run              prints a greeting",
                "#   fpr run -- Ada       greets Ada",
                "profile base.",
                "",
                "Program = use \"std/program\".",
                "Greeting = use \"greeting\".",
                "",
                "main = case Program.args Unit of",
                "    who :: _ -> print (Greeting.greet who)",
                "  | Nil -> print (Greeting.greet \"world\")."
              ]
          ),
          ( "src/greeting.fpr",
            unlines
              [ "# greeting.fpr -- a module: no `main`; `fpr check` checks it on its own.",
                "",
                "greet : String -> String .",
                "greet who = \"hello, {who}\"."
              ]
          ),
          ( "tests/greeting.fpr",
            unlines
              [ "# A test is a program in tests/: exit status 0 passes (fpr test).",
                "Greeting = use \"../src/greeting\".",
                "Test = use \"std/test\".",
                "",
                "main = Test.run (",
                "     Test.equalString \"greets by name\" \"hello, Ada\" (Greeting.greet \"Ada\")",
                "  :: Test.that \"keeps an empty name\" (Greeting.greet \"\" == \"hello, \")",
                "  :: Nil)."
              ]
          )
        ]
      TService ->
        [ ( "src/main.fpr",
            unlines
              [ "# main.fpr -- " ++ name ++ ", an HTTP service on 127.0.0.1 (" ++ manifestFile ++ ": entry).",
                "#   fpr run              listens on port 8080",
                "#   fpr run -- 9000      listens on port 9000 (0 picks a free port)",
                "#   curl localhost:8080/health",
                "# It runs until it is stopped (Ctrl-C, or SIGTERM from a supervisor).",
                "unsafe base.",
                "",
                "Http = use \"std/http\".",
                "Tcp = use \"std/tcp\".",
                "Program = use \"std/program\".",
                "String = use \"std/string\".",
                "Routes = use \"routes\".",
                "",
                "portOf : List String -> Int .",
                "portOf args = case args of",
                "    p :: _ -> (case String.toInt p of Ok n -> n | Err _ -> 8080)",
                "  | Nil -> 8080.",
                "",
                "main = case Tcp.listen \"127.0.0.1\" (portOf (Program.args Unit)) of",
                "    Err why -> Program.fail 1 \"" ++ name ++ ": cannot listen: {why}\"",
                "  | Ok listener ->",
                "      _ = print \"" ++ name ++ " listening on 127.0.0.1:{Tcp.port listener}\";",
                "      why = Http.serve listener Routes.handle;",
                "      Program.fail 1 \"" ++ name ++ ": stopped: {why}\"."
              ]
          ),
          ( "src/routes.fpr",
            unlines
              [ "# routes.fpr -- what the service answers.  A request in, a response out,",
                "# so tests/routes.fpr checks it without opening a socket.",
                "Http = use \"std/http\".",
                "",
                "handle : { method : String, path : String, query : String, headers : List (String, String), body : String } -> { status : Int, headers : List (String, String), body : String } .",
                "handle req = case req.path of",
                "    \"/health\" -> Http.text 200 \"ok\\n\"",
                "  | \"/\" -> Http.text 200 \"hello from " ++ name ++ "\\n\"",
                "  | _ -> Http.text 404 \"no such page: {req.path}\\n\"."
              ]
          ),
          ( "tests/routes.fpr",
            unlines
              [ "# A test is a program in tests/: exit status 0 passes (fpr test).",
                "Routes = use \"../src/routes\".",
                "Test = use \"std/test\".",
                "",
                "get path = Routes.handle { method = \"GET\", path = path, query = \"\", headers = Nil, body = \"\" }.",
                "",
                "health = get \"/health\".",
                "missing = get \"/missing\".",
                "",
                "main = Test.run (",
                "     Test.equalInt \"health answers 200\" 200 health.status",
                "  :: Test.equalString \"health says ok\" \"ok\\n\" health.body",
                "  :: Test.equalInt \"an unknown path is 404\" 404 missing.status",
                "  :: Nil)."
              ]
          )
        ]
      TSol ->
        [ ( "src/main.sol",
            unlines
              [ "# main.sol -- " ++ name ++ "'s entry point (" ++ manifestFile ++ ": entry).",
                "# `fpr run` runs it on the Sol VM; no C toolchain is needed.",
                "W = use \"words\".",
                "",
                "> print (W.shout \"hello from " ++ name ++ "\")."
              ]
          ),
          ( "src/words.sol",
            unlines
              [ "# words.sol -- a module: definitions only; `fpr check` checks it on its own.",
                "shout s = \"{s}!\"."
              ]
          ),
          ( "tests/words.sol",
            unlines
              [ "# A test is a script in tests/: exit status 0 passes (fpr test).",
                "W = use \"../src/words\".",
                "Test = use \"std/test\".",
                "",
                "main = Test.run [Test.equal \"shout adds a bang\" \"hi!\" (W.shout \"hi\"),",
                "                 Test.that \"an empty shout\" (W.shout \"\" == \"!\")]."
              ]
          )
        ]

-- ---- fpr check ------------------------------------------------------------

-- The project's sources: the entry, then every .fpr/.sol under src/ and tests/.
sources :: Project -> IO [FilePath]
sources p = do
  found <- fmap concat (mapM (filesUnder (pRoot p)) ["src", "tests"])
  let entry = normalise (mEntry (pManifest p))
  pure (entry : filter (/= entry) found)

filesUnder :: FilePath -> FilePath -> IO [FilePath]
filesUnder root rel = do
  let dir = root </> rel
  e <- doesDirectoryExist dir
  if not e then pure [] else do
    names <- sort <$> listDirectory dir
    fmap concat $ forM names $ \n -> do
      let r = rel </> n
      isDir <- doesDirectoryExist (root </> r)
      if isDir then filesUnder root r
      else pure [r | takeExtension n `elem` [".fpr", ".sol"]]

-- the tests: programs directly in tests/; its subdirectories hold helpers
filesIn :: FilePath -> FilePath -> IO [FilePath]
filesIn root rel = do
  e <- doesDirectoryExist (root </> rel)
  if not e then pure [] else do
    names <- sort <$> listDirectory (root </> rel)
    fmap concat $ forM names $ \n -> do
      isFile <- doesFileExist (root </> rel </> n)
      pure [rel </> n | isFile, takeExtension n `elem` [".fpr", ".sol"]]

checkArgs :: FilePath -> IO [String]
checkArgs f = do
  home <- fprHome
  pure $
    if takeExtension f == ".sol"
      then ["sol", "--asm", f]
      else ["compile", "--system=posix", "--check-only", "--quiet", "--prelude=" ++ (home </> "core" </> "prelude.fpr"), f, "/dev/null"]

-- One file through the normal checker, no code generated: a .fpr module with
-- `fpr compile --check-only` (which needs no `main`), a .sol one with the Sol
-- compiler (`sol --asm`, its listing discarded).  Diagnostics come back as text.
-- A pass carries the run-time precondition checks the file's own code
-- gets (`precond: runtime check:` lines from the compiler), to be listed.
checkFile :: FilePath -> IO (Either String [String])
checkFile f = do
  self <- getExecutablePath
  command <- checkArgs f
  r <- try (readProcessWithExitCode self command "") :: IO (Either SomeException (ExitCode, String, String))
  pure $ case r of
    Left why -> Left (show why)
    -- warnings (refutable block lets in 0.18) ride along with the listing,
    -- so a cached pass replays them
    Right (ExitSuccess, _, err) -> Right ([drop (length tag) l | l <- lines err, tag `isPrefixOf` l] ++ [l | l <- lines err, "warning: " `isPrefixOf` l])
    Right (_, _, err) -> Left (trim err)
  where tag = "precond: runtime check: "

checkMain :: String -> [String] -> IO ()
checkMain version args0 = do
  let fresh = "--fresh" `elem` args0
      usage = "usage: fpr check [--fresh] [--feature=NAME=true|false] [FILE...]   (no FILE: the project's entry, src/ and tests/)"
  (overrides, args) <- either (\why -> usageError "check" (why ++ "\n" ++ usage)) pure (takeFeatures (filter (/= "--fresh") args0))
  case [a | a <- args, "-" `isPrefixOf` a] of
    [] -> pure ()
    a : _ -> usageError "check" (unknownOption a ["--fresh", "--feature="] ++ "\n" ++ usage)
  when (not (null args) && not (null overrides)) $
    usageError "check" ("--feature selects a project's features; it does not apply to named files\n" ++ usage)
  if not (null args)
    then do
      results <- checkInOrder fresh args
      listChecks results
      finish (length args) [(f, why) | (f, Left why) <- results]
    else do
      p <- loadProject version "check"
      setCurrentDirectory (pRoot p)
      applyProject version "check" (pRoot p) overrides
      let m = pManifest p
      entryExists <- doesFileExist (mEntry m)
      unless entryExists $ usageError "check" (manifestFile ++ ": the entry " ++ mEntry m ++ " does not exist")
      files <- sources p
      results <- checkInOrder fresh files
      listChecks results
      entryProblems <- entryHasMain m [f | (f, Right _) <- results]
      depProblems <- dependencyProblems p
      finish (length files) ([(f, why) | (f, Left why) <- results] ++ entryProblems ++ depProblems)
  where
    -- an unproved precondition compiles to a run-time check; say where
    listChecks results = do
      forM_ [(f, cs) | (f, Right cs0) <- results, let cs = filter (not . isWarning) cs0, not (null cs)] $ \(f, cs) ->
        putStrLn ("fpr check: " ++ f ++ ": " ++ plural (length cs) "run-time precondition check" ++ "\n" ++ indent (unlines cs))
      forM_ [(f, ws) | (f, Right cs) <- results, let ws = filter isWarning cs, not (null ws)] $ \(f, ws) ->
        hPutStrLn stderr ("fpr check: " ++ f ++ ": " ++ plural (length ws) "warning" ++ "\n" ++ indent (unlines ws))
    isWarning = ("warning: " `isPrefixOf`)
    finish n failed = do
      forM_ failed $ \(f, why) -> hPutStrLn stderr ("fpr check: " ++ f ++ "\n" ++ indent why)
      if null failed
        then putStrLn ("fpr check: " ++ plural n "file" ++ " ok")
        else do
          let skipped = length [() | (_, why) <- failed, "not checked:" `isPrefixOf` why]
          hPutStrLn stderr ("fpr check: " ++ plural (length failed - skipped) "problem" ++ (if skipped > 0 then ", " ++ show skipped ++ " not checked" else "") ++ " (" ++ plural n "file" ++ ")")
          exitWith (ExitFailure 1)

-- Check imports before importers: a file importing a project file that
-- failed is not checked again (its diagnostics would be the import's, once
-- per importer), it is reported as depending on that failure.  Files whose
-- imports are settled are checked at the same time, one compiler per core.
checkInOrder :: Bool -> [FilePath] -> IO [(FilePath, Either String [String])]
checkInOrder fresh files = do
  deps <- forM files $ \f -> (,) f <$> localImports files f
  -- a depth-first order, imports first; a file waits only on imports that
  -- come before it, so an import cycle cannot deadlock
  let order = foldl (visit []) [] files
      visit seen acc f
        | f `elem` acc || f `elem` seen = acc
        | otherwise = f : foldl (visit (f : seen)) acc (fromMaybe [] (lookup f deps))
      position = M.fromList (zip (reverse order) [0 :: Int ..])
  cores <- Build.onlineCores
  slots <- newQSem (max 1 cores)
  results <- M.fromList <$> forM files (\f -> (,) f <$> newEmptyMVar)
  forM_ (reverse order) $ \f -> forkIO $ do
    let earlier = [d | d <- fromMaybe [] (lookup f deps), M.lookup d position < M.lookup f position]
    settled <- mapM (\d -> (,) d <$> readMVar (results M.! d)) earlier
    r <- case [d | (d, Left _) <- settled] of
      [] -> do
        attempt <- try (bracket_ (waitQSem slots) (signalQSem slots) (checkCached fresh f)) :: IO (Either SomeException (Either String [String]))
        pure (either (Left . show) id attempt)
      bad -> pure (Left ("not checked: it imports " ++ intercalate ", " bad ++ ", which failed"))
    putMVar (results M.! f) r
  forM files $ \f -> (,) f <$> readMVar (results M.! f)

-- A .fpr file that passed with exactly these inputs (Build.checkKey) is not
-- checked again; --fresh checks it anyway.  Only passes are remembered.
checkCached :: Bool -> FilePath -> IO (Either String [String])
checkCached fresh f
  | takeExtension f == ".sol" = checkFile f
  | otherwise = do
      args <- checkArgs f
      key <- Build.checkKey args f
      cache <- getXdgDirectory XdgCache "fpr"
      let marker = cache </> "check" </> key
      seen <- if fresh then pure False else doesFileExist marker
      -- the marker keeps the pass's check listing (after the file name)
      if seen then Right . drop 1 . lines <$> readFile' marker else do
        r <- checkFile f
        case r of
          Right cs -> do
            createDirectoryIfMissing True (takeDirectory marker)
            writeFile marker (unlines (f : cs))
          Left _ -> pure ()
        pure r

-- the project files a file `use`s, resolved beside it as the compilers do
localImports :: [FilePath] -> FilePath -> IO [FilePath]
localImports files f = do
  text <- readFile f
  let names = [takeWhile (/= '"') r | l <- lines text, take 1 (trim l) /= "#", Just r <- [after "use \"" l]]
  pure [c | n <- names, let base = collapse (takeDirectory f </> takeWhile (/= '#') n),
            c <- take 1 [x | x <- [base, base ++ takeExtension f], x `elem` files]]
  where
    -- "tests/../src/x" is "src/x" (normalise keeps the ..)
    collapse = joinPath . reverse . foldl step [] . splitDirectories
    step acc "." = acc
    step (a : acc) ".." | a /= ".." = acc
    step acc d = d : acc
    after pat l
      | null l = Nothing
      | pat `isPrefixOf` l = Just (drop (length pat) l)
      | otherwise = after pat (drop 1 l)

-- A module needs no `main`; the native entry point is the one file that does.
entryHasMain :: Manifest -> [FilePath] -> IO [(FilePath, String)]
entryHasMain m checked
  | mKind m == SolScript || mEntry m `notElem` checked = pure []
  | otherwise = do
      tops <- stripPosTops <$> Compile.parseFile (mEntry m)
      pure [(mEntry m, "the entry point has no `main` (a program starts at main)") | null [() | TBind "main" _ _ _ <- tops]]

-- Each [dependencies] identity must be present in the project's store: the
-- source blob .fpr/store/b3-HASH.fpr, and, where .fpr/versions.db binds the
-- name and version, that same hash.
dependencyProblems :: Project -> IO [(FilePath, String)]
dependencyProblems p = fmap concat $ forM (mDeps (pManifest p)) $ \(name, ident) -> do
  let (v, h) = fmap (drop 1) (break (== '#') ident)
      blob = ".fpr" </> "store" </> storeBlobName (maybe h id (readModuleHash h))
  have <- doesFileExist blob
  dbOk <- doesFileExist (".fpr" </> "versions.db")
  bindings <- if dbOk then map words . lines <$> readFile (".fpr" </> "versions.db") else pure []
  let clash = [h' | [n', v', h'] <- bindings, n' == name, v' == v, h' /= h]
  pure $
    [(manifestFile, "dependency " ++ name ++ " " ++ ident ++ ": no " ++ blob ++ " (fpr pull " ++ name ++ "." ++ v ++ ")") | not have]
      ++ [(manifestFile, "dependency " ++ name ++ " " ++ ident ++ ": .fpr/versions.db binds " ++ name ++ "." ++ v ++ " to " ++ c) | c <- take 1 clash]

-- ---- fpr build / fpr run in a project ----------------------------------------

buildMain :: String -> [String] -> IO ()
buildMain version args0 = do
  (overrides, args) <- either (usageError "build") pure (takeFeatures args0)
  p <- loadProject version "build"
  let m = pManifest p
  when (mKind m == SolScript) $
    usageError "build" "a sol project runs on the VM and is not built into an executable: `fpr check` checks it, `fpr run` runs it"
  let release = "--release" `elem` args
      out = pRoot p </> "build" </> (if release then "release" else "") </> mName m
  flags <- absoluteFlags args
  setCurrentDirectory (pRoot p)
  applyProject version "build" (pRoot p) overrides
  createDirectoryIfMissing True (takeDirectory out)
  Build.buildMain ([mEntry m, "-o", out] ++ targetFlag m flags ++ flags)

runMain :: String -> [String] -> IO ()
runMain version args = do
  p <- loadProject version "run"
  let m = pManifest p
      (flags0, rest) = break (== "--") args
  (overrides, flags) <- either (usageError "run") pure (takeFeatures flags0)
  when (mTarget m /= "host" && not (any ("--target=" `isPrefixOf`) flags)) $
    usageError "run" ("the project targets " ++ mTarget m ++ ", which does not run here: `fpr build` builds it")
  -- the project's roots and aliases are for the build: the program is started
  -- in the environment `fpr run` itself was given
  callerEnv <- getEnvironment
  applyProject version "run" (pRoot p) overrides
  -- the program keeps the caller's working directory; it is compiled in the
  -- root, where a pinned use finds .fpr/store
  Build.runMainIn (Just (pRoot p)) (Just callerEnv) (flags ++ [pRoot p </> mEntry m] ++ drop 1 rest)

-- the manifest's target unless the command line names one
targetFlag :: Manifest -> [String] -> [String]
targetFlag m flags
  | mTarget m == "host" || any ("--target=" `isPrefixOf`) flags = []
  | otherwise = ["--target=" ++ mTarget m]

-- paths given to the build are the caller's; the build itself runs in the root
absoluteFlags :: [String] -> IO [String]
absoluteFlags as = case as of
  f : v : rest | f `elem` ["-o", "--with"] -> do
    v' <- makeAbsolute v
    ((f : [v']) ++) <$> absoluteFlags rest
  f : v : rest | f `elem` valued -> ([f, v] ++) <$> absoluteFlags rest
  a : rest -> (a :) <$> absoluteFlags rest
  [] -> pure []

-- ---- fpr test -------------------------------------------------------------

-- A test is a program under tests/: a .fpr program built and run like
-- `fpr run`, or a .sol script run on the VM.  It passes when it exits 0;
-- anything else (a non-zero status, a trap, a refusal by the checker) fails
-- it.  Tests run one at a time, in the project root, in name order; only
-- files directly in tests/ are tests, so a subdirectory can hold helpers.
testMain :: String -> [String] -> IO ()
testMain version args = do
  let verbose = "-v" `elem` args
      usage = "usage: fpr test [-v] [--feature=NAME=true|false] [FILE...]   (no FILE: every .fpr and .sol under tests/)"
  (overrides, named) <- either (\why -> usageError "test" (why ++ "\n" ++ usage)) pure (takeFeatures (filter (/= "-v") args))
  case [a | a <- named, "-" `isPrefixOf` a] of
    [] -> pure ()
    a : _ -> usageError "test" (unknownOption a ["-v", "--feature="] ++ "\n" ++ usage)
  when (not (null named) && not (null overrides)) $
    usageError "test" ("--feature selects a project's features; it does not apply to named files\n" ++ usage)
  files <-
    if not (null named) then pure named else do
      p <- loadProject version "test"
      setCurrentDirectory (pRoot p)
      -- the tests see the modules `fpr check` checked them against: the
      -- project's roots and aliases, inherited by each `fpr run`
      applyProject version "test" (pRoot p) overrides
      filesIn (pRoot p) "tests"
  when (null files) $ do
    putStrLn "fpr test: no tests (a test is a .fpr or .sol program under tests/)"
    exitWith ExitSuccess
  self <- getExecutablePath
  results <- forM files $ \f -> do
    let command = if takeExtension f == ".sol" then ["sol", f] else ["run", f]
    start <- getCurrentTime
    r <- try (readCreateProcessWithExitCode (proc self command) "") :: IO (Either SomeException (ExitCode, String, String))
    end <- getCurrentTime
    let secs = showFFloat (Just 2) (realToFrac (diffUTCTime end start) :: Double) "" ++ " s"
        (ok, status, said) = case r of
          Right (ExitSuccess, o, e) -> (True, "", o ++ e)
          Right (ExitFailure c, o, e) -> (False, "exit " ++ show c, o ++ e)
          Left why -> (False, "could not run", show why)
    putStrLn ((if ok then "PASS " else "FAIL ") ++ f ++ " (" ++ (if ok then secs else status ++ ", " ++ secs) ++ ")")
    when (not ok || verbose) $ unless (null (trim said)) $ putStrLn (indent (trim said))
    hFlush stdout
    pure ok
  let failed = length (filter not results)
  putStrLn ("fpr test: " ++ show (length results - failed) ++ " passed, " ++ show failed ++ " failed")
  when (failed > 0) $ exitWith (ExitFailure 1)

-- ---- fpr doctor -----------------------------------------------------------

-- What this toolchain is, what native builds will use, and where it keeps
-- things.  Exit 0 when native builds should work; 1 when something they need
-- is missing (Sol needs none of the C tools).
doctorMain :: String -> [String] -> IO ()
doctorMain version args = do
  unless (null args) $ usageError "doctor" "usage: fpr doctor"
  self <- getExecutablePath
  real <- either (const self) id <$> (try (canonicalizePath self) :: IO (Either SomeException FilePath))
  home <- fprHome
  envHome <- lookupEnv "FPR_HOME"
  problems <- newProblems
  section "toolchain"
  identity <- toolchainIdentity version
  row "fpr" identity
  row "executable" real
  row "home" (home ++ (if isJust envHome then "  (FPR_HOME)" else ""))
  missing <- filterM' (fmap not . doesPathExist') [home </> "core" </> "builtin.fpr", home </> "core" </> "prelude.fpr", home </> "std", home </> "sol" </> "lib", home </> "runtime", home </> "machine" </> "posix", home </> "machine" </> "unix"]
  if null missing then row "files" "core, std, sol/lib, runtime, machine: present"
  else problem problems "files" ("missing " ++ unwords (map (makeRelative home) missing))
  meta <- tryRead (home </> "toolchain.json")
  row "install" $ case meta of
    Just t -> "installed SDK (toolchain.json" ++ maybe "" (", revision " ++) (jsonField "sourceRevision" t) ++ maybe "" (", release " ++) (jsonField "release" t) ++ ")"
    Nothing -> "a checkout or unpackaged build (no toolchain.json)"
  section "native builds (Sol needs none of these)"
  configured <- Options.readCompilerOptions
  let cc = fromMaybe "cc" (Options.driverCC (Options.driverOptions configured))
  isMac <- pure (System.Info.os == "darwin")
  developer <- if isMac then firstLine "xcode-select" ["-p"] else pure Nothing
  when isMac $ case developer of
    Just d -> row "developer" (d ++ (if "CommandLineTools" `isSuffixOf` d then "  (Command Line Tools)" else "  (Xcode)"))
    Nothing -> do
      tool <- findExecutable "xcode-select"
      problem problems "developer" (if isJust tool then "no Xcode or Command Line Tools: xcode-select --install" else "xcode-select is not on PATH")
  ccPath <- findExecutable cc
  -- on a Mac without developer tools /usr/bin/cc only offers to install them
  ccVersion <- if isMac && developer == Nothing then pure Nothing else maybe (pure Nothing) (\c -> firstLine c ["--version"]) ccPath
  case (ccPath, ccVersion) of
    (Just c, Just v) -> row "C compiler" (cc ++ " -> " ++ c ++ ": " ++ v)
    (Just c, Nothing) -> problem problems "C compiler" (cc ++ " -> " ++ c ++ " does not run")
    (Nothing, _) -> problem problems "C compiler" (cc ++ " is not on PATH" ++ (if isMac then " (xcode-select --install)" else " (install a C compiler, e.g. gcc or clang)"))
  if isMac
    then do
      sdk <- if developer == Nothing then pure Nothing else firstLine "xcrun" ["--show-sdk-path"]
      case sdk of
        Just s -> row "SDK" s
        Nothing -> problem problems "SDK" "xcrun --show-sdk-path found no macOS SDK"
    else row "SDK" "the C compiler's own headers and libc"
  section "caches and state"
  fprCache <- getXdgDirectory XdgCache "fpr"
  row "fpr cache" (fprCache ++ "  (build, run, rt, unit-obj)")
  BuildCache.report
  solCache <- Sol.Cache.cacheDirectory
  row "sol cache" solCache
  solState <- Sol.Txn.stateDirectoryPath
  row "sol state" (solState ++ "  (recovery journals)")
  section "project"
  here <- getCurrentDirectory
  found <- discover here
  case found of
    Left why -> row "project" why
    Right root -> do
      text <- readFile (root </> manifestFile)
      case parseManifest text of
        Left why -> problem problems "manifest" (root </> why)
        Right m -> do
          row "manifest" (root </> manifestFile)
          row "project" (mName m ++ " " ++ mVersion m ++ " (" ++ kindName (mKind m) ++ "), entry " ++ mEntry m ++ ", target " ++ mTarget m)
          if compatible identity (mToolchain m)
            then row "toolchain" ("asks for " ++ mToolchain m ++ ": compatible")
            else problem problems "toolchain" ("asks for " ++ mToolchain m ++ "; this is " ++ identity)
  n <- countProblems problems
  if n == 0 then putStrLn "\nno problems found" else hPutStrLn stderr ("\n" ++ plural n "problem" ++ " found") >> exitWith (ExitFailure 1)
  where
    section s = putStrLn ("\n" ++ s)
    row k v = putStrLn ("  " ++ pad 12 k ++ " " ++ v)
    pad n s = s ++ replicate (n - length s) ' '
    problem ref k v = row k ("PROBLEM: " ++ v) >> addProblem ref
    filterM' f = fmap concat . mapM (\x -> f x >>= \b -> pure [x | b])
    doesPathExist' f = (||) <$> doesFileExist f <*> doesDirectoryExist f

newtype Problems = Problems (IORefInt)

type IORefInt = Data.IORef.IORef Int

newProblems :: IO Problems
newProblems = Problems <$> Data.IORef.newIORef 0

addProblem :: Problems -> IO ()
addProblem (Problems r) = Data.IORef.modifyIORef' r (+ 1)

countProblems :: Problems -> IO Int
countProblems (Problems r) = Data.IORef.readIORef r

-- the first line a tool prints, if it runs and succeeds
firstLine :: String -> [String] -> IO (Maybe String)
firstLine cmd as = do
  r <- try (readProcessWithExitCode cmd as "") :: IO (Either SomeException (ExitCode, String, String))
  pure $ case r of
    Right (ExitSuccess, out, _) | (l : _) <- lines out, not (null (trim l)) -> Just (trim l)
    _ -> Nothing

tryRead :: FilePath -> IO (Maybe String)
tryRead f = do
  e <- doesFileExist f
  if e then Just <$> readFile f else pure Nothing

-- a top-level "key": "string" of a small JSON file, enough for toolchain.json
jsonField :: String -> String -> Maybe String
jsonField key t = case breakOn ("\"" ++ key ++ "\"") t of
  Nothing -> Nothing
  Just rest -> case dropWhile (\c -> isSpace c || c == ':') rest of
    '"' : v -> Just (takeWhile (/= '"') v)
    _ -> Nothing
  where
    breakOn pat s
      | null s = Nothing
      | pat `isPrefixOf` s = Just (drop (length pat) s)
      | otherwise = breakOn pat (drop 1 s)

-- ---- resolved project description (CLI + LSP) ------------------------------
-- Machine-readable resolved project description shared by CLI builds and the
-- LSP (docs/2026-12-19-EXTBASE-AND-FPRPKG.md). Read-only: never executes
-- arbitrary build scripts on file open.

data ManifestExtras = ManifestExtras
  { meFeatures :: [(String, Bool)],
    meRoots :: [FilePath],
    meGenerated :: [FilePath],
    meFeatureRoots :: [(String, [FilePath])],
    meAliases :: [(String, String)],
    meProviders :: [(String, String)],
    meMetadata :: [(String, String)]
  }
  deriving (Eq, Show)

emptyExtras :: ManifestExtras
emptyExtras = ManifestExtras [] [] [] [] [] [] []

parseManifestExtras :: String -> Either String ManifestExtras
parseManifestExtras text = parseToml text >>= parseExtrasFromKvs

parseExtrasFromKvs :: [((String, String), (Int, Value))] -> Either String ManifestExtras
parseExtrasFromKvs kvs = do
  let relPath n p =
        if isRelative p && ".." `notElem` splitDirectories p && not (null p)
          then Right p
          else Left (manifestFile ++ ":" ++ show n ++ ": path `" ++ p ++ "` must be a relative path inside the project")
      strList sec k = case lookup (sec, k) kvs of
        Nothing -> Right []
        Just (n, VList xs) -> mapM (relPath n) xs
        Just (n, _) -> Left (manifestFile ++ ":" ++ show n ++ ": `" ++ k ++ "` in [" ++ sec ++ "] is a list of quoted relative paths")
  roots <- strList "paths" "roots"
  generated <- strList "paths" "generated"
  features <- forM [(k, v) | (("features", k), v) <- kvs] $ \(k, (n, v)) -> case v of
    VBool b -> Right (k, b)
    _ -> Left (manifestFile ++ ":" ++ show n ++ ": feature `" ++ k ++ "` in [features] must be true or false")
  featureRoots <- forM [(k, v) | (("feature_roots", k), v) <- kvs] $ \(k, (n, v)) -> case v of
    VList xs -> (,) k <$> mapM (relPath n) xs
    _ -> Left (manifestFile ++ ":" ++ show n ++ ": `" ++ k ++ "` in [feature_roots] is a list of quoted relative paths")
  -- an alias names a module file or folder inside the project, or a module by
  -- its `use` name (`ui = "std/ui"`); the alias itself is one `use` segment,
  -- and never one of the toolchain's own roots, which the resolver looks in
  -- first (Home.inAliases)
  aliases <- forM [(k, v) | (("aliases", k), v) <- kvs] $ \(k, (n, v)) -> case v of
    VStr s
      | '/' `elem` k || k `elem` [".", ".."] || reservedPackage k ->
          Left (manifestFile ++ ":" ++ show n ++ ": alias `" ++ k ++ "` in [aliases] cannot be used: an alias is one name with no `/`, and not std, core, sol, runtime or machine")
      | not (null s) -> (,) k <$> relPath n s
    _ -> Left (manifestFile ++ ":" ++ show n ++ ": alias `" ++ k ++ "` in [aliases] must be a quoted relative path inside the project, or a module name such as \"std/ui\"")
  providers <- forM [(k, v) | (("providers", k), v) <- kvs] $ \(k, (n, v)) -> case v of
    VStr s | not (null s) -> Right (k, s)
    _ -> Left (manifestFile ++ ":" ++ show n ++ ": provider `" ++ k ++ "` in [providers] must be a non-empty quoted string")
  let showVal v = case v of
        VStr s -> s
        VInt i -> show i
        VBool b -> if b then "true" else "false"
        VList xs -> intercalate "," xs
      metadata = [(k, showVal v) | (("metadata", k), (_, v)) <- kvs]
  Right (ManifestExtras features roots generated featureRoots aliases providers metadata)

data ProjectDescription = ProjectDescription
  { pdSchemaVersion :: Int,
    pdRoot :: FilePath,
    pdManifestPath :: FilePath,
    pdManifest :: Manifest,
    pdExtras :: ManifestExtras,
    pdProfileLang :: String,
    pdProfileFeatures :: [String],
    pdProfileIdentity :: String,
    pdCompiler :: FilePath,
    pdToolchainVersion :: String,
    pdToolchainCompatible :: Bool,
    pdModuleHome :: FilePath,
    pdSystem :: String,
    pdRoots :: [FilePath],
    pdExtraRoots :: [FilePath],
    pdAliases :: [(String, String)], -- fpr.toml [aliases] as written, and the installed packages' entries
    pdModuleAliases :: [(String, String)], -- [aliases] resolved, as FPR_ALIASES carries them: a project path made absolute, or a module name
    pdGenerated :: [(FilePath, FilePath, Bool)],
    pdFeatures :: [(String, Bool)],
    pdFlags :: [String],
    pdInputs :: [FilePath],
    pdDiagnostics :: [(String, String, String, FilePath)]
  }
  deriving (Eq, Show)

projectDescriptionSchemaVersion :: Int
projectDescriptionSchemaVersion = 1

parseFeatureOverride :: String -> Either String (String, Bool)
parseFeatureOverride s = case break (== '=') s of
  (k, '=' : v) | not (null k) -> case v of
    "true" -> Right (k, True)
    "false" -> Right (k, False)
    _ -> Left ("feature override `" ++ s ++ "` must be NAME=true or NAME=false")
  _ -> Left ("feature override `" ++ s ++ "` must be NAME=true or NAME=false")

resolveInstalledDeps :: FilePath -> IO [(String, String)]
resolveInstalledDeps root = do
  let depsDir = root </> ".fpr" </> "deps"
  exists <- doesDirectoryExist depsDir
  if not exists then pure [] else do
    names <- sort <$> listDirectory depsDir
    fmap concat $ forM names $ \pkg -> do
      let pkgDir = depsDir </> pkg
      isDir <- doesDirectoryExist pkgDir
      if not isDir then pure [] else do
        marker <- tryRead (pkgDir </> ".fpr-entry")
        let entry = fromMaybe pkg (fmap trim marker)
        pure [(pkg, pkgDir </> entry)]

describeProject :: String -> FilePath -> [(String, Bool)] -> IO (Either String ProjectDescription)
describeProject version dir0 overrides = do
  found <- discover dir0
  case found of
    Left why -> pure (Left why)
    Right root -> do
      let manifestPath = root </> manifestFile
      text <- readFile manifestPath
      case (parseManifest text, parseManifestExtras text) of
        (Left why, _) -> pure (Left (root </> why))
        (_, Left why) -> pure (Left (root </> why))
        (Right _, Right extras)
          | k : _ <- nub [k | (k, _) <- overrides, isNothing (lookup k (meFeatures extras))] ->
              pure (Left ("--feature=" ++ k ++ ": " ++ manifestPath ++ " declares no feature `" ++ k ++ "`"
                ++ (if null (meFeatures extras) then " (it has no [features])" else " (its [features]: " ++ intercalate ", " (map fst (meFeatures extras)) ++ ")")))
        (Right m, Right extras) -> do
          self <- getExecutablePath
          compiler <- either (const self) id <$> (try (canonicalizePath self) :: IO (Either SomeException FilePath))
          identity <- toolchainIdentity version
          home <- fprHome
          let compat = compatible identity (mToolchain m)
              (profLang, profFeats) =
                if null (mProfile m)
                  then (if mKind m == SolScript then "sol" else "base", [])
                  else either (const ("base", [])) id (parseProfileString (mProfile m))
              profId = "fpr-profile:v1:" ++ profLang ++ (if null profFeats then "" else ":" ++ intercalate "+" (sort profFeats))
              mergedFeatures = M.toList (M.union (M.fromList overrides) (M.fromList (meFeatures extras)))
              enabledFeatures = [k | (k, True) <- mergedFeatures]
              activeFeatureRoots = concat [rs | (k, rs) <- meFeatureRoots extras, k `elem` enabledFeatures]
              absOf rel = normalise (root </> rel)
          genEntries <- forM (meGenerated extras) $ \rel -> do
            let p = absOf rel
            ex <- doesDirectoryExist p
            pure (rel, p, ex)
          let existingGenRoots = [p | (_, p, True) <- genEntries]
              extraRoots = nub (map absOf activeFeatureRoots ++ map absOf (meRoots extras) ++ existingGenRoots)
          srcExists <- doesDirectoryExist (root </> "src")
          envPath <- fromMaybe "" <$> lookupEnv "FPR_PATH"
          let envRoots = filter (not . null) (splitOnSep searchPathSeparator envPath)
              allRoots = nub (extraRoots ++ [root </> "src" | srcExists] ++ envRoots ++ [home])
          installedAliases <- resolveInstalledDeps root
          -- an alias that names a file or folder of the project is that path;
          -- any other is a module name for the usual search
          moduleAliases <- forM (meAliases extras) $ \(k, v) -> do
            inProject <- (||) <$> doesDirectoryExist (absOf v) <*> anyM doesFileExist [absOf v, absOf v ++ ".fpr", absOf v ++ ".sol"]
            pure (k, if inProject then absOf v else v)
          let allAliases = meAliases extras ++ [(k, v) | (k, v) <- installedAliases, isNothing (lookup k (meAliases extras))]
              -- every native target is the posix system; a cross target also
              -- names the machine the compiler checks and generates for
              sys = if mKind m == SolScript then "sol" else "posix"
              flags = if mKind m == SolScript then ["--target=bytecode"] else ("--system=" ++ sys) : [f | Just f <- [compileTargetFlag (mTarget m)]]
          lockExists <- doesFileExist (root </> "fpr.lock")
          versionsExists <- doesFileExist (root </> ".fpr" </> "versions.db")
          let inputs = [manifestPath] ++ [root </> "fpr.lock" | lockExists] ++ [root </> ".fpr" </> "versions.db" | versionsExists]
              toolchainDiags =
                [("unsupported-toolchain", "error", "project asks for fpr " ++ mToolchain m ++ ", but running fpr " ++ identity, manifestPath) | not compat]
              genDiags =
                [("missing-generator", "warning", "declared generated path `" ++ rel ++ "` does not exist (run the project generator or build step)", manifestPath) | (rel, _, False) <- genEntries]
              unknownFeatDiags =
                [("unknown-feature-root", "warning", "[feature_roots] references undeclared feature `" ++ k ++ "`", manifestPath) | (k, _) <- meFeatureRoots extras, isNothing (lookup k (meFeatures extras))]
              diags = toolchainDiags ++ genDiags ++ unknownFeatDiags
          pure (Right (ProjectDescription projectDescriptionSchemaVersion root manifestPath m extras profLang profFeats profId compiler identity compat home sys allRoots extraRoots allAliases moduleAliases genEntries mergedFeatures flags inputs diags))

anyM :: (a -> IO Bool) -> [a] -> IO Bool
anyM _ [] = pure False
anyM f (x : xs) = f x >>= \b -> if b then pure True else anyM f xs

splitOnSep :: Char -> String -> [String]
splitOnSep sep s = case break (== sep) s of
  (a, _ : rest) -> a : splitOnSep sep rest
  (a, []) -> [a]

-- The `fpr compile --target` of a manifest target: the one table Build.hs
-- applies to its own --target names.
compileTargetFlag :: String -> Maybe String
compileTargetFlag t = case t of
  "linux-aarch64" -> Just "--target=a64"
  "linux-riscv64" -> Just "--target=rv64"
  "linux-x86_64" -> Just "--target=x64"
  "macos-x86_64" -> Just "--target=x64mac"
  _ -> Nothing

-- `--feature=NAME=true|false`, taken out of a project command's arguments.
takeFeatures :: [String] -> Either String ([(String, Bool)], [String])
takeFeatures as = case as of
  [] -> Right ([], [])
  a : rest
    | "--feature=" `isPrefixOf` a -> do
        ov <- parseFeatureOverride (drop (length "--feature=") a)
        (ovs, others) <- takeFeatures rest
        Right (ov : ovs, others)
    | otherwise -> fmap (a :) <$> takeFeatures rest

-- The project as check, build and run see it: the description's module roots
-- and aliases, set for this process.  A manifest the description refuses (a
-- bad [features] value, an undeclared --feature) ends the command.
applyProject :: String -> String -> FilePath -> [(String, Bool)] -> IO ()
applyProject version cmd root overrides =
  describeProject version root overrides >>= either (usageError cmd) applyProjectPaths

-- Apply the project's resolved extra roots (including enabled feature_roots and
-- existing generated paths) to FPR_PATH, and its module aliases to FPR_ALIASES
-- (Home.inAliases), so CLI check/build/run match the LSP.
applyProjectPaths :: ProjectDescription -> IO ()
applyProjectPaths pd = do
  unless (null (pdExtraRoots pd)) $ do
    existing <- fromMaybe "" <$> lookupEnv "FPR_PATH"
    let current = filter (not . null) (splitOnSep searchPathSeparator existing)
    setEnv "FPR_PATH" (intercalate [searchPathSeparator] (nub (pdExtraRoots pd ++ current)))
  unless (null (pdModuleAliases pd)) $ do
    existing <- fromMaybe "" <$> lookupEnv "FPR_ALIASES"
    let current = filter (not . null) (splitOnSep searchPathSeparator existing)
    setEnv "FPR_ALIASES" (intercalate [searchPathSeparator] ([k ++ "=" ++ v | (k, v) <- pdModuleAliases pd] ++ current))

jsonEscape :: String -> String
jsonEscape s = "\"" ++ concatMap esc s ++ "\""
  where
    esc '"' = "\\\""
    esc '\\' = "\\\\"
    esc '\n' = "\\n"
    esc '\r' = "\\r"
    esc '\t' = "\\t"
    esc c
      | isControl c && ord c < 0x20 = "\\u" ++ replicate (4 - length h) '0' ++ h
      | otherwise = [c]
      where h = showHex (ord c) ""

jsonBool :: Bool -> String
jsonBool b = if b then "true" else "false"

jsonList :: [String] -> String
jsonList xs = "[" ++ intercalate ", " xs ++ "]"

jsonObj :: [(String, String)] -> String
jsonObj kvs = "{" ++ intercalate ", " [jsonEscape k ++ ": " ++ v | (k, v) <- kvs] ++ "}"

renderProjectDescriptionJson :: ProjectDescription -> String
renderProjectDescriptionJson pd =
  let m = pdManifest pd
      e = pdExtras pd
      genObj (rel, absP, ex) = jsonObj [("relative", jsonEscape rel), ("path", jsonEscape absP), ("exists", jsonBool ex)]
      diagObj (code, sev, msg, f) = jsonObj [("code", jsonEscape code), ("severity", jsonEscape sev), ("message", jsonEscape msg), ("file", jsonEscape f)]
   in jsonObj
        [ ("schemaVersion", show (pdSchemaVersion pd)),
          ("project", jsonObj
            [ ("name", jsonEscape (mName m)),
              ("version", jsonEscape (mVersion m)),
              ("kind", jsonEscape (kindName (mKind m))),
              ("root", jsonEscape (pdRoot pd)),
              ("manifest", jsonEscape (pdManifestPath pd)),
              ("entry", jsonEscape (mEntry m))
            ]),
          ("profile", jsonObj
            [ ("declared", jsonEscape (mProfile m)),
              ("language", jsonEscape (pdProfileLang pd)),
              ("features", jsonList (map jsonEscape (pdProfileFeatures pd))),
              ("identity", jsonEscape (pdProfileIdentity pd))
            ]),
          ("toolchain", jsonObj
            [ ("compiler", jsonEscape (pdCompiler pd)),
              ("version", jsonEscape (pdToolchainVersion pd)),
              ("required", jsonEscape (mToolchain m)),
              ("compatible", jsonBool (pdToolchainCompatible pd)),
              ("moduleHome", jsonEscape (pdModuleHome pd))
            ]),
          ("target", jsonObj
            [ ("name", jsonEscape (mTarget m)),
              ("system", jsonEscape (pdSystem pd))
            ]),
          ("roots", jsonList (map jsonEscape (pdRoots pd))),
          ("extraRoots", jsonList (map jsonEscape (pdExtraRoots pd))),
          ("aliases", jsonObj [(k, jsonEscape v) | (k, v) <- pdAliases pd]),
          ("moduleAliases", jsonObj [(k, jsonEscape v) | (k, v) <- pdModuleAliases pd]),
          ("generatedPaths", jsonList (map genObj (pdGenerated pd))),
          ("features", jsonObj [(k, jsonBool b) | (k, b) <- pdFeatures pd]),
          ("providers", jsonObj [(k, jsonEscape v) | (k, v) <- meProviders e]),
          ("metadata", jsonObj [(k, jsonEscape v) | (k, v) <- meMetadata e]),
          ("flags", jsonList (map jsonEscape (pdFlags pd))),
          ("inputs", jsonList (map jsonEscape (pdInputs pd))),
          ("diagnostics", jsonList (map diagObj (pdDiagnostics pd)))
        ]

describeMain :: String -> [String] -> IO ()
describeMain version args = do
  (asJson, writeOut, overrides) <- case parseDescribe False False [] args of
    Right x -> pure x
    Left why -> usageError "describe" (why ++ "\nusage: fpr describe [--json] [--write] [--feature=NAME=true|false]")
  here <- getCurrentDirectory
  res <- describeProject version here overrides
  pd <- either (usageError "describe") pure res
  let payload = renderProjectDescriptionJson pd
  when writeOut $ do
    let outPath = pdRoot pd </> ".fpr" </> "project-description.json"
    createDirectoryIfMissing True (takeDirectory outPath)
    -- written whole beside it and renamed: an editor never reads half a file
    writeFile (outPath ++ ".tmp") (payload ++ "\n")
    renameFile (outPath ++ ".tmp") outPath
  if asJson
    then putStrLn payload
    else do
      let m = pdManifest pd
      putStrLn (mName m ++ " " ++ mVersion m ++ " (" ++ kindName (mKind m) ++ ")")
      putStrLn ("  profile:  " ++ pdProfileIdentity pd)
      putStrLn ("  target:   " ++ mTarget m ++ " (" ++ pdSystem pd ++ ")")
      putStrLn ("  compiler: " ++ pdToolchainVersion pd ++ (if pdToolchainCompatible pd then " (compatible)" else " (INCOMPATIBLE: asks for " ++ mToolchain m ++ ")"))
      putStrLn ("  roots:    " ++ intercalate ", " (pdRoots pd))
      unless (null (pdDiagnostics pd)) $ do
        putStrLn "  diagnostics:"
        forM_ (pdDiagnostics pd) $ \(code, sev, msg, _) ->
          putStrLn ("    [" ++ sev ++ "/" ++ code ++ "] " ++ msg)
  where
    parseDescribe j w fs as = case as of
      [] -> Right (j, w, reverse fs)
      "--json" : rest -> parseDescribe True w fs rest
      "--write" : rest -> parseDescribe j True fs rest
      a : rest
        | "--feature=" `isPrefixOf` a -> do
            ov <- parseFeatureOverride (drop (length "--feature=") a)
            parseDescribe j w (ov : fs) rest
        | otherwise -> Left (unknownOption a ["--json", "--write", "--feature="])

-- ---- small things -----------------------------------------------------------

indent :: String -> String
indent = intercalate "\n" . map ("    " ++) . lines

plural :: Int -> String -> String
plural n w = show n ++ " " ++ w ++ (if n == 1 then "" else "s")
