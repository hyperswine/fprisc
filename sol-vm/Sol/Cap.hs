{-# LANGUAGE LambdaCase #-}
-- Capability tokens and the grants a run was given
-- (docs/2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md §4, §5).
--
-- A token is permission to open or reach one kind of thing: a serial port, a
-- host, an executable, a path prefix. Only this module makes them: `root`
-- stands for everything the run was granted (`--allow`, or the project's
-- `[grants]`), and each derivation hands out a token no wider than its
-- parent, or says which grant is missing. The open thing (a port, a process)
-- is not a token: it is the ordinary linear handle the primitive returns.
module Sol.Cap
  ( Cap (..),
    Grant (..),
    parseGrant,
    manifestGrants,
    projectGrants,
    setGrants,
    addGrants,
    grantsGiven,
    setSandbox,
    sandboxed,
    withToken,
    usingToken,
    serial,
    net,
    proc,
    fs,
    readOnly,
    under,
    port,
    render,
    allowsHost,
    allowsExecutable,
    allowsWrite,
    api,
    tokenFree,
  )
where

import Control.Exception (finally)
import Data.Char (isDigit, toLower)
import Data.IORef
import Data.List (isPrefixOf, stripPrefix)
import Control.Exception (IOException, try)
import System.Directory (doesFileExist, makeAbsolute)
import System.FilePath (isAbsolute, makeRelative, normalise, splitDirectories, takeDirectory, takeFileName, (</>))
import System.IO.Unsafe (unsafePerformIO)

data Cap
  = CapRoot
  | CapSerial FilePath
  | CapNet String (Maybe Int) -- host, and one port when narrowed
  | CapProc String -- the executable
  | CapFs FilePath Bool -- an absolute prefix; True = read only
  deriving (Eq, Show)

data Grant
  = GSerial FilePath
  | GNet String (Maybe Int)
  | GProc String
  | GFs FilePath
  deriving (Eq, Show)

{-# NOINLINE grantsRef #-}
grantsRef :: IORef [Grant]
grantsRef = unsafePerformIO (newIORef [])

{-# NOINLINE sandboxRef #-}
sandboxRef :: IORef Bool
sandboxRef = unsafePerformIO (newIORef False)

-- set while a token-taking primitive runs the token-free one underneath
{-# NOINLINE tokenRef #-}
tokenRef :: IORef Bool
tokenRef = unsafePerformIO (newIORef False)

setGrants, addGrants :: [Grant] -> IO ()
setGrants = writeIORef grantsRef
addGrants gs = modifyIORef' grantsRef (++ gs)

grantsGiven :: IO [Grant]
grantsGiven = readIORef grantsRef

setSandbox :: Bool -> IO ()
setSandbox = writeIORef sandboxRef

sandboxed :: IO Bool
sandboxed = readIORef sandboxRef

withToken :: IO a -> IO a
withToken act = writeIORef tokenRef True >> (act `finally` writeIORef tokenRef False)

usingToken :: IO Bool
usingToken = readIORef tokenRef

-- `serial=/dev/ttyACM0`, `net=192.168.4.1[:80]`, `proc=esptool.py`, `fs=build/`.
-- `cwd` makes a relative fs prefix absolute.
parseGrant :: FilePath -> String -> Either String Grant
parseGrant cwd text = case break (== '=') text of
  (kind, '=' : value)
    | null value -> Left ("grant `" ++ text ++ "` names nothing after `=`")
    | kind == "serial" -> Right (GSerial value)
    | kind == "net" -> uncurry GNet <$> hostPort value
    | kind == "proc" -> Right (GProc value)
    | kind == "fs" -> Right (GFs (absolute cwd value))
  _ -> Left ("a grant is KIND=VALUE, with KIND one of serial, net, proc, fs (for example serial=/dev/ttyACM0); got `" ++ text ++ "`")

-- The `[grants]` section of an fpr.toml: one line per script,
--   "tools/radio_ota.sol" = ["serial=/dev/ttyACM0", "proc=esptool.py"]
-- the script's path relative to the manifest, then what it may reach.
manifestGrants :: String -> Either String [(FilePath, [String])]
manifestGrants text = go False (zip [1 :: Int ..] (lines text))
  where
    go _ [] = Right []
    go inside ((n, raw) : rest)
      | null l = go inside rest
      | "[" `isPrefixOf` l = go (l == "[grants]") rest
      | not inside = go inside rest
      | otherwise = case reads l :: [(String, String)] of
          [(key, more)] | '=' : value <- dropWhile (== ' ') more, [(grants, tailText)] <- reads value :: [([String], String)], all (== ' ') tailText ->
            ((normalise key, grants) :) <$> go inside rest
          _ -> Left ("fpr.toml:" ++ show n ++ ": a grant line is \"script.sol\" = [\"serial=/dev/ttyACM0\", \"proc=esptool.py\"]")
      where
        l = strip (uncomment raw)
    strip = reverse . dropWhile (== ' ') . reverse . dropWhile (== ' ')
    uncomment = scan False
      where
        scan _ [] = []
        scan q ('"' : r) = '"' : scan (not q) r
        scan False ('#' : _) = []
        scan q (c : r) = c : scan q r

-- The grants the nearest fpr.toml above a script gives it, relative fs
-- prefixes read against the manifest's directory.
projectGrants :: FilePath -> IO (Either String [Grant])
projectGrants script = do
  absolutePath <- makeAbsolute script
  search absolutePath (takeDirectory absolutePath)
  where
    search path dir = do
      let manifest = dir </> "fpr.toml"
          parent = takeDirectory dir
      here <- doesFileExist manifest
      if here
        then do
          r <- try (readFile manifest) :: IO (Either IOException String)
          pure $ case r of
            Left _ -> Right []
            Right text -> do
              table <- manifestGrants text
              let mine = concat [gs | (key, gs) <- table, key == normalise (makeRelative dir path)]
              mapM (parseGrant dir) mine
        else if parent == dir then pure (Right []) else search path parent

hostPort :: String -> Either String (String, Maybe Int)
hostPort value = case break (== ':') value of
  (host, "") | not (null host) -> Right (map toLower host, Nothing)
  (host, ':' : p) | not (null host), not (null p), all isDigit p, length p <= 5 -> Right (map toLower host, Just (read p))
  _ -> Left ("a host is NAME or NAME:PORT; got `" ++ value ++ "`")

absolute :: FilePath -> FilePath -> FilePath
absolute cwd p = collapse (if isAbsolute p then p else cwd </> p)

-- lexical: `..` is resolved against the text, so a prefix cannot be left by
-- writing `prefix/../elsewhere`. Symbolic links are not followed here.
collapse :: FilePath -> FilePath
collapse p = foldl step "/" (splitDirectories (normalise p))
  where
    step acc "/" = acc
    step acc "." = acc
    step acc ".." = case reverse (splitDirectories acc) of
      _ : rest@(_ : _) -> foldl (</>) "/" (drop 1 (reverse rest))
      _ -> "/"
    step acc part = acc </> part

inside :: FilePath -> FilePath -> Bool
inside prefix path = splitDirectories prefix `isPrefixOf` splitDirectories path

missing :: String -> String -> String
missing what flag = what ++ " is not granted to this run (grant it with `--allow " ++ flag ++ "`, or under [grants] in fpr.toml)"

serial :: Cap -> FilePath -> IO (Either String Cap)
serial CapRoot path = do
  gs <- grantsGiven
  pure $ if GSerial path `elem` gs then Right (CapSerial path) else Left (missing ("serial port " ++ path) ("serial=" ++ path))
serial _ _ = pure (Left "Cap.serial: not a root capability")

net :: Cap -> String -> IO (Either String Cap)
net CapRoot target = case hostPort target of
  Left why -> pure (Left why)
  Right (host, p) -> do
    gs <- grantsGiven
    let ok = or [h == host && (gp == Nothing || gp == p) | GNet h gp <- gs]
    pure $ if ok then Right (CapNet host p) else Left (missing ("host " ++ target) ("net=" ++ target))
net _ _ = pure (Left "Cap.net: not a root capability")

proc :: Cap -> String -> IO (Either String Cap)
proc CapRoot exe = do
  gs <- grantsGiven
  pure $ if GProc exe `elem` gs then Right (CapProc exe) else Left (missing ("running " ++ exe) ("proc=" ++ exe))
proc _ _ = pure (Left "Cap.proc: not a root capability")

fs :: FilePath -> Cap -> FilePath -> IO (Either String Cap)
fs cwd CapRoot path = do
  gs <- grantsGiven
  let want = absolute cwd path
  pure $ if or [inside g want | GFs g <- gs] then Right (CapFs want False) else Left (missing ("files under " ++ path) ("fs=" ++ path))
fs _ _ _ = pure (Left "Cap.fs: not a root capability")

readOnly :: Cap -> Cap
readOnly (CapFs p _) = CapFs p True
readOnly c = c

under :: FilePath -> Cap -> Either String Cap
under sub (CapFs p ro)
  | isAbsolute sub = Left ("Cap.under: `" ++ sub ++ "` is not a path below " ++ p)
  | inside p want = Right (CapFs want ro)
  | otherwise = Left ("Cap.under: `" ++ sub ++ "` leaves " ++ p)
  where
    want = collapse (p </> sub)
under _ _ = Left "Cap.under: not a file capability"

port :: Int -> Cap -> Either String Cap
port n (CapNet host p)
  | n < 1 || n > 65535 = Left ("Cap.port: " ++ show n ++ " is not a port")
  | p == Nothing || p == Just n = Right (CapNet host (Just n))
  | otherwise = Left ("Cap.port: this capability is for port " ++ maybe "" show p ++ " of " ++ host ++ ", not " ++ show n)
port _ _ = Left "Cap.port: not a network capability"

render :: Cap -> String
render = \case
  CapRoot -> "<capability: root>"
  CapSerial p -> "<capability: serial " ++ p ++ ">"
  CapNet h p -> "<capability: net " ++ h ++ maybe "" ((':' :) . show) p ++ ">"
  CapProc e -> "<capability: process " ++ e ++ ">"
  CapFs p ro -> "<capability: files " ++ p ++ (if ro then " (read only)" else "") ++ ">"

-- http://host[:port]/path, https://host[:port]/path
allowsHost :: Cap -> String -> Either String ()
allowsHost (CapNet host p) url = case urlHostPort url of
  Nothing -> Left ("cannot read a host from `" ++ url ++ "`")
  Just (h, up)
    | h /= host -> Left ("this capability is for " ++ host ++ ", not " ++ h)
    | Just want <- p, want /= up -> Left ("this capability is for port " ++ show want ++ " of " ++ host ++ ", not " ++ show up)
    | otherwise -> Right ()
allowsHost _ _ = Left "not a network capability"

urlHostPort :: String -> Maybe (String, Int)
urlHostPort url = do
  (rest, def) <- case () of
    _ | Just r <- stripPrefix "https://" url -> Just (r, 443)
      | Just r <- stripPrefix "http://" url -> Just (r, 80)
      | otherwise -> Nothing
  let authority = takeWhile (`notElem` "/?#") rest
      hostPart = reverse (takeWhile (/= '@') (reverse authority))
  case break (== ':') hostPart of
    (h, "") | not (null h) -> Just (map toLower h, def)
    (h, ':' : p) | not (null h), not (null p), all isDigit p, length p <= 5 -> Just (map toLower h, read p)
    _ -> Nothing

allowsExecutable :: Cap -> [String] -> Either String ()
allowsExecutable (CapProc exe) argv = case argv of
  cmd : _ | cmd == exe || (takeFileName cmd == exe && takeFileName exe == exe) -> Right ()
  cmd : _ -> Left ("this capability is for running " ++ exe ++ ", not " ++ cmd)
  [] -> Left "an empty command"
allowsExecutable _ _ = Left "not a process capability"

allowsWrite :: FilePath -> Cap -> FilePath -> Either String ()
allowsWrite cwd (CapFs p ro) path
  | ro = Left ("this capability for " ++ p ++ " is read only")
  | inside p (absolute cwd path) = Right ()
  | otherwise = Left ("`" ++ path ++ "` is not under " ++ p)
allowsWrite _ _ _ = Left "not a file capability"

-- name, arity, type: the derivations and the token-taking primitives
api :: [(String, Int, String)]
api =
  [ ("Cap.root", 1, "Unit -> Cap.Root"),
    ("Cap.serial", 2, "Cap.Root -> String -> Result Cap.Serial String"),
    ("Cap.net", 2, "Cap.Root -> String -> Result Cap.Net String"),
    ("Cap.proc", 2, "Cap.Root -> String -> Result Cap.Proc String"),
    ("Cap.fs", 2, "Cap.Root -> String -> Result Cap.Fs String"),
    ("Cap.readOnly", 1, "Cap.Fs -> Cap.Fs"),
    ("Cap.under", 2, "String -> Cap.Fs -> Result Cap.Fs String"),
    ("Cap.port", 2, "Int -> Cap.Net -> Result Cap.Net String"),
    ("Serial.openWith", 2, "Cap.Serial -> Int -> Result Serial String"),
    ("Http.requestWith", 3, "Cap.Net -> HttpOptions -> HttpRequest -> Result HttpResponse HttpError"),
    ("Http.downloadWith", 5, "Cap.Net -> HttpOptions -> HttpRequest -> String -> Bool -> Result HttpInfo HttpError"),
    ("Proc.queryWith", 2, "Cap.Proc -> ProcessSpec String -> Result ProcessResult String"),
    ("Proc.runWith", 2, "Cap.Proc -> ProcessSpec String -> Result ProcessResult String"),
    ("Proc.streamWith", 2, "Cap.Proc -> ProcessSpec String -> Result Int String"),
    ("Proc.inheritWith", 2, "Cap.Proc -> ProcessSpec String -> Result Int String"),
    ("Fs.copyWith", 4, "Cap.Fs -> String -> String -> Int -> Result Int FsError"),
    ("Fs.removeWith", 2, "Cap.Fs -> String -> Result Unit FsError"),
    ("Fs.renameWith", 4, "Cap.Fs -> String -> String -> Bool -> Result Unit FsError")
  ]

-- the token-free primitive each token-taking one stands in for: what a
-- report lists and `--sandbox` refuses
tokenFree :: [(String, String)]
tokenFree =
  [ ("Serial.open", "Serial.openWith"),
    ("Http.request", "Http.requestWith"),
    ("Http.download", "Http.downloadWith"),
    ("Proc.query", "Proc.queryWith"),
    ("Proc.queryReplayable", "Proc.queryWith"),
    ("Proc.runNow", "Proc.runWith"),
    ("Proc.streamNow", "Proc.streamWith"),
    ("Proc.inheritNow", "Proc.inheritWith"),
    ("Fs.copyNow", "Fs.copyWith"),
    ("Fs.removeNow", "Fs.removeWith"),
    ("Fs.renameNow", "Fs.renameWith"),
    -- the stage 3 names have no token form yet: under --sandbox they are refused
    ("Http.get", "Http.requestWith"),
    ("Http.head", "Http.requestWith"),
    ("Proc.runUndoable", "Proc.runWith"),
    ("Fs.copyNew", "Fs.copyWith"),
    ("Fs.renameNew", "Fs.renameWith")
  ]
