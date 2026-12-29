-- Infer.Handles — the actor builtins' types: typed handles
-- (docs/2026-12-02-TYPED-ACTORS-PROPOSAL.md, section 3.2), native and Sol.
--
-- `spawn` answers an `Actor q` and gives its body a `Self q`, and the other
-- verbs take those. The values are words: the types change no code.
module Infer.Handles (typedHandles, oldHandleNote) where

import qualified Data.Map.Strict as M
import Core.Syntax (Name)
import qualified Diagnostic.Syntax as D
import Type.Syntax

-- What to say once, after type errors that look like code written when a handle
-- was an Int: `myself 0`, or an Int met where a handle is meant.
oldHandleNote :: [D.Diagnostic] -> [String]
oldHandleNote errors
  | any old errors =
      [ "note: actor handles are typed: `spawn` answers an `Actor q`, its body gets a `Self q`, and main",
        "      takes a mailbox with std/typedactor's withMailbox (docs/2026-12-13-TYPED-ACTORS-T3.md)." ]
  | otherwise = []
  where
    old e = case D.diagnosticFact e of
      Just (D.ArgumentMismatch "application of myself" "Unit" "Int") -> True
      Just (D.ArgumentMismatch _ a b) -> mixed a b
      Just (D.ConflictingTypes _ a b) -> mixed a b
      _ -> False
    mixed a b = (handle a && b == "Int") || (a == "Int" && handle b)
    handle t = takeWhile (/= ' ') t `elem` ["Actor", "Self", "Me", "AnyActor"]

-- Both builtin tables (Infer.Builtins, Sol.Infer) take their rows from here, and
-- lsp/tools/mkbuiltins.js reads this table, one name to a line.
typedHandles :: M.Map Name Scheme
typedHandles = M.fromList
  [ ("spawn", scheme [0, 1] (body (actor 0))),
    ("spawnOn", scheme [0, 1] (TFn tInt (body (actor 0)))),
    ("spawnCap", scheme [0, 1] (TFn tInt (TFn tInt (body (actor 0))))),
    ("spawnCapOn", scheme [0, 1] (TFn tInt (TFn tInt (TFn tInt (body (actor 0)))))),
    ("spawnHeap", scheme [0, 1] (TFn tInt (body (result (actor 0))))),
    ("send", sending),
    ("sendLinear", sending),
    ("sendFrozen", sending),
    ("receive", scheme [0] (TFn (self 0) (sv 0))),
    -- waits for a message that is a Result, and answers it as it came
    ("receiveRes", scheme [0, 1] (TFn (tcon "Self" [tcon "Result" [sv 0, sv 1]]) (tcon "Result" [sv 0, sv 1]))),
    ("receiveNow", scheme [0] (TFn (self 0) (result (sv 0)))),
    ("receiveUntil", scheme [0] (TFn (self 0) (TFn tInt (tcon "Option" [sv 0])))),
    ("receiveFrom", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (sv 0)))),
    ("receiveFromRes", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (result (sv 0))))),
    ("receiveFromNow", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (result (sv 0))))),
    ("receiveFromUntil", scheme [0, 1] (TFn (self 0) (TFn (actor 1) (TFn tInt (result (sv 0)))))),
    -- The answers to requests, under std/typedactor and the prelude's `ask`
    -- (runtime/actors_api.inc): the answer to request `id` of an actor, or that
    -- another actor has the request now; the wait for one, from the actor that has
    -- it, with a deadline or without; and dropping those to requests before `id`,
    -- which came too late. That an answer is an `r` is the caller's word
    -- (Safety.assertedInverses).
    ("Handle.answer", scheme [0, 1] (TFn (actor 0) (TFn tInt (TFn (sv 1) (result tUnit))))),
    ("Handle.moved", scheme [0, 1] (TFn (actor 0) (TFn tInt (TFn (actor 1) (result tUnit))))),
    ("Handle.await", scheme [0, 1] (TFn (tcon "Me" []) (TFn (actor 0) (TFn tInt (TFn (tcon "Option" [tInt]) (result (TTupT [tInt, sv 1]))))))),
    ("Handle.claimMailbox", mono (TFn tUnit tBool)),
    ("Handle.dropLate", mono (TFn tInt tUnit)),
    ("myself", mono (TFn tUnit (tcon "Me" []))),
    ("yield", scheme [0, 1] (TFn (self 0) (sv 1))),
    ("kill", scheme [0] (TFn (actor 0) tUnit)),
    -- a new process; the rest of QOS's actor primitives take words
    ("Sys.spawnApp", scheme [0, 1] (body (actor 0)))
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
