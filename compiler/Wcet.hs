-- `fpr wcet`: how many clock cycles a program's functions can take on one
-- machine, from that machine's timing manifest (docs/2026-12-12-FPR-WCET.md).
--
-- The command compiles the program for RV32 (the builtin profile), links
-- it with the runtime and the board support for the manifest's core, and
-- prices the linked image: Wcet.Image finds the dearest path of each
-- function, Wcet.Target holds the prices and the refresh rule, and the
-- compiler's facts (Wcet.Facts) say which loop a `measure` counts and
-- which paths are the exact-Int slow ones.
--
-- A function gets one of three answers, and the exit status is the weakest
-- of them, so a script cannot mistake one for another:
--
--   bounded      0   the number holds for every argument its signature allows
--   conditional  3   it holds while the assumptions printed beside it do
--   UNBOUNDED    4   no number; the reason is printed
--
-- Any failure to get that far is 1.
module Wcet (wcetMain) where

import Blake3 (blake3Hex)
import Control.Exception (IOException, bracket, try)
import Control.Monad (forM, forM_, unless)
import qualified Data.ByteString as BS
import Data.Char (isSpace)
import Data.List (intercalate, isPrefixOf, nub, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Diagnostic.JSON as Write
import Diagnostic.Suggest (closestOption, didYouMean)
import Home (fprHome)
import System.Directory (copyFile, createDirectory, doesDirectoryExist, doesFileExist, getTemporaryDirectory, makeAbsolute, removeDirectoryRecursive, removeFile)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitWith)
import System.FilePath ((</>))
import System.IO (hClose, hPutStrLn, openTempFile, stderr)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Text.Read (readMaybe)
import Wcet.Facts
import Wcet.Image
import Wcet.Target

data Options = Options
  { opManifest, opMarch, opImage, opJson, opCross :: Maybe String,
    opFunctions :: [String],
    opWith :: [FilePath],
    opAt :: [(String, [(String, Integer)])],
    opFiles :: [FilePath] }

usage :: String
usage = unlines
  [ "usage: fpr wcet --target-manifest=FILE.json [options] PROG.fpr",
    "",
    "  Bounds the clock cycles of the program's Int functions on one RV32 machine.",
    "  Exit status: 0 every bound holds outright, 3 some hold under the printed",
    "  assumptions, 4 some functions have no bound, 1 the analysis did not run.",
    "",
    "  --function=NAME[,NAME...]  only these functions (default: every function of",
    "                             the program whose parameters and result are Int)",
    "  --at=NAME:x=N[,y=N...]     also the bound of a measured loop at these arguments",
    "  --march=ARCH               the ISA to assemble and link for (default: the",
    "                             manifest's, without A: the runtime needs no atomics)",
    "  --json=FILE                the report as JSON",
    "  --image=FILE.elf           keep the linked image the bounds are for",
    "  --with=FILE.S|.c           link this too; it may define fpr_board_main",
    "  --cross=PREFIX             the binutils and gcc prefix (default: $CROSS or",
    "                             riscv64-unknown-elf-)" ]

wcetMain :: [String] -> IO ()
wcetMain args
  | any (`elem` ["--help", "-h"]) args = putStr usage
  | otherwise = case foldr step (Right (Options Nothing Nothing Nothing Nothing Nothing [] [] [] [])) args of
      Left why -> failWith why
      Right o -> case (opManifest o, opFiles o) of
        (Just m, [prog]) -> analyse o m prog
        (Nothing, _) -> failWith "--target-manifest=FILE.json is needed: the cycles are that machine's"
        (_, fs) -> failWith (if null fs then "no program given" else "one program at a time: " ++ unwords fs)
  where
    step a acc = acc >>= \o -> case () of
      _ | Just v <- flag "target-manifest" a -> Right o {opManifest = Just v}
        | Just v <- flag "march" a -> Right o {opMarch = Just v}
        | Just v <- flag "image" a -> Right o {opImage = Just v}
        | Just v <- flag "json" a -> Right o {opJson = Just v}
        | Just v <- flag "cross" a -> Right o {opCross = Just v}
        | Just v <- flag "with" a -> Right o {opWith = v : opWith o}
        | Just v <- flag "function" a -> Right o {opFunctions = filter (not . null) (splitOn ',' v) ++ opFunctions o}
        | Just v <- flag "at" a -> case break (== ':') v of
            (n, ':' : rest) | not (null n), Just xs <- mapM binding (splitOn ',' rest) -> Right o {opAt = (n, xs) : opAt o}
            _ -> Left ("--at=" ++ v ++ ": write --at=NAME:x=N,y=N")
        | "-" `isPrefixOf` a -> Left ("unknown option " ++ a ++ maybe "" (\x -> "." ++ didYouMean (Just x))
            (closestOption a ["--target-manifest=", "--march=", "--image=", "--json=", "--cross=", "--with=", "--function=", "--at=", "--help"]))
        | otherwise -> Right o {opFiles = a : opFiles o}
    flag n = stripPrefix ("--" ++ n ++ "=")
    binding s = case break (== '=') s of
      (x, '=' : n) | not (null x) -> (,) x <$> readMaybe n
      _ -> Nothing

failWith :: String -> IO a
failWith why = hPutStrLn stderr ("fpr wcet: " ++ why) >> exitFailure

-- ---- the command ----------------------------------------------------------

data Answer
  = Cycles Bound (Maybe Closed)
  | Unbounded String

-- a bound with the refresh rule applied
data Closed
  = Constant Integer
  | PerTurn Integer Integer Price Price LoopMeasure -- cycles <= a + b*k; before refresh, p + q*k

analyse :: Options -> FilePath -> FilePath -> IO ()
analyse o manifestPath prog = do
  manifest <- readBytes manifestPath
  target <- either (\e -> failWith (manifestPath ++ ": " ++ e)) pure (readTarget (decoded manifest))
  march <- maybe (either (failWith . ((manifestPath ++ ": ") ++)) pure (marchOf (tgIsa target))) pure (opMarch o)
  cross <- maybe (fromMaybe "riscv64-unknown-elf-" <$> lookupEnv "CROSS") pure (opCross o)
  exists <- doesFileExist prog
  unless exists (failWith ("no such file: " ++ prog))
  withScratch $ \dir -> do
    (image, facts) <- build cross march (opWith o) prog dir
    forM_ (opImage o) (copyFile image)
    -- the bytes loaded, which unlike the ELF name no temporary file
    let raw = dir </> "program.bin"
    _ <- tool (cross ++ "objcopy") ["-O", "binary", image, raw]
    imageHash <- blake3Hex 32 <$> BS.readFile raw
    listing <- tool (cross ++ "objdump") ["-d", "-M", "no-aliases,numeric", image]
    symbols <- tool (cross ++ "readelf") ["-sW", image]
    linked <- either failWith pure (readImage listing symbols)
    chosen <- choose o facts
    let answers = [(f, answer target linked facts f) | f <- chosen]
    points <- forM (opAt o) $ \(n, xs) -> case [(f, a) | (f, a) <- answers, ffName f == n] of
      (f, a) : _ -> either (failWith . (("--at=" ++ n ++ ": ") ++)) (\t -> pure (n, xs, t)) (atPoint target f a xs)
      [] -> failWith ("--at=" ++ n ++ ": not a function this report covers")
    let others = [ffName f | f <- factsFunctions facts, written f, ffName f `notElem` map ffName chosen]
        hash = blake3Hex 32 manifest
    putStr (report target manifestPath hash march imageHash answers points others)
    forM_ (opJson o) $ \file -> writeFile file (reportJson target hash march imageHash answers points ++ "\n")
    exitWith (status (map snd answers))

decoded :: BS.ByteString -> String
decoded = T.unpack . TE.decodeUtf8Lenient

status :: [Answer] -> ExitCode
status as
  | or [True | Unbounded _ <- as] = ExitFailure 4
  | or [not (M.null (bnAssumes b)) | Cycles b _ <- as] = ExitFailure 3
  | otherwise = ExitSuccess

-- The runtime uses no atomic instruction with one hart, and a toolchain's
-- A libraries may, so the A of the target is left out.
marchOf :: String -> Either String String
marchOf isa = case stripPrefix "rv32i" (takeWhile (/= '_') isa) of
  Just letters | 'm' `elem` letters, all (`elem` "mac") letters -> Right ("rv32im" ++ ['c' | 'c' `elem` letters] ++ "_zicsr")
  _ -> Left ("the target's ISA is " ++ isa ++ "; the runtime needs an RV32IM or RV32IMC core")

-- in the program's text: the compiler's own helpers have names no source has
written :: FunctionFacts -> Bool
written f = ffRoot f && '$' `notElem` ffName f

choose :: Options -> Facts -> IO [FunctionFacts]
choose o (Facts fs)
  | null (opFunctions o) = case filter intFunction (filter written fs) of
      [] -> failWith "the program has no function from Int to Int; name one with --function="
      xs -> pure xs
  | otherwise = forM (nub (opFunctions o)) $ \n -> case [f | f <- fs, ffName f == n] of
      f : _ -> pure f
      [] -> failWith ("no function " ++ n ++ " in the emitted program (it may have been inlined everywhere it is used)")
  where
    intFunction f = not (null (ffParameters f)) && all ((== Just "Int") . paType) (ffParameters f) && ffResult f `elem` map Just ["Int", "Bool", "Unit"]

answer :: Target -> Image -> Facts -> FunctionFacts -> Answer
answer target image facts f = case symbolAddress image (ffSymbol f) of
  Nothing -> Unbounded "it is not in the linked image"
  Just a -> case boundOf target image facts a of
    Left why -> Unbounded why
    Right b -> Cycles b (closed <$> bnLine b)
  where
    closed (Line p q)
      | q == Price 0 0 = Constant (refreshed target p)
      | Just m <- ffMeasure f = let (a, k) = refreshedLine target (prCycles p) (prCycles q) in PerTurn a k p q m
      | otherwise = error "fpr wcet: a counted loop without a measure"

atPoint :: Target -> FunctionFacts -> Answer -> [(String, Integer)] -> Either String Integer
atPoint target f a xs = case a of
  _ | x : _ <- [x | (x, _) <- xs, x `notElem` map paName (ffParameters f)] -> Left ("no parameter " ++ x)
  Cycles _ (Just (Constant t)) -> Right t
  Cycles _ (Just (PerTurn _ _ p q m)) -> do
    values <- forM (lmCoefficients m) $ \(x, c) -> maybe (Left ("give " ++ x ++ ", which the measure " ++ measureText m ++ " reads")) (Right . (c *)) (lookup x xs)
    let k = iterations m (sum values + lmConstant m)
        at g = g p + k * g q
    Right (refreshed target (Price (at prCycles) (at prStallable)))
  Cycles _ Nothing -> Left (ffName f ++ " never returns")
  Unbounded why -> Left (ffName f ++ " has no bound: " ++ why)

-- ---- compile and link -----------------------------------------------------

build :: String -> String -> [FilePath] -> FilePath -> FilePath -> IO (FilePath, Facts)
build cross march extra prog dir = do
  self <- getExecutablePath
  home <- fprHome >>= makeAbsolute
  source <- makeAbsolute prog
  harness <- mapM makeAbsolute extra
  let board = home </> "machine/builtin/rv32imac-hdl"
      asm = dir </> "program.s"
      image = dir </> "program.elf"
      factsFile = dir </> "facts.json"
  there <- doesDirectoryExist board
  unless there (failWith ("the board support is not at " ++ board ++ " (set FPR_HOME to the fprisc checkout)"))
  _ <- runIn dir self ["compile", "--profile=builtin", "--target=rv32", "--wcet-facts=" ++ factsFile, source, asm]
  facts <- readFile factsFile >>= either (failWith . ("path facts: " ++)) pure . readFacts
  units <- lines <$> readFile (asm ++ ".units")
  let gcc = cross ++ "gcc"
  libgcc <- dropTrailing <$> tool gcc ["-march=rv32im", "-mabi=ilp32", "-print-libgcc-file-name"]
  -- the compiler's labels stay in the symbol table: they are how its facts
  -- find their place in the image
  _ <- tool gcc $
    ["-march=" ++ march, "-mabi=ilp32", "-mcmodel=medany", "-ffixed-x27", "-ffreestanding", "-nostdlib", "-nostartfiles", "-Os", "-fno-builtin",
     "-fno-stack-protector", "-DFPR_NHARTS=1", "-DFPR_BUILTIN", "-DFPR_BUILTIN_HEAP_MAX_BYTES=8388608", "-ffunction-sections", "-fdata-sections",
     "-Wl,--gc-sections", "-Wl,--discard-none", "-Wa,--keep-locals", "-I" ++ home </> "runtime", "-I" ++ home </> "machine/builtin", "-T", board </> "link.ld"]
      ++ map (home </>) ["machine/builtin/rv32imac-hdl/crt0.S", "machine/builtin/rv32imac-hdl/board.c", "machine/builtin/heap.c", "machine/builtin/unsafe.c",
                         "runtime/runtime.c", "runtime/i32.c", "runtime/bits.c", "machine/virt/memshim.c"]
      ++ harness ++ [asm] ++ [if take 1 u == "/" then u else dir </> u | u <- units, not (null u)] ++ [libgcc, "-o", image]
  pure (image, facts)
  where dropTrailing = reverse . dropWhile isSpace . reverse

tool :: FilePath -> [String] -> IO String
tool = runIn "."

runIn :: FilePath -> FilePath -> [String] -> IO String
runIn dir program arguments = do
  ran <- try (readCreateProcessWithExitCode (proc program arguments) {cwd = Just dir} "") :: IO (Either IOException (ExitCode, String, String))
  case ran of
    Left e -> failWith (program ++ " did not run: " ++ show e)
    Right (ExitSuccess, out, _) -> pure out
    Right (_, out, err) -> do
      hPutStrLn stderr (if all isSpace err then out else err)
      failWith (program ++ " failed")

readBytes :: FilePath -> IO BS.ByteString
readBytes path = do
  got <- try (BS.readFile path) :: IO (Either IOException BS.ByteString)
  either (\e -> failWith (show e)) pure got

withScratch :: (FilePath -> IO a) -> IO a
withScratch = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (name, h) <- openTempFile tmp "fpr-wcet"
      hClose h
      removeFile name
      createDirectory name
      pure name

-- ---- the report -----------------------------------------------------------

-- What holds for every number, whatever the program.
standing :: [String]
standing =
  [ "interrupts are off, and one hart is the only bus master, as the manifest says",
    "the window is the function's own: its first instruction to its return, without the caller's call",
    "the image runs where it was linked, nothing writes its code, and every function returns to its caller" ]

report :: Target -> FilePath -> String -> String -> String -> [(FunctionFacts, Answer)] -> [(String, [(String, Integer)], Integer)] -> [String] -> String
report t path hash march imageHash answers points others = unlines $
  [ "target    " ++ tgCore t ++ " on " ++ tgBoard t ++ ", " ++ tgIsa t ++ ", " ++ megahertz ++ " MHz",
    "manifest  " ++ path ++ " (blake3 " ++ take 16 hash ++ ")",
    "image     " ++ march ++ " (blake3 " ++ take 16 imageHash ++ ")",
    "" ]
  ++ concat [line f a | (f, a) <- answers]
  ++ [x | (n, xs, c) <- points, x <- [pad n ++ " at " ++ intercalate ", " [v ++ " = " ++ show k | (v, k) <- xs] ++ ": " ++ cost c]]
  ++ (if null used then [] else "" : "conditional bounds hold while:" : concatMap explain used)
  ++ ["", "every bound also assumes:"] ++ map ("  - " ++) standing
  ++ (if null others then [] else ["", "not judged (not a function from Int to Int): " ++ unwords others])
  ++ ["", count "bounded" [() | (_, Cycles b _) <- answers, M.null (bnAssumes b)] ++ ", " ++ count "conditional" [() | (_, Cycles b _) <- answers, not (M.null (bnAssumes b))]
          ++ ", " ++ count "UNBOUNDED" [() | (_, Unbounded _) <- answers]]
  where
    megahertz = let m = fromRational (fromInteger (tgClockHz t) / 1000000) :: Double in if fromInteger (round m) == m then show (round m :: Integer) else show m
    width = maximum (8 : map (length . ffName . fst) answers)
    pad s = s ++ replicate (width - length s) ' '
    cost c = show c ++ " cycles, " ++ nanoseconds t c ++ " ns"
    count word xs = show (length xs) ++ " " ++ word
    line f a = case a of
      Unbounded why -> [pad (ffName f) ++ "  UNBOUNDED    " ++ why]
      Cycles b c -> (pad (ffName f) ++ (if M.null (bnAssumes b) then "  bounded      " else "  conditional  ") ++ maybe "never returns" shown c ++ tags b) : notes f c
    shown c = case c of
      Constant n -> "<= " ++ cost n
      PerTurn a k _ _ _ -> "<= " ++ show a ++ " + " ++ show k ++ "*k cycles, " ++ nanoseconds t a ++ " + " ++ nanoseconds t k ++ "*k ns"
    tags b = if M.null (bnAssumes b) then "" else "  [if " ++ intercalate ", " (map name (M.keys (bnAssumes b))) ++ "]"
    notes f c =
      [indent ++ "k = " ++ turnsText m | Just (PerTurn _ _ _ _ m) <- [c]]
      ++ [indent ++ "loop: at most " ++ show (iterations m top) ++ " turns, from measure " ++ measureText m ++ " <= " ++ show top | Just (Constant _) <- [c], not (null (ffSelfLoop f)), Just m <- [ffMeasure f], Just top <- [lmMaximum m]]
      ++ [indent ++ "for arguments its precondition allows" | ffPrecondition f]
    indent = replicate (width + 15) ' '
    used = M.toList (M.unionsWith S.union [bnAssumes b | (_, Cycles b _) <- answers])
    explain (k, sites) = case k of
      SmallInts -> ["  small-ints  every Int operand and result on the way is in " ++ show (negate smallLimit - 1) ++ " .. " ++ show smallLimit ++ ";",
                    "              outside it exact-Int arithmetic runs the heap big-integer routines, which are not priced"]
      NoTrap -> ("  no-trap     the program does not stop itself at one of") : ["              " ++ s | s <- S.toList sites]

name :: Assumption -> String
name k = case k of SmallInts -> "small-ints"; NoTrap -> "no-trap"

measureText :: LoopMeasure -> String
measureText m = case concatMap term (lmCoefficients m) ++ [signed (lmConstant m) (show (abs (lmConstant m))) | lmConstant m /= 0] of
  [] -> "0"
  (s, x) : rest -> (if s == '-' then "-" else "") ++ x ++ concat [[' ', s', ' '] ++ y | (s', y) <- rest]
  where
    term (x, c) = [signed c (if abs c == 1 then x else show (abs c) ++ "*" ++ x)]
    signed c s = (if c < 0 then '-' else '+', s)

-- the count Wcet.Image.iterations computes, as a formula of the arguments
turnsText :: LoopMeasure -> String
turnsText m
  | lmStep m == 1 = "max(0, " ++ measureText m {lmConstant = lmConstant m - lmFloor m + 1} ++ ")"
  | otherwise = "max(0, floor(" ++ bracketed (measureText m {lmConstant = lmConstant m - lmFloor m}) ++ " / " ++ show (lmStep m) ++ ") + 1)"
  where bracketed s = if ' ' `elem` s then "(" ++ s ++ ")" else s

-- rounded up, so the printed time is a bound too
nanoseconds :: Target -> Integer -> String
nanoseconds t c = show (tenths `div` 10) ++ (if tenths `mod` 10 == 0 then "" else "." ++ show (tenths `mod` 10))
  where tenths = ceiling (fromInteger c * tgPeriodNs t * 10) :: Integer

reportJson :: Target -> String -> String -> String -> [(FunctionFacts, Answer)] -> [(String, [(String, Integer)], Integer)] -> String
reportJson t hash march imageHash answers points = Write.object
  [ ("schema_version", "1"), ("core", Write.string (tgCore t)), ("board", Write.string (tgBoard t)), ("clock_hz", show (tgClockHz t)),
    ("manifest_blake3", Write.string hash), ("march", Write.string march), ("image_blake3", Write.string imageHash),
    ("functions", Write.array (map one answers)),
    ("at", Write.array [Write.object [("function", Write.string n), ("arguments", Write.object [(x, show v) | (x, v) <- xs]), ("cycles", show c)] | (n, xs, c) <- points]) ]
  where
    one (f, a) = Write.object $ ("name", Write.string (ffName f)) : ("symbol", Write.string (ffSymbol f)) : case a of
      Unbounded why -> [("verdict", Write.string "unbounded"), ("reason", Write.string why)]
      Cycles b c -> [("verdict", Write.string (if M.null (bnAssumes b) then "bounded" else "conditional")),
                     ("assumes", Write.array [Write.object [("name", Write.string (name k)), ("sites", Write.array (map Write.string (S.toList s)))] | (k, s) <- M.toList (bnAssumes b)])]
        ++ case c of
          Nothing -> [("cycles", "null")]
          Just (Constant n) -> ("cycles", show n) : ("before_refresh", maybe "null" (price . once) (bnLine b)) : []
          Just (PerTurn x k p q m) -> [("cycles", "null"), ("cycles_fixed", show x), ("cycles_per_turn", show k), ("turns", Write.string (turnsText m)),
                                       ("before_refresh", price p), ("before_refresh_per_turn", price q)]
    price (Price c n) = Write.object [("cycles", show c), ("stallable_transactions", show n)]

splitOn :: Char -> String -> [String]
splitOn c s = case break (== c) s of
  (a, _ : rest) -> a : splitOn c rest
  (a, []) -> [a]
