-- Infer.Handles — typed actor handles for the builtins (phase T2 of
-- docs/2026-12-02-TYPED-ACTORS-PROPOSAL.md), on with FPR_TYPED_ACTORS=1.
--
-- With the flag, `spawn` answers an `Actor q` and gives its body a `Self q`,
-- and the other verbs take those, in every definition except the prelude's and
-- those of the std modules listed in `intHandleModules`. The values are the
-- same words either way, so only the types change: no code does.
--
-- The list is the census of T2. A module leaves it when its source compiles
-- under both tables, which it does by using std/typedactor instead of the
-- builtins. T3 turns the flag on for everyone; T4 removes the `Int` table.
module Infer.Handles (typedHandles, typedPreludePart, intHandleModules, keepsIntHandles) where

import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import System.FilePath (dropExtension, splitDirectories)
import Type.Syntax

-- std modules whose code still says `Int` where a handle is meant, and why
intHandleModules :: [(FilePath, String)]
intHandleModules =
  [ ("actor", "the Int API itself: goes with the Int builtins in T4"),
    ("typedactor", "the typed API's casts: the one place they are meant to be"),
    ("clock", "receiveWithin takes the caller's handle; T.takeUntil replaces it"),
    ("mvu", "its renderer and input services answer without an id: moves with QOS, which implements them"),
    ("readiness", "a registration is answered twice, admitted then done: a Reply is one answer"),
    ("supervisor", "a child is `Int -> Unit` and lookup answers an Int: public types, one list of children with different messages")
  ]

-- the prelude part the flag adds, itself under the typed table
typedPreludePart :: FilePath
typedPreludePart = "typed-handles.fpr"

-- Which definitions keep the Int table: the prelude's (unqualified names) and
-- those of a listed module (`name@hash`), given the loaded files and hashes.
keepsIntHandles :: [Name] -> [(FilePath, String)] -> Name -> Bool
keepsIntHandles preludeNames loaded = \n -> case break (== '@') n of
  (_, '@' : hash) -> S.member hash hashes
  _ -> S.member n prelude
  where
    prelude = S.fromList preludeNames
    hashes = S.fromList [h | (path, h) <- loaded, listed path]
    listed path = case reverse (splitDirectories (dropExtension path)) of
      name : "std" : _ -> name `elem` map fst intHandleModules
      _ -> False

-- The typed signatures, proposal section 3.2. `Sys.spawnApp`, `Sys.actInfo` and
-- `Sys.actLive` are QOS's and stay as they are. The prelude's `ask` and `serve`
-- are replaced by core/typed-handles.fpr's.
-- Core.Typed.Program accepts either table's type at a use of these names.
typedHandles :: M.Map Name Scheme
typedHandles = M.fromList
  [ ("spawn", scheme [0, 1] (body (actor 0))),
    ("spawnOn", scheme [0, 1] (TFn tInt (body (actor 0)))),
    ("spawnCap", scheme [0, 1] (TFn tInt (TFn tInt (body (actor 0))))),
    ("spawnCapOn", scheme [0, 1] (TFn tInt (TFn tInt (TFn tInt (body (actor 0)))))),
    ("spawnHeap", scheme [0, 1] (TFn tInt (body (result (actor 0))))),
    ("send", sending), ("sendLinear", sending), ("sendFrozen", sending),
    ("receive", scheme [0] (TFn (self 0) (sv 0))),
    ("receiveRes", scheme [0] (TFn (self 0) (result (sv 0)))),
    ("receiveNow", scheme [0] (TFn (self 0) (result (sv 0)))),
    ("receiveUntil", scheme [0] (TFn (self 0) (TFn tInt (tcon "Option" [sv 0])))),
    ("receiveFrom", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (sv 0)))),
    ("receiveFromRes", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (result (sv 0))))),
    ("receiveFromNow", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (result (sv 0))))),
    ("receiveFromUntil", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (TFn tInt (result (sv 0)))))),
    ("myself", mono (TFn tUnit (tcon "Me" []))),
    ("yield", scheme [0, 1] (TFn (self 0) (sv 1))),
    ("kill", scheme [0] (TFn (actor 0) tUnit))
  ]
  where
    sv = TV
    mono = Forall [] []
    scheme vs = Forall vs []
    self n = tcon "Self" [sv n]
    actor n = tcon "Actor" [sv n]
    result t = tcon "Result" [t, tStr]
    body answer = TFn (TFn (self 0) (sv 1)) answer
    sending = scheme [0] (TFn (actor 0) (TFn (sv 0) (result tUnit)))
