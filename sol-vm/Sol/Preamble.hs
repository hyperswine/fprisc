-- Intent: What every Sol script has without asking for it. `prelude` is source text
-- that is parsed in front of the script: its types, functions written in Sol, and the
-- signatures of what the VM does itself (those of the `api` tables included), which
-- have no definition here. `halArities` is how many arguments each of the latter
-- takes. A signature without a definition that has a type variable also needs a row in
-- Ownership.Primitives, which says what becomes of a linear value there. Where
-- core/prelude.fpr has the same function, the two are kept alike by hand.
--
-- Preamble.hs — the auto-provided std surface (prelude source) and the
-- HAL symbol/arity table. Extracted from Main so tooling (property tests,
-- future REPL) can drive the exact same pipeline in-process.

module Sol.Preamble (prelude, halArities) where

import qualified Data.Map.Strict as M
import Sol.Lang (Name)
import qualified Sol.ScriptIO as ScriptIO
import qualified Sol.Process as Process
import qualified Sol.Cap as Cap
import qualified Sol.Digest as Digest
import qualified Sol.Packed as Packed
import qualified Sol.Format as Format
import qualified Sol.Http as Http

-- ---- the auto-provided std surface -----------------------------------------
-- Injected before every script: Path + linear Handle types, and the file API
-- signatures the linearity checker enforces. readPath/writePath are ordinary
-- Sol code written against the linear API — the prelude eats its own cooking.
prelude :: String
prelude =
  unlines $
    [ "Path = Type (Path String).",
      "Handle = Type 1 (Handle Int).",
      "Bytes = Type (BytesValue).",
      "Sha256 = Type 1 (Sha256Token Int).",
      "ByteReader = Type 1 (ByteReader Int).",
      "ByteWriter = Type 1 (ByteWriter Int).",
      "ByteRead = Type (EndBytes | ChunkBytes Bytes).",
      "TextRead = Type (EndText | LineText String).",
      "CsvRead = Type (EndCsv | CsvRow (List String)).",
      "EnvValue = Type (EnvMissing | EnvText String).",
      "HttpRedirects = Type (NoRedirect | RedirectHttps Int | RedirectHttp Int).",
      "HttpRoute = Type (HttpRoute String Int String).",
      "HttpOptions = Type (HttpOptions Int Int Int HttpRedirects String (List HttpRoute)).",
      "HttpRequest = Type (HttpRequest String String (List (String, String)) Bytes).",
      "HttpInfo = Type (HttpInfo Int (List (String, String)) Int).",
      "HttpResponse = Type (HttpResponse Int (List (String, String)) Bytes).",
      "HttpReason = Type (HttpInvalid | HttpUnavailable | HttpTls | HttpTimeout | HttpLimit | HttpRedirect | HttpTransport | HttpIo | HttpStatus).",
      "HttpError = Type (HttpError HttpReason Int String).",
      -- Io: the structured intents `write`/`read` decode. Effects (Dir, Rm,
      -- RmDir) are written TO a path; queries (Ls, Stat, Exists, IsDir, Sh)
      -- carry their path/command and are read FROM. Everything below the
      -- handle quartet is ordinary Sol code over read/write — the HAL's
      -- whole outside-world surface is those two symbols plus the handles.
      -- Now* are the REALTIME intents: they leave the transaction. They are
      -- spelled separately from their transactional twins on purpose, so a
      -- reader can see at the call site that atomicity was given up, and so
      -- the compiler can count them and say so.
      "Io = Type (Dir | Rm | RmDir | Ls x | Stat x | Exists x | IsDir x | Sh x",
      "         | Now x | NowSet x | NowAdd x | NowSh x | NowLine).",
      -- the typed filesystem error: which operation, on what path, and a
      -- distinguishable reason (missing / denied / wrong kind / symlink
      -- loop / other). Try.ls / Try.stat / Try.exists answer Result with
      -- this; the panicking spellings (ls, stat, exists) insist instead.
      -- exists answers plain absence as Ok False — only an observation the
      -- OS cannot make (denied, loop, ...) is an Err.
      "FsOp = Type (OpLs | OpStat | OpExists | OpLstat | OpStatKind | OpWalk | OpTempDir | OpTempFile | OpCopy | OpCopyPublish | OpRename).",
      "FsReason = Type (FsMissing | FsDenied | FsWrongKind | FsLoop | FsEncoding | FsLimit | FsOther | FsExists | FsCrossDevice).",
      "FsError = Type (FsError FsOp String FsReason String).",
      -- kind and link policy: lstat does NOT follow (a link is KLink,
      -- however it dangles — the dangling-vs-missing distinguisher);
      -- statKind follows. Plain isLink rides the no-follow kind.
      "FsKind = Type (KFile | KDir | KLink | KOther).",
      -- Try.walk root depth entries follow: a bounded pre-order walk of
      -- (path, kind, depth); see the walker contract in Txn.hs
      "WalkEntry = Type (WalkEntry String FsKind Int).",
      "open : String -> Handle.",
      "readAll : Handle -> (String, Handle).",
      "writeAll : Handle -> String -> Handle.",
      "close : Handle -> Unit.",
      "args : Unit -> List String.",
      -- ---- the Ok/Err default pattern -------------------------------------
      -- Fallible work returns `Ok x | Err msg` and chains with |>?. The
      -- HAL's fallible primitives are the Try.* family; the PANICKING
      -- spellings below are one `unwrap` away — sugar over the honest
      -- tier, not a separate mechanism. `readPath` of a missing file is
      -- therefore a PANIC now (absence is not ""): reach for exists,
      -- readPathOr, or Try.readPath when absence is an expected case.
      -- The combinators a railway actually needs, so that every script
      -- does not reinvent them slightly differently. All of them are
      -- ordinary Sol over the same two constructors -- the prelude eats
      -- its own cooking here as it does for readPath.
      --   consume:  unwrap (insist)  okOr (default)
      --   stay on:  mapOk (value)    andThen / |>? (fallible step)
      --   recover:  orElse (fallback)
      --   report:   mapErr, context (add a label to the failure)
      --   gather:   collect (List of Results -> Result of List)
      "unwrap r = case r of Ok x -> x | Err e -> error e.",
      "okOr d r = case r of Ok x -> x | Err e -> d.",
      "mapOk f r = case r of Ok x -> Ok (f x) | Err e -> Err e.",
      "andThen f r = case r of Ok x -> f x | Err e -> Err e.",
      "mapErr f r = case r of Ok x -> Ok x | Err e -> Err (f e).",
      "orElse alt r = case r of Ok x -> Ok x | Err e -> alt.",
      "context label r = mapErr (fn e -> \"{label}: {e}\") r.",
      "isOk r = case r of Ok x -> True | Err e -> False.",
      -- the first Err wins and stops the walk; all Ok gives the values in
      -- order (the traverse a script reaches for when parsing many lines)
      "collect rs = foldl _collectStep (Ok []) rs.",
      "_collectStep acc r = case acc of Err e -> Err e | Ok xs -> (case r of Ok x -> Ok (List.append xs [x]) | Err e -> Err e).",
      "parseInt s = unwrap (Try.parseInt s).",
      "parseNum s = unwrap (Try.parseNum s).",
      "readPath p = unwrap (Try.readPath p).",
      "readPathOr d p = okOr d (Try.readPath p).",
      "writePath p s = write p s.",
      "mkdirp p = write p Dir.",
      "rm p = write p Rm.",
      "rmdir p = write p RmDir.",
      "moveText a b = s = read a; u = write b s; write a Rm.",
      -- Deprecated compatibility spelling: still a buffered TEXT move.
      -- Binary copy/publication/rename use explicit immediate Fs.* APIs.
      "mv a b = moveText a b.",
      "ls p = read (Ls p).",
      "stat p = read (Stat p).",
      "exists p = read (Exists p).",
      "isDir p = read (IsDir p).",
      "isLink p = case Try.lstat p of Ok KLink -> True | Ok k -> False | Err (FsError op path FsMissing msg) -> False | Err e -> error (str e).",
      -- owned scratch: 0700, under the system temp dir, swept on every
      -- exit path unless retained for pending recovery. A hard crash can
      -- strand scratch. Durable output goes to ordinary transactional paths.
      "tempDir p = case Try.tempDir p of Ok d -> d | Err e -> error (str e).",
      "tempFile p = case Try.tempFile p of Ok f -> f | Err e -> error (str e).",
      -- sh insists: a nonzero exit (127 = command not found) is a PANIC
      -- carrying the rendered ShError, exactly as readPath insists on a
      -- present file. Try.sh is the honest tier: Ok stdout, or
      -- Err (ShError command code stdout stderr) to pattern-match.
      -- shStatus keeps the old never-failing (code, stdout ++ stderr).
      "ShError = Type (ShError String Int String String).",
      "sh c = case Try.sh c of Ok out -> out | Err e -> error (_shErrorText e).",
      "_shErrorText e = case e of ShError cmd code out err -> \"sh: `{cmd}` exited {code}: {String.trim err}\".",
      "shStatus c = read (Sh c).",
      "shq c = write \"/dev/sh\" c.",
      "print v = write \"/dev/out\" v.",
      "log v = write \"/dev/log\" v.",
      "input u = read \"/dev/in\".",
      "sleepMs n = write \"/dev/clock\" n.",
      "fuelPreempts u = read \"/dev/fuel\".",
      -- ---- realtime escapes: NOT the default, see Txn.hs ----
      -- readNow   : re-reads the disk, so a poll loop can observe change
      -- writeNow  : lands on disk immediately, survives a rollback
      -- appendNow : same, appending — progress logs you can tail
      -- shNow     : streams a command's output live, returns the exit code
      -- readLineNow : one line of stdin, now, for prompts
      -- Transactional twins to prefer: readPath, writePath, sh/shq, input.
      -- ---- BStr: the fast byte-buffer string variant ----
      -- Declared LINEAR (BStr 1) for the same reason Vector is: in-place
      -- mutation is only sound when there's exactly one owner. Every op
      -- threads the buffer and returns it; BStr.toStr consumes it.
      -- Use for: append-heavy builders, index-heavy scanning, any string
      -- work that scales with input size rather than staying tiny.
      -- Use VStr (the default) for: filenames, status text, numbers, anything
      -- short that you build once and read a few times.
      "BStr = Type 1 (BStr Int).",
      "BStr.new : Unit -> BStr.",
      "BStr.fromStr : String -> BStr.",
      "BStr.toStr : BStr -> String.",
      "BStr.append : String -> BStr -> BStr.",
      "BStr.cat : a -> a -> a.",
      -- Interrogation THREADS the buffer, exactly like Vector.len / Vector.get:
      -- a linear value must be handed back or it cannot be used again.
      "BStr.len : BStr -> (Int, BStr).",
      "BStr.at : BStr -> Int -> (Int, BStr).",
      "BStr.sub : BStr -> Int -> Int -> (BStr, BStr).",
      "BStr.free : BStr -> Unit.",
      -- Serial ports (Sol.Serial): a LINEAR handle, threaded like BStr. Every
      -- operation acts now, so they belong in `>!` statements. Timeouts are
      -- milliseconds; expect answers everything up to and including the text
      -- and keeps the bytes after it for the next read or expect.
      -- Capability tokens (Sol.Cap): permission to open or reach one kind of
      -- thing. The values are made only by the Cap.* derivations; a token
      -- written with these constructors is refused by the checker and is
      -- not a token at run time.
      "Cap.Root = Type (CapRootToken Int).",
      "Cap.Serial = Type (CapSerialToken Int).",
      "Cap.Net = Type (CapNetToken Int).",
      "Cap.Proc = Type (CapProcToken Int).",
      "Cap.Fs = Type (CapFsToken Int).",
      "Serial = Type 1 (SerialPort Int).",
      "Serial.open : String -> Int -> Result Serial String.",
      "Serial.write : Bytes -> Serial -> (Result Unit String, Serial).",
      "Serial.read : Int -> Int -> Serial -> (Result Bytes String, Serial).",
      "Serial.expect : String -> Int -> Serial -> (Result Bytes String, Serial).",
      "Serial.close : Serial -> Unit.",
      -- A child process with its stdin and stdout on pipes (stderr inherited),
      -- a LINEAR handle with Serial's operations: QEMU's serial console is a
      -- Child the way a board's UART is a Serial. `wait` closes its stdin and
      -- answers its exit status, terminating it after the timeout; `kill`
      -- ends it now. Every operation acts now (`>!` statements only).
      "Child = Type 1 (ChildProcess Int).",
      "Child.open : List String -> Result Child String.",
      "Child.write : Bytes -> Child -> (Result Unit String, Child).",
      "Child.read : Int -> Int -> Child -> (Result Bytes String, Child).",
      "Child.expect : String -> Int -> Child -> (Result Bytes String, Child).",
      "Child.wait : Int -> Child -> Result Int String.",
      "Child.kill : Child -> Unit.",
      -- Typed native capabilities; byte/admission budgets come from callers.
      "GitOperation = Type (GitInit String | GitAdd String (List String) | GitUnadd String (List String) | GitCommit String | GitUncommit String | GitBranch String | GitDeleteBranch String | GitSwitch String | GitTag String | GitUntag String | GitStatus | GitDiff | GitDiffStaged | GitLog Int | GitHead).",
      "NativeGit.afterCommit : Int -> String -> String -> String -> GitOperation -> Unit.",
      "NativeGit.query : Int -> String -> GitOperation -> Result String String.",
      "NativeGit.push : Int -> String -> String -> String -> Result String String.",
      "NativeArchive.afterCommit : String -> String -> Int -> Int -> Unit.",
      "Host.snapshot : Int -> Result (String, String, String, Int, List (String, Int, Int), List (Int, Int, String)) String.",
      -- Structured processes use raw argv, never shell parsing. Empty cwd
      -- inherits the script's cwd; env entries override inherited values;
      -- timeoutMs <= 0 means no timeout.
      "ProcessSpec a = Type (ProcessSpec (List a) String (List (String, String)) String Int).",
      "ProcessResult = Type (ProcessResult Int String String).",
      "PipeInput = Type (PipeBytes Bytes | PipeFile String | PipeInputInherit).",
      "PipeOutput = Type (PipeCapture Int | PipeFileNew String | PipePublish String Bool | PipeOutputInherit | PipeDiscard).",
      "PipePolicy = Type (PipeLast | PipeFail).",
      "PipelineSpec = Type (PipelineSpec (List (ProcessSpec String)) PipeInput PipeOutput PipeOutput Int PipePolicy).",
      "PipelineResult = Type (PipelineResult Int (List Int) Bytes (List Bytes)).",
      "ProcessError = Type (ProcessError String Int String Int).",
      "ProcessJob = Type 1 (ProcessJob Int).",
      "Deferred a = Type (DeferredToken Int).",
      "Arg = Type (Lit String | From (Deferred String)).",
      "Proc.later : ProcessSpec Arg -> Deferred ProcessResult.",
      "Deferred.out : Deferred ProcessResult -> Deferred String.",
      "Deferred.trim : Deferred String -> Deferred String.",
      "Deferred.line : Int -> Deferred String -> Deferred String.",
      "Deferred.field : String -> Int -> Deferred String -> Deferred String.",
      "logTo : String -> a -> Unit.",
      "EffectTrace.emit : String -> Unit.",
      "NativeGit.headLater : Int -> String -> Deferred String.",
      "NativeGit.tagAt : Int -> String -> String -> Deferred String -> Unit.",
      "NativeGit.pushLater : Int -> String -> String -> String -> Unit.",
      "NativeGit.commitNow : Int -> String -> String -> String -> String -> Result String String.",
      "Proc.query : ProcessSpec String -> Result ProcessResult String.",
      "Proc.queryReplayable : ProcessSpec String -> Result ProcessResult String.",
      "Proc.afterCommit : ProcessSpec String -> Unit.",
      "Proc.runNow : ProcessSpec String -> Result ProcessResult String.",
      "Proc.runUndoable : ProcessSpec String -> ProcessSpec String -> Result ProcessResult String.",
      "Proc.streamNow : ProcessSpec String -> Result Int String.",
      "Proc.inheritNow : ProcessSpec String -> Result Int String.",
      "readNow p = read (Now p).",
      "writeNow p s = write p (NowSet s).",
      "appendNow p s = write p (NowAdd s).",
      "shNow c = read (NowSh c).",
      "readLineNow u = read NowLine.",
      "VectorLin a = Type 1 (VectorLin Int).",
      "Vector a = Type (Vector Int).",
      "MapLin k v = Type 1 (MapLin Int).",
      "FixedMap k v = Type 1 (FixedMap Int).",
      "Vector.Lin.new : Unit -> VectorLin a.",
      "Vector.Lin.range : Int -> Int -> VectorLin Int.",
      "Pixel.tint : Int -> Int -> VectorLin Int -> VectorLin Int.",
      "Vector.Lin.mmul : Int -> Int -> Int -> VectorLin a -> VectorLin a -> (VectorLin a, VectorLin a, VectorLin a).",
      "Vector.Lin.push : a -> VectorLin a -> VectorLin a.",
      "Vector.Lin.len : VectorLin a -> (Int, VectorLin a).",
      "Vector.Lin.get : Int -> VectorLin a -> (a, VectorLin a).",
      "Vector.Lin.set : Int -> a -> VectorLin a -> VectorLin a.",
      "Vector.Lin.pack : Int -> Int -> VectorLin Int -> (String, VectorLin Int).",
      "Vector.Lin.map : (a -> b) -> VectorLin a -> VectorLin b.",
      "Vector.Lin.filter : (a -> Bool) -> VectorLin a -> VectorLin a.",
      "Vector.Lin.fold : (b -> a -> b) -> b -> VectorLin a -> (b, VectorLin a).",
      "Vector.Lin.toList : VectorLin a -> List a.",
      "Vector.Lin.fromList : List a -> VectorLin a.",
      "Vector.Lin.free : VectorLin a -> Unit.",
      "Vector.Lin.dup : VectorLin a -> (VectorLin a, VectorLin a).",
      "Vector.Lin.Experimental.iota : Int -> VectorLin Int.",
      "Vector.fromList : List a -> Vector a.",
      "Vector.toList : Vector a -> List a.",
      "Vector.len : Vector a -> Int.",
      "Vector.get : Int -> Vector a -> a.",
      "Vector.set : Int -> a -> Vector a -> Vector a.",
      "Vector.push : a -> Vector a -> Vector a.",
      "Vector.map : (a -> b) -> Vector a -> Vector b.",
      "Vector.fold : (b -> a -> b) -> b -> Vector a -> b.",
      "Vector.filter : (a -> Bool) -> Vector a -> Vector a.",
      "Vector.Lin.freeze : VectorLin a -> Vector a.",
      "Vector.Lin.Experimental.zipAdd : VectorLin a -> VectorLin a -> VectorLin a.",
      "Vector.Lin.Experimental.zipSub : VectorLin a -> VectorLin a -> VectorLin a.",
      "Vector.Lin.Experimental.zipMul : VectorLin a -> VectorLin a -> VectorLin a.",
      "Vector.Lin.Experimental.dot : VectorLin a -> VectorLin a -> a.",
      "Vector.Lin.Experimental.scale : a -> VectorLin a -> VectorLin a.",
      "Module = Type (Module Int).",
      "use : String -> Module.",
      "run : Module -> a -> String.",
      "View.serve : Int -> (a -> b) -> (c -> b -> e) -> (b -> d) -> f -> Unit.",
      -- The server of a Live app. sol/lib/live.sol builds the arguments, and
      -- Sol.WebLive says what each is asked: address, port, state, its first
      -- effects, ready port, page nextSession target, input kind n text,
      -- step event, frame session shown, subscriptions.
      "View.liveApp : String -> Int -> m -> List (Int, Int, String, Unit -> e) -> (Int -> Unit) -> (Int -> String -> m -> (Int, String, String)) -> (Int -> Int -> String -> e) -> (e -> m -> (m, List (Int, Int, String, Unit -> e))) -> (Int -> List r -> m -> (List String, r)) -> (m -> List (Int, String)) -> Unit.",
      "Persistent = Type (Persistent x).",
      "Cmd = Type (None | Print x | ReadFile x y | Rng x y z | Batch x | Put x y | Get x y | Msg x y).",
      -- ---- stdlib: sigs are rows, structures implement them ----
      -- Add is the monoid-ish slice (Numeric, String, List); Arith is the
      -- full numeric row. Structural rows mean Numeric : Arith ALSO
      -- satisfies Add at call sites without declaring it.
      "Add = Sig { (+) : t -> t -> t, zero : t }.",
      "Arith = Sig { (+) : t -> t -> t, (-) : t -> t -> t, (*) : t -> t -> t, (/) : t -> t -> t, zero : t }.",
      "Functor = Sig { map : (a -> b) -> t a -> t b }.",
      "StreamOps = Sig { filter : (a -> Bool) -> t a -> t a, fold : (b -> a -> b) -> b -> t a -> b, find : (a -> Bool) -> t a -> t a, any : (a -> Bool) -> t a -> Bool, all : (a -> Bool) -> t a -> Bool }.",
      -- ---- Int: the operator globals `%` and `^` resolve to.  In Sol the
      -- surface number is Int (VNum underneath), so these serve floats too:
      -- % is floored modulo (D5/D8), ^ is exponentiation by squaring for an
      -- integer exponent; a fractional exponent is refused by name.
      -- recursive fields live here as marked top-level helpers (struct fields take no signature)
      "_solIntPowGo : unsafe Int -> Int -> Int .",
      "_solIntPowGo a n = case n == 0 of True -> 1 | False -> (case Int.mod n 2 == 0 of True -> Int.sq (_solIntPowGo a (n / 2)) | False -> a * _solIntPowGo a (n - 1)).",
      "_solIntFoldRange : (a -> Int -> a) -> a -> (lo : Int | measure (hi - lo)) -> (hi : Int) -> a .",
      "_solIntFoldRange f z lo hi = case lo < hi of True -> _solIntFoldRange f (f z lo) (lo + 1) hi | False -> z.",
      "_solIntTimes : (n : Int | measure n) -> (a -> a) -> a -> a .",
      "_solIntTimes n f z = case n > 0 of True -> _solIntTimes (n - 1) f (f z) | False -> z.",
      "Int = Struct {",
      "  mod = fn a b -> a - Num.floorDiv a b * b,",
      "  trunc = fn x -> Num.trunc x,",
      "  sq = fn a -> a * a,",
      "  pow = fn a n -> case n != Num.trunc n of True -> error \"(^): the exponent is not an integer\" | False -> (case n < 0 of True -> error \"(^): negative exponent; the reciprocal is Num.div 1 (a ^ n), an F64\" | False -> Int.powGo a n),",
      "  powGo = fn a n -> _solIntPowGo a n,",
      "  foldUntil = fn f z lo hi -> _solIntFoldRange f z lo hi,",
      "  fold = fn f z n -> Int.foldUntil f z 0 n,",
      "  times = fn n f z -> _solIntTimes n f z,",
      "  forUntil = fn lo hi f -> Int.foldUntil (fn u i -> f i) Unit lo hi",
      "}.",
      -- ---- Vector operators: + - are elementwise (both operands consumed,
      -- one fresh column), * is the dot product; k * v scales.  The
      -- structs are found by the operator resolver from their parameter
      -- types alone -- the SAME mechanism operators.sol shows for V2.
      "VecOps = Struct {",
      "  (+) = fn a b -> Vector.Lin.Experimental.zipAdd a b,",
      "  (-) = fn a b -> Vector.Lin.Experimental.zipSub a b,",
      "  (*) = fn a b -> Vector.Lin.Experimental.dot a b",
      "}.",
      -- the resolver picks a two-typed operator by the HEAD types of both
      -- operands, so each scalar type is pinned (an unpinned `k` stays a
      -- type variable and matches nothing): Int * Vector Int, F64 * Vector F64
      "VecScale = Struct {",
      "  (*) = fn k v -> Vector.Lin.Experimental.scale (0 + k) v",
      "}.",
      "VecScaleF64 = Struct {",
      "  (*) = fn k v -> Vector.Lin.Experimental.scale (F64.ofInt 0 + k) v",
      "}.",
      "Numeric = Struct Arith {",
      "  (+) = fn a b -> a + b,",
      "  (-) = fn a b -> a - b,",
      "  (*) = fn a b -> a * b,",
      "  (/) = fn a b -> a / b,",
      "  zero = 0,",
      "  abs = fn a -> case a < 0 of True -> 0 - a | False -> a,",
      "  max = fn a b -> case a > b of True -> a | False -> b,",
      "  min = fn a b -> case a < b of True -> a | False -> b,",
      "  clamp = fn lo hi a -> Numeric.min hi (Numeric.max lo a),",
      "  mod = fn a b -> Int.mod a b,",
      -- the F64 tier: div is true division of two Ints (div 1 2 = 0.5) and
      -- inexact the Int as an F64; sqrt, floor, round take an F64.
      "  div = fn a b -> Num.div a b,",
      "  sqrt = fn a -> Num.sqrt a,",
      "  floor = fn a -> Num.floor a,",
      "  round = fn a -> Num.round a,",
      "  inexact = fn a -> Num.div a 1,",
      "  neg = fn a -> 0 - a",
      "}.",
      -- ---- String: the string surface, BUILTIN so scripts stop growing
      -- splitCh/endsWith/joinWith helpers of their own (the census that
      -- motivated this: 7 files, 5 spellings of the same 4 functions).
      -- Byte strings, 0-based, -1 = not found, slices half-open [i, j) --
      -- the same contract as the String.at/String.sub primitives underneath
      -- (docs/2026-10-02-ZERO-BASED.md).  All of it is ordinary Sol.
      -- recursive fields live here as marked top-level helpers (struct fields take no signature)
      "_solStrFindFrom : Int -> String -> (i : Int | measure (n - i)) -> (n : Int) -> Int .",
      "_solStrFindFrom c s i n = case i >= n of True -> 0 - 1 | False -> (case String.at s i == c of True -> i | False -> _solStrFindFrom c s (i + 1) n).",
      "_solStrIndexFrom : String -> String -> (i : Int | measure (n - i)) -> (n : Int) -> Int .",
      -- the i >= n test never decides (p is not empty and fits from i): it is the measure's floor
      "_solStrIndexFrom p s i n = case or (p == \"\") (i + String.len p > n) of True -> 0 - 1 | False -> (case i >= n of True -> 0 - 1 | False -> (case String.sub s i (String.len p) == p of True -> i | False -> _solStrIndexFrom p s (i + 1) n)).",
      -- one walk: start < 0 between words, else where the current word began
      "_solStrWordsAt : String -> (i : Int | measure (n - i)) -> (n : Int) -> Int -> List String -> List String .",
      "_solStrWordsAt s i n start acc = case i >= n of True -> List.rev (_solStrWordsCut s start i acc) | False -> (case String.isSpace (String.at s i) of True -> _solStrWordsAt s (i + 1) n (0 - 1) (_solStrWordsCut s start i acc) | False -> _solStrWordsAt s (i + 1) n (case start < 0 of True -> i | False -> start) acc).",
      "_solStrWordsCut : String -> Int -> Int -> List String -> List String .",
      "_solStrWordsCut s start i acc = case start < 0 of True -> acc | False -> String.sub s start (i - start) :: acc.",
      "_solStrTrimL : String -> String .",
      "_solStrTrimL s = (k = _solStrSkipL s 0 (String.len s); String.sub s k (String.len s - k)).",
      "_solStrSkipL : String -> (i : Int | measure (n - i)) -> (n : Int) -> Int .",
      "_solStrSkipL s i n = case i >= n of True -> i | False -> (case String.isSpace (String.at s i) of True -> _solStrSkipL s (i + 1) n | False -> i).",
      "_solStrTrimR : String -> String .",
      "_solStrTrimR s = String.sub s 0 (_solStrKeepR s (String.len s)).",
      "_solStrKeepR : String -> (j : Int | measure j) -> Int .",
      "_solStrKeepR s j = case j <= 0 of True -> 0 | False -> (case String.isSpace (String.at s (j - 1)) of True -> _solStrKeepR s (j - 1) | False -> j).",
      "_solStrMapGo : (Int -> Int) -> String -> (i : Int | measure (n - i)) -> (n : Int) -> String -> String .",
      "_solStrMapGo f s i n acc = case i >= n of True -> acc | False -> _solStrMapGo f s (i + 1) n \"{acc}{String.fromCode (f (String.at s i))}\".",
      "_solStrRepeat : (n : Int | measure n) -> a -> String .",
      "_solStrRepeat n s = case n <= 0 of True -> \"\" | False -> \"{s}{_solStrRepeat (n - 1) s}\".",
      "String = Struct Add {",
      "  (+) = fn a b -> String.cat a b,",
      "  (-) = fn a b -> case String.endsWith b a of True -> String.sub a 0 (String.len a - String.len b) | False -> a,",
      "  zero = \"\",",
      "  (<) = fn a b -> strCompare a b < 0,",
      "  (<=) = fn a b -> strCompare a b <= 0,",
      "  (>) = fn a b -> strCompare a b > 0,",
      "  (>=) = fn a b -> strCompare a b >= 0,",
      "  parse = fn s -> parseInt s,",
      "  slice = fn s i j -> String.sub s i (j - i),",
      "  find = fn c s -> String.findFrom c s 0,",
      "  findFrom = fn c s i -> _solStrFindFrom c s i (String.len s),",
      "  indexOf = fn p s -> strIndexOf p s,",
      "  indexFrom = fn p s i -> _solStrIndexFrom p s i (String.len s),",
      "  contains = fn p s -> String.indexOf p s >= 0,",
      "  startsWith = fn p s -> case String.len p > String.len s of True -> False | False -> String.sub s 0 (String.len p) == p,",
      "  endsWith = fn p s -> case String.len p > String.len s of True -> False | False -> String.sub s (String.len s - String.len p) (String.len p) == p,",
      "  split = fn c s -> strSplit c s,",
      "  lines = fn s -> String.split 10 s,",
      "  words = fn s -> String.wordsGo s 0 (String.len s) [],",
      "  wordsGo = fn s i n acc -> _solStrWordsAt s i n (0 - 1) acc,",
      "  wordsRun = fn s start i n acc -> _solStrWordsAt s i n start acc,",
      "  join = fn sep xs -> strJoin sep xs,",
      "  cmp = fn a b -> strCmp a b,",
      "  codes = fn s -> strCodes s,",
      "  isSpace = fn c -> or (c == 32) (or (c == 9) (or (c == 10) (c == 13))),",
      "  trimL = fn s -> _solStrTrimL s,",
      "  trimR = fn s -> _solStrTrimR s,",
      "  trim = fn s -> strTrim s,",
      "  replace = fn old new s -> strReplace old new s,",
      "  mapCodes = fn f s -> String.mapGo f s 0 \"\",",
      "  mapGo = fn f s i acc -> _solStrMapGo f s i (String.len s) acc,",
      "  upper = fn s -> strUpper s,",
      "  lower = fn s -> strLower s,",
      "  repeat = fn n s -> _solStrRepeat n s",
      "}.",
      -- ---- booleans: the combinators every script re-derived as and2/or2/not2 ----
      -- (strict in both arguments, like every other Sol call -- there is
      -- no short-circuit; gate with `case` when the second side is costly)
      "not b = case b of True -> False | False -> True.",
      "and a b = case a of True -> b | False -> False.",
      "or a b = case a of True -> True | False -> b.",
      "xor a b = case a of True -> not b | False -> b.",
      -- ---- Wire: the neutral tree a compiler-minted codec speaks; the SAME
      -- definitions as core/prelude.fpr, so std/json (and @Msg literals) mean the
      -- same thing in a script (docs/2026-08-27-PATHS.md 2b)
      "_wireInt : String -> Result Int String .",
      "_wireInt s = case String.len s == 0 of",
      "    True -> Err \"not a number\"",
      "  | False -> (case String.at s 0 == 45 of",
      "      True -> (case String.len s == 1 of True -> Err \"not a number\" | False -> _wireDigits s 1 (String.len s) 0 True)",
      "    | False -> _wireDigits s 0 (String.len s) 0 False).",
      "_wireDigits : String -> (i : Int | measure (n - i)) -> (n : Int) -> Int -> Bool -> Result Int String .",
      "_wireDigits s i n acc neg = case i >= n of",
      "    True -> Ok (case neg of True -> 0 - acc | False -> acc)",
      "  | False -> (case String.at s i >= 48 and String.at s i <= 57 of",
      "      True -> _wireDigits s (i + 1) n (acc * 10 + (String.at s i - 48)) neg",
      "    | False -> Err \"not a number\").",
      "Wire = Type (WInt Int | WStr String | WBool Bool | WList (List Wire) | WRec (List (String, Wire)) | WCon String (List Wire)).",
      -- Same typed reply protocol and correlation rules as core/prelude.fpr.
      "listLen xs = List.len xs.",
      "serve : unsafe Self q -> (st -> q -> st) -> st -> a.",
      "serve self h st =",
      -- `last` and not `_`, which would discard a linear state (a comment after the string
      -- would hide the line from lsp/tools/mkbuiltins.js)
      "  last = Sys.loop st (_serveTurn self h);",
      "  error \"serve: the loop ended\".",
      "_serveTurn : unsafe Self q -> (st -> q -> st) -> st -> (Bool, st).",
      "_serveTurn self h st = (True, h st (receive self)).",
      "handleBox : Me -> Self r .",
      "handleBox me = Handle.toSelf (Handle.ofMe me).",
      "_handleAnswer : Me -> Actor q -> Int -> Result (Int, r) String .",
      "_handleAnswer me a id = Handle.await me a id None.",
      "ask : unsafe Me -> Actor q -> (Reply r -> q) -> r.",
      "ask me a request =",
      "  id = Sys.nextId Unit;",
      "  _ = Handle.dropLate id;",
      "  m = Handle.message (request (Handle.toReply (Handle.ofMe me, id, Handle.ofActor a)));",
      "  _ = Sys.loop Unit (fn _ -> case send a m of",
      "      Ok u -> (False, u)",
      "    | Err why -> if why == \"mailbox full\" then _ = yield (handleBox me); (True, Unit) else error \"ask: {why}\");",
      "  case _handleAnswer me a id of",
      "      Err why -> error \"ask: {why}\"",
      "    | Ok answer -> (_, r) = answer; v = keep r; _ = drop answer; v.",
      -- `@Query.mailbox` (Frontend/Paths.hs), as in core/prelude.fpr.
      "mailboxAs : String -> (a -> q) -> Mailbox q .",
      "mailboxAs text _ = Handle.toMailbox text.",
      "wireMap : (a -> Wire) -> (xs : List a | measure xs) -> List Wire .",
      "wireMap f xs = case xs of Nil -> Nil | x :: r -> f x :: wireMap f r.",
      "wireAnd : Result a String -> (a -> Result b String) -> Result b String .",
      "wireAnd r f = case r of Ok x -> f x | Err e -> Err e.",
      "wireAt : String -> Result a String -> Result a String .",
      "wireAt place r = case r of Ok x -> Ok x | Err e -> Err (String.cat place (String.cat \": \" e)).",
      "wireToInt : Wire -> Result Int String .",
      "wireToInt w = case w of WInt n -> Ok n | WStr t -> _wireInt t | _ -> Err \"expected a number\".",
      "wireToStr : Wire -> Result String String .",
      "wireToStr w = case w of WStr t -> Ok t | WInt n -> Ok (str n) | _ -> Err \"expected a string\".",
      "wireToBool : Wire -> Result Bool String .",
      "wireToBool w = case w of",
      "    WBool b -> Ok b",
      "  | WStr t -> (case t == \"True\" or t == \"true\" of",
      "      True -> Ok True",
      "    | False -> (case t == \"False\" or t == \"false\" of True -> Ok False | False -> Err \"expected True or False\"))",
      "  | _ -> Err \"expected True or False\".",
      "wireToList : (Wire -> Result a String) -> Wire -> Result (List a) String .",
      "wireToList dec w = case w of WList xs -> _wireListGo dec xs 0 Nil | _ -> Err \"expected a list\".",
      "_wireListGo : (Wire -> Result a String) -> (xs : List Wire | measure xs) -> Int -> List a -> Result (List a) String .",
      "_wireListGo dec xs i acc = case xs of",
      "    Nil -> Ok (wireRev acc Nil)",
      "  | x :: r -> (case dec x of Ok v -> _wireListGo dec r (i + 1) (v :: acc) | Err e -> Err (String.cat (str i) (String.cat \": \" e))).",
      "wireRev : (xs : List a | measure xs) -> List a -> List a .",
      "wireRev xs acc = case xs of Nil -> acc | x :: r -> wireRev r (x :: acc).",
      "wireField : String -> (fs : List (String, Wire) | measure fs) -> Result Wire String .",
      "wireField name fs = case fs of",
      "    Nil -> Err \"missing\"",
      "  | (k, v) :: r -> (case k == name of True -> Ok v | False -> wireField name r).",
      "wireCon : Wire -> Result (String, List Wire) String .",
      "wireCon w = case w of",
      "    WCon n as -> Ok (n, as)",
      "  | WList (WStr n :: as) -> Ok (n, as)",
      "  | _ -> Err \"expected a message: [name, field, ...]\".",
      -- Shared std collection modules use the native fork/join on Base;
      -- Sol assigns independent chunks to bounded GHC capabilities.
      "SolPar.listRun : (List a -> b) -> (b -> b -> b) -> List a -> b.",
      "SolPar.listRunGrain : Int -> (List a -> b) -> (b -> b -> b) -> List a -> b.",
      "parMapListGrain grain length splitAt chunkFn join input = SolPar.listRunGrain grain chunkFn join input.",
      "parMapList length splitAt mapChunk append xs = SolPar.listRun mapChunk append xs.",
      "parMapVector f v = parMapVectorGrain 128 f v.",
      "parMapVectorGrain grain f v = parVectorRunGrain grain (fn chunk -> Vector.Lin.map f chunk) _solVectorAppend v.",
      "_solVectorAppend a b = (v, consumed) = Vector.Lin.fold (fn dst x -> Vector.Lin.push x dst) a b; _ = Vector.Lin.free consumed; v.",
      "SolPar.vectorRun : (VectorLin a -> b) -> (b -> b -> b) -> VectorLin a -> b.",
      "SolPar.vectorRunGrain : Int -> (VectorLin a -> b) -> (b -> b -> b) -> VectorLin a -> b.",
      "parVectorRunGrain grain chunkFn join input = SolPar.vectorRunGrain grain chunkFn join input.",
      "parVectorRun chunkFn join v = SolPar.vectorRun chunkFn join v.",
      "sortVecWith cmp v = Vector.Lin.fromList (sortListWith cmp (Vector.Lin.toList v)).",
      -- recursive fields live here as marked top-level helpers (struct fields take no signature)
      "_solListAppend : (a : List e | measure a) -> List e -> List e .",
      "_solListAppend a b = case a of Nil -> b | x :: rest -> x :: (_solListAppend rest b).",
      "_solListEach : (a -> b) -> (xs : List a | measure xs) -> Unit .",
      "_solListEach f xs = case xs of Nil -> Unit | x :: r -> (_ = f x; _solListEach f r).",
      "_solListTake : Int -> (xs : List a | measure xs) -> List a .",
      "_solListTake n xs = case n <= 0 of True -> [] | False -> (case xs of Nil -> [] | x :: r -> x :: _solListTake (n - 1) r).",
      "_solListDrop : Int -> (xs : List a | measure xs) -> List a .",
      "_solListDrop n xs = case n <= 0 of True -> xs | False -> (case xs of Nil -> [] | x :: r -> _solListDrop (n - 1) r).",
      "_solListZip : (xs : List a | measure xs) -> List b -> List (a, b) .",
      "_solListZip xs ys = case xs of Nil -> [] | x :: r -> (case ys of Nil -> [] | y :: q -> (x, y) :: _solListZip r q).",
      "_solListRange : (lo : Int | measure (hi - lo)) -> (hi : Int) -> List Int .",
      "_solListRange lo hi = case lo > hi of True -> [] | False -> lo :: _solListRange (lo + 1) hi.",
      "_solListGenGo : (i : Int | measure (n - i)) -> (n : Int) -> (Int -> a) -> List a .",
      "_solListGenGo i n f = case i >= n of True -> [] | False -> f i :: _solListGenGo (i + 1) n f.",
      -- a count <= 0 makes nothing, as List.gen does (n == 0 looped forever on a negative count)
      "_solListGenS : a -> (n : Int | measure n) -> (a -> (a, b)) -> (a, List b) .",
      "_solListGenS s n f = case n <= 0 of True -> (s, []) | False -> (case f s of (s2, x) -> (case _solListGenS s2 (n - 1) f of (s3, xs) -> (s3, x :: xs))).",
      "_solListGbIns : a -> b -> (g : List (a, List b) | measure g) -> List (a, List b) .",
      "_solListGbIns k x g = case g of Nil -> [(k, [x])] | p :: rest -> (case p of (kk, vs) -> (case kk == k of True -> (kk, _solListAppend vs [x]) :: rest | False -> p :: (_solListGbIns k x rest))).",
      "List = Struct Add Functor StreamOps {",
      "  (+) = fn a b -> List.append a b,",
      "  (-) = fn a b -> List.subGo a b (List.len a) (List.len b),",
      "  subGo = fn a b la lb -> case lb > la of True -> a | False -> (case List.drop (la - lb) a == b of True -> List.take (la - lb) a | False -> a),",
      "  zero = [],",
      "  append = fn a b -> _solListAppend a b,",
      "  map = fn f xs -> map f xs,",
      "  filter = fn p xs -> filter p xs,",
      "  fold = fn f z xs -> foldl f z xs,",
      "  find = fn p xs -> case filter p xs of Nil -> [] | x :: rest -> [x],",
      "  any = fn p xs -> case filter p xs of Nil -> False | _ -> True,",
      "  all = fn p xs -> case filter (fn x -> case p x of True -> False | False -> True) xs of Nil -> True | _ -> False,",
      "  each = fn f xs -> _solListEach f xs,",
      "  len = fn xs -> foldl (fn n x -> n + 1) 0 xs,",
      "  take = fn n xs -> _solListTake n xs,",
      "  drop = fn n xs -> _solListDrop n xs,",
      "  sum = fn xs -> foldl (fn a x -> a + x) 0 xs,",
      "  has = fn v xs -> case filter (fn x -> x == v) xs of Nil -> False | _ -> True,",
      "  zip = fn xs ys -> _solListZip xs ys,",
      "  concat = fn xss -> foldl (fn acc xs -> List.append xs acc) [] (List.rev xss),",
      "  range = fn lo hi -> _solListRange lo hi,",
      "  last = fn xs -> foldl (fn a x -> x) (xs ! 0) xs,",
      "  rev = fn xs -> foldl (fn acc x -> x :: acc) [] xs,",
      "  gen = fn n f -> List.genGo 0 n f,",
      "  genGo = fn i n f -> _solListGenGo i n f,",
      "  genS = fn s n f -> _solListGenS s n f,",
      "  groupby = fn f xs -> foldl (fn acc x -> List.gbIns (f x) x acc) [] xs,",
      "  gbIns = fn k x g -> _solListGbIns k x g",
      "}."
    ]
    ++ [name ++ " : " ++ signature ++ "." | (name, _, signature) <- ScriptIO.api ++ Process.api ++ Digest.api ++ Packed.api ++ Format.api ++ Http.api ++ Cap.api]

-- HAL symbols + arities the bytecode compiler may emit saturated HCALLs for
halArities :: M.Map Name Int
halArities =
  M.fromList $
    [ ("str", 1), ("String.cat", 2), ("strCompare", 2), ("strFindByte", 4), ("strFindSpace", 3), ("strDigits", 3), ("String.len", 1),
      ("error", 1), ("Try.parseInt", 1), ("Try.parseNum", 1), ("Try.readPath", 1), ("fileReadIfPresent", 1), ("Sys.env", 1),
      ("Try.ls", 1), ("Try.stat", 1), ("Try.exists", 1), ("Try.lstat", 1), ("Try.statKind", 1), ("Try.walk", 4), ("Try.tempDir", 1), ("Try.tempFile", 1), ("Try.sh", 1),
      ("String.at", 2), ("String.fromCode", 1), ("String.sub", 3), ("!", 2),
      ("strSplit", 2), ("strIndexOf", 2), ("strIndexFrom", 3), ("strReplace", 3), ("strUpper", 1), ("strLower", 1), ("strTrim", 1), ("strJoin", 2),
      ("strCmp", 2), ("strCodes", 1),
      ("open", 1), ("readAll", 1), ("writeAll", 2), ("close", 1), ("args", 1),
      ("BStr.new", 1), ("BStr.fromStr", 1), ("BStr.toStr", 1),
      ("BStr.append", 2), ("BStr.cat", 2), ("BStr.len", 1),
      ("BStr.at", 2), ("BStr.sub", 3), ("BStr.free", 1),
      ("Serial.open", 2), ("Serial.write", 2), ("Serial.read", 3), ("Serial.expect", 3), ("Serial.close", 1),
      ("Child.open", 1), ("Child.write", 2), ("Child.read", 3), ("Child.expect", 3), ("Child.wait", 2), ("Child.kill", 1),
      ("NativeGit.afterCommit", 5), ("NativeGit.query", 3), ("NativeGit.push", 4), ("NativeArchive.afterCommit", 4),
      ("Host.snapshot", 1),
      ("Proc.later", 1), ("Deferred.out", 1), ("Deferred.trim", 1), ("Deferred.line", 2), ("Deferred.field", 3),
      ("logTo", 2), ("EffectTrace.emit", 1), ("NativeGit.headLater", 2), ("NativeGit.tagAt", 4), ("NativeGit.pushLater", 4), ("NativeGit.commitNow", 5),
      ("Proc.query", 1), ("Proc.queryReplayable", 1), ("Proc.afterCommit", 1), ("Proc.runNow", 1), ("Proc.runUndoable", 2), ("Proc.streamNow", 1), ("Proc.inheritNow", 1),
      ("read", 1), ("write", 2),
      ("myself", 1), ("spawn", 1), ("send", 2), ("sendLinear", 2), ("sendFrozen", 2), ("receive", 1), ("receiveFrom", 2), ("receiveFromRes", 2), ("receiveFromNow", 2), ("receiveUntil", 2), ("receiveFromUntil", 3), ("Sys.nextId", 1), ("Sys.actorAccept", 2), ("Sys.actorAccepts", 1),
      ("spawnCap", 3), ("spawnCapOn", 4), ("spawnOn", 2), ("spawnHeap", 2), ("Sys.spawnApp", 1), ("timeNow", 1), ("Stmt.result", 2),
      ("Handle.toActor", 1), ("Handle.ofActor", 1), ("Handle.toSelf", 1), ("Handle.ofSelf", 1), ("Handle.toMe", 1), ("Handle.ofMe", 1), ("Handle.toAny", 1), ("Handle.ofAny", 1), ("Handle.toMailbox", 1), ("Handle.ofMailbox", 1), ("Handle.toReply", 1), ("Handle.ofReply", 1), ("Handle.message", 1),
      ("Handle.answer", 3), ("Handle.moved", 3), ("Handle.await", 4), ("Handle.dropLate", 1), ("Handle.claimMailbox", 1),
      ("kill", 1), ("yield", 1), ("drop", 1), ("keep", 1), ("device", 1), ("reg32", 2),
      ("heapUsed", 1),
      ("Sys.poolReset", 1), ("Sys.mtime", 1), ("Sys.uptimeMs", 1), ("Sys.sleepUs", 1), ("Sys.logAt", 2), ("Sys.memStats", 1), ("Sys.memInfo", 1), ("Sys.loop", 2),
      ("Num.div", 2), ("Num.sqrt", 1), ("Num.floor", 1), ("Num.round", 1), ("Num.floorDiv", 2), ("Num.trunc", 1),
      ("Num.sin", 1), ("Num.cos", 1), ("Num.tan", 1), ("Num.asin", 1), ("Num.acos", 1), ("Num.atan", 1), ("Num.exp", 1), ("Num.log", 1), ("Num.log2", 1), ("Num.pow", 2), ("Num.atan2", 2), ("Num.bits", 1),
      ("F64.sqrt", 1), ("F64.sin", 1), ("F64.cos", 1), ("F64.tan", 1), ("F64.asin", 1), ("F64.acos", 1), ("F64.atan", 1), ("F64.exp", 1), ("F64.log", 1), ("F64.log2", 1), ("F32.sqrt", 1), ("F32.sin", 1), ("F32.cos", 1), ("F32.tan", 1), ("F32.asin", 1), ("F32.acos", 1), ("F32.atan", 1), ("F32.exp", 1), ("F32.log", 1), ("F32.log2", 1), ("F64.pow", 2), ("F64.atan2", 2), ("F32.pow", 2), ("F32.atan2", 2), ("F64.ofInt", 1), ("F64.toInt", 1), ("F64.ofF32", 1), ("F64.str", 1), ("F32.ofInt", 1), ("F32.toInt", 1), ("F32.ofF64", 1), ("F32.str", 1), ("Try.parseF64", 1),
      ("band", 2), ("bor", 2), ("bxor", 2), ("BITSET", 2), ("BITCLEAR", 2), ("BITMASK", 2), ("BITSHIFTL", 2), ("BITSHIFTR", 2), ("BITTEST", 2),
      ("map", 2), ("filter", 2), ("foldl", 3),
      ("Pixel.tint", 3), ("SolPar.listRunGrain", 4), ("SolPar.vectorRunGrain", 4), ("SolPar.listRun", 3), ("SolPar.vectorRun", 3), ("Vector.Lin.new", 1), ("Vector.Lin.range", 2), ("Vector.Lin.mmul", 5), ("Vector.Lin.push", 2), ("Vector.Lin.len", 1), ("Vector.Lin.get", 2),
      ("Vector.Lin.set", 3), ("Vector.Lin.pack", 3), ("Vector.Lin.map", 2), ("Vector.Lin.filter", 2), ("Vector.Lin.fold", 3),
      ("Vector.Lin.toList", 1), ("Vector.Lin.fromList", 1), ("Vector.Lin.free", 1),
      ("Vector.Lin.dup", 1), ("Vector.Lin.Experimental.iota", 1),
      ("Vector.fromList", 1), ("Vector.toList", 1), ("Vector.len", 1), ("Vector.get", 2), ("Vector.set", 3), ("Vector.push", 2), ("Vector.map", 2), ("Vector.fold", 3), ("Vector.filter", 2), ("Vector.Lin.freeze", 1),
      ("Vector.Lin.Experimental.zipAdd", 2), ("Vector.Lin.Experimental.zipSub", 2), ("Vector.Lin.Experimental.zipMul", 2), ("Vector.Lin.Experimental.dot", 2), ("Vector.Lin.Experimental.scale", 2),
      ("sortListWith", 2), ("strHash", 1), ("intHash", 1),
      ("nodeGet", 2), ("nodeWith", 4), ("nodeSet", 3),
      ("mapLinStrings", 1), ("mapLinInts", 1), ("mapLinReserve", 2), ("mapLinInsert", 3), ("mapLinInsertWith", 4), ("mapLinSlot", 2), ("mapLinValueAt", 2), ("mapLinSetAt", 3), ("mapLinRemoveAt", 2), ("mapLinRemove", 2), ("mapLinSize", 1), ("mapLinCapacity", 1), ("mapLinFold", 3), ("mapLinToList", 1), ("mapLinFree", 1),
      ("fixedmapStrings", 1), ("fixedmapInts", 1), ("fixedmapInsert", 3), ("fixedmapInsertWith", 4), ("fixedmapCapacity", 1), ("fixedmapGrowable", 1), ("fixedmapSlot", 2), ("fixedmapValueAt", 2), ("fixedmapSetAt", 3), ("fixedmapRemoveAt", 2), ("fixedmapRemove", 2), ("fixedmapSize", 1), ("fixedmapFold", 3), ("fixedmapToList", 1), ("fixedmapFree", 1),
      ("use", 1), ("run", 2), ("View.serve", 5), ("View.liveApp", 10)
    ]
    ++ [(name, arity) | (name, arity, _) <- ScriptIO.api ++ Process.api ++ Digest.api ++ Packed.api ++ Format.api ++ Http.api ++ Cap.api]
