# Intent: Catch ownership violations that slip through either native checking
# or Sol. Each probe must fail specifically for LINEARITY so a broken example
# cannot pass by failing to parse. keep_escape records the explicit opt-out.
# See Frontend.Linearity and docs/2026-11-09-CALLABLE-OWNERSHIP.md.
H = use "helpers".
base = "profile base.\nToken = Type 1 (Token Int).\nconsume : Token -> Int.\nconsume owner = Token n = owner; u = print \"consume \{n\}\"; n.\n".
probes = [
  # Entry points and actor bodies have no caller to receive an owner.
  ("main_unit", "main u = Token 7."),
  ("main_result", "main = Token 7."),
  ("main_nested", "main = Some (Token 7, 1)."),
  ("main_closure", "main = t = Token 7; fn x -> consume t + x."),
  ("actor_result", "main = _ = spawn (fn self -> Token 7); Unit."),
  ("actor_indirect", "launchOwner f = spawn f.\nwork self = Some (Token 7).\nmain = _ = launchOwner work; Unit."),
  ("direct_control", "main = t = Token 7; print (consume t, consume t)."),
  # A skipped operand can strand a token. A skipped error can hide a second use.
  ("and_skips", "guarded b t = b and (consume t > 0).\nmain = print (guarded False (Token 7))."),
  ("or_skips", "guarded b = fn t -> b or (consume t > 0).\nmain = print (guarded True (Token 7))."),
  ("or_error", "guarded b t = _ = b or error \"stopped\"; consume t + consume t.\nmain = print (guarded True (Token 7))."),
  ("and_error", "guarded b t = _ = b and error \"stopped\"; 0.\nmain = print (guarded False (Token 7))."),
  # Err bypasses the callback whether it is written inline, named or partially applied.
  ("result_skips_capture", "bump source t = source |>? (fn n -> Ok (n + consume t)).\nmain = print (bump (Err \"no\") (Token 7))."),
  ("result_skips_closure", "bump source t = f = fn n -> Ok (n + consume t); source |>? f.\nmain = print (bump (Err \"no\") (Token 7))."),
  ("result_skips_partial", "add t n = Ok (n + consume t).\nbump source t = source |>? add t.\nmain = print (bump (Err \"no\") (Token 7))."),
  ("lambda_control", "main = t = Token 7; f = fn u -> consume t; print (f 0, f 1)."),
  ("tuple_control", "main = t = Token 7; pair = (t, 0); (owned, n) = pair; print (consume owned, consume owned)."),
  ("direct_pap_control", "at : Token -> Int -> Int.\nat t n = consume t + n.\nmain = t = Token 7; f = at t; print (f 0, f 1)."),
  ("generic_duplicate", "duplicate : a -> (a, a).\nduplicate x = (x, x).\nmain = t = Token 7; (a, b) = duplicate t; print (consume a, consume b)."),
  ("generic_identity", "identity : a -> a.\nidentity x = x.\nmain = t = Token 7; moved = identity t; print (consume moved, consume moved)."),
  ("box_pattern", "Box a = Type (Box a).\nuseBox : Box Token -> (Int, Int).\nuseBox box = case box of Box x -> (consume x, consume x).\nmain = print (useBox (Box (Token 7)))."),
  ("box_wildcard", "Box a = Type (Box a).\nforget : Box Token -> Unit.\nforget box = case box of Box _ -> Unit.\nmain = u = forget (Box (Token 7)); print \"owner lost\"."),
  ("record_literal", "main = record = \{owner = Token 7, tag = 0\}; print (consume record.owner, consume record.owner)."),
  ("record_projection", "unpack : \{owner : Token, tag : Int\} -> (Int, Int).\nunpack record = owner = record.owner; (consume owner, consume owner).\nmain = print (unpack \{owner = Token 7, tag = 0\})."),
  ("record_update", "main = t = Token 7; old = \{owner = t, tag = 0\}; fresh = \{old | tag = 1\}; print (consume old.owner, consume fresh.owner)."),
  ("higher_order_twice", "twice : (Int -> Int) -> (Int, Int).\ntwice f = (f 0, f 1).\nmain = t = Token 7; f = fn n -> consume t + n; print (twice f)."),
  ("closure_return", "make : Token -> (Int -> Int).\nmake t = fn n -> consume t + n.\nmain = f = make (Token 7); print (f 0, f 1)."),
  ("closure_identity", "identity : a -> a.\nidentity x = x.\nmain = t = Token 7; f = fn n -> consume t + n; g = identity f; print (g 0, g 1)."),
  ("aliased_pap", "at : Token -> Int -> Int.\nat t n = consume t + n.\nalias = at.\nmain = t = Token 7; f = alias t; print (f 0, f 1)."),
  ("dynamic_pap", "at : Token -> Int -> Int.\nat t n = consume t + n.\nmain = t = Token 7; f = (case True of True -> at | False -> at) t; print (f 0, f 1)."),
  ("case_join", "main = t = Token 7; f = (case False of True -> u = consume t; fn n -> n | False -> fn n -> consume t + n); print (f 0, f 1)."),
  ("guard_binding", "guardedToken u | t <- Token 7 = (consume t, consume t).\nguardedToken _ = (0, 0).\nmain = print (guardedToken 0)."),
  ("keep_escape", "main = t = Token 7; moved = keep t; print (consume moved, consume moved)."),
  ("result_pattern", "takeResult : Result Token String -> (Int, Int).\ntakeResult result = case result of Ok owner -> (consume owner, consume owner) | Err _ -> (0, 0).\nmain = print (takeResult (Ok (Token 7)))."),
  ("list_pattern", "takeTokens : List Token -> (Int, Int).\ntakeTokens tokens = case tokens of Nil -> (0, 0) | owner :: rest -> (consume owner, consume owner).\nmain = print (takeTokens [Token 7])."),
  ("record_pattern", "takeRecord : \{owner : Token, tag : Int\} -> (Int, Int).\ntakeRecord record = \{owner\} = record; (consume owner, consume owner).\nmain = print (takeRecord \{owner = Token 7, tag = 0\})."),
  ("inferred_return", "makeUnannotated u = Token 7.\nmain = t = makeUnannotated 0; print (consume t, consume t)."),
  ("inferred_parameter", "handleUnannotated t = (consume t, consume t).\nmain = print (handleUnannotated (Token 7))."),
  # lambdas and local functions, and functions that are passed on
  ("lambda_applied", "main = print ((fn w -> consume w + consume w) (Token 3))."),
  ("local_tuple", "main =\n  put p = ((w, n) = p; n);\n  print (put (Token 3, 1))."),
  ("loop_state", "main = print (consume (Sys.loop (Token 3) (fn w -> (False, Token (consume w + consume w)))))."),
  ("one_branch", "main =\n  put w n = if n > 0 then consume w else 0;\n  print (put (Token 3) 1)."),
  ("parameter_result", "go : (Int -> Token) -> Int .\ngo mk =\n  w = mk 1;\n  consume w + consume w.\nmain = print (go Token)."),
  ("field_result", "main =\n  r = \{ mk = fn n -> Token n \};\n  w = r.mk 1;\n  print (consume w + consume w)."),
  ("chosen_result", "mk : Int -> Token .\nmk n = Token n.\nmain =\n  w = (if 1 > 0 then mk else mk) 1;\n  print (consume w + consume w)."),
  ("local_calls_twice", "main =\n  w = Token 3;\n  twice f = f 0 + f 1;\n  print (twice (fn x -> consume w + x))."),
  ("local_returns_closure", "main =\n  hold w = fn n -> consume w + n;\n  f = hold (Token 3);\n  print (f 1 + f 2)."),
  ("generic_local", "main =\n  dup x = (x, x);\n  (a, b) = dup (Token 3);\n  print (consume a + consume b)."),
  ("generic_outer", "outer : a -> (a, a) .\nouter x =\n  dup y = (y, y);\n  dup x.\nmain =\n  (a, b) = outer (Token 3);\n  print (consume a + consume b)."),
  ("generic_lambda", "both : List a -> List (a, a) .\nboth xs = List.map (fn x -> (x, x)) xs.\nspend : (ps : List (Token, Token) | measure ps) -> Int .\nspend ps = case ps of [] -> 0 | p :: r -> (a, b) = p; consume a + consume b + spend r.\nmain = print (spend (both [Token 3]))."),
  ("dropping_callback", "one : a -> Int .\none x = 1.\nmain = print (List.len (List.map one [Token 3]))."),
  ("declared_callback", "each : (a -> Int) -> List a -> Int .\neach f xs = List.len (List.map (fn x -> f x + f x) xs).\nmain = print (each consume [Token 1])."),
  ("generic_callback", "ap : (a -> b) -> a -> b .\nap f x = f x.\nmain =\n  ign x = 0;\n  print (ap ign (Token 3))."),
  ("composed_generic", "main =\n  compose f g x = f (g x);\n  ign x = 0;\n  h = compose ign Token;\n  print (h 3)."),
  ("joined_arity", "twice : (Int -> Int) -> Int .\ntwice g = g 0 + g 1.\npick : Bool -> Int -> (Int -> Int) -> Int .\npick c = if c then (fn n -> twice) else (fn n g -> g n).\nmain =\n  w = Token 3;\n  print (pick True 0 (fn n -> consume w + n))."),
  ("unknown_arity", "at : Token -> Int -> Int .\nat t n = consume t + n.\nmain = t = Token 7; f = (fn h -> h t) at; print (f 0 + f 1)."),
  ("named_record", "Handlers = Record \{ on : Int -> Int \}.\ntwice : Handlers -> Int .\ntwice h = h.on 1 + h.on 2.\nmain = t = Token 7; print (twice \{ on = fn n -> consume t + n \})."),
  ("field_drops", "main =\n  r = \{ close = fn w -> 0, tag = 1 \};\n  print (r.close (Token 3))."),
  ("field_update", "main =\n  w = Token 3;\n  r = \{ run = fn n -> n, tag = 1 \};\n  q = \{ r | run = fn n -> consume w + n \};\n  print (q.run 1 + q.run 2)."),
  ("list_of_functions", "main =\n  fs = [fn w -> consume w, fn w -> 0];\n  print (List.map (fn f -> f (Token 3)) fs)."),
  ("fallthrough_drops", "main =\n  pick w n | n > 0, n < 5 = consume w;\n  pick w n = 0;\n  print (pick (Token 3) 1)."),
  ("result_callback", "take : Int -> Result (Token) String .\ntake n = if n > 0 then Ok (Token n) else Err \"no\".\nmain = print (take 3 |>? (fn w -> Ok 1))."),
  ("recursive_drops", "unsafe program.\nmain =\n  go x n = (if n == 0 then 0 else go x (n - 1));\n  print (go (Token 3) 4)."),
  ("church_pair", "main =\n  pair a b = (fn k -> k a b);\n  print (pair (Token 1) 2 (fn w n -> n))."),
  ("delayed_use", "main =\n  f = fn w -> (d = delay (consume w); force d + force d);\n  print (f (Token 1))."),
  # functions that a structure holds, or that a call gives back
  ("kept_in_record", "ops = \{ dup = fn x -> (x, x) \}.\nmain = (a, b) = ops.dup (Token 3); print (consume a + consume b)."),
  ("kept_in_list", "fs = [fn x -> (x, x)].\nmain = case fs of [] -> print 0 | f :: _ -> (a, b) = f (Token 3); print (consume a + consume b)."),
  ("kept_in_data", "Hold a = Type (Hold (a -> (a, a))).\nh = Hold (fn x -> (x, x)).\nmain = case h of Hold f -> (a, b) = f (Token 3); print (consume a + consume b)."),
  ("kept_passed_on", "ops = \{ dup = fn x -> (x, x) \}.\nmain = print (List.map (fn p -> (a, b) = p; consume a + consume b) (List.map ops.dup [Token 3]))."),
  ("kept_result", "ops = \{ wrap = fn x -> (x, 1) \}.\nmain = (t, n) = ops.wrap (Token 3); print (consume t + consume t + n)."),
  ("given_back", "mkOps u = \{ dup = fn x -> (x, x) \}.\nmain = o = mkOps 1; (a, b) = o.dup (Token 3); print (consume a + consume b)."),
  ("given_back_local", "main =\n  mk u = \{ dup = fn x -> (x, x) \};\n  o = mk 1;\n  (a, b) = o.dup (Token 3);\n  print (consume a + consume b)."),
  ("given_back_result", "mkOps k = \{ wrap = fn x -> (x, k) \}.\nmain = o = mkOps 1; (t, n) = o.wrap (Token 3); print n."),
  ("structure_passed", "ops = \{ dup = fn x -> (x, x) \}.\nthrough o x = o.dup x.\nmain = (a, b) = through ops (Token 3); print (consume a + consume b)."),
  ("lambda_handed_back", "same x = x.\nmain = t = Token 3; g = same (fn f -> f 1 + f 2); print (g (fn n -> consume t + n))."),
  # functions that take a structure
  ("structure_twice", "Eat = Sig \{ eat : t -> Int \}.\nTokens = Struct Eat \{ eat = fn w -> consume w \}.\ntwice (s : Eat) x = s.eat x + s.eat x.\nmain = print (twice Tokens (Token 3))."),
  ("structure_lambda", "Eat = Sig \{ eat : t -> Int \}.\nTokens = Struct Eat \{ eat = fn w -> consume w \}.\nall (s : Eat) xs = List.map (fn x -> s.eat x + s.eat x) xs.\nmain = print (all Tokens [Token 3])."),
  ("structure_drops", "Count = Sig \{ count : t -> Int \}.\nOnes = Struct Count \{ count = fn x -> 1 \}.\nthrough (s : Count) x = s.count x.\nmain = print (through Ones (Token 3))."),
  ("structure_result", "Seed = Sig \{ seed : Int -> t \}.\nTokens = Struct Seed \{ seed = fn n -> Token n \}.\nmk (s : Seed) n = v = s.seed n; (v, v).\nmain = (a, b) = mk Tokens 3; print (consume a + consume b)."),
  ("structure_moves", "Pass = Sig \{ pass : t -> t \}.\nSame = Struct Pass \{ pass = fn x -> x \}.\nthrough (s : Pass) x = s.pass x.\nmain = t = through Same (Token 3); print (consume t + consume t)."),
  # a function that holds an owner, handed to another by way of a third
  ("closure_through", "app g x = g x.\ntwice f = f 1 + f 2.\nmain = t = Token 3; print (app twice (fn n -> consume t + n))."),
  ("closure_partial", "app g x = g x.\ntwice f = f 1 + f 2.\nmain = t = Token 3; g = app twice; print (g (fn n -> consume t + n))."),
  ("closure_composed", "compose g h x = g (h x).\nsame x = x.\ntwice f = f 1 + f 2.\nmain = t = Token 3; g = compose twice same; print (g (fn n -> consume t + n))."),
  ("closure_deep", "app g x = g x.\napp3 f g x = f g x.\napp4 f g h x = f g h x.\ntwice f = f 1 + f 2.\nmain = t = Token 3; print (app4 app3 app twice (fn n -> consume t + n))."),
  ("closure_unknown", "app g x = g x.\nwith3 : ((Int -> Int) -> Int) -> Int .\nwith3 p = t = Token 3; g = app p; g (fn n -> consume t + n).\nmain = print (with3 (fn f -> f 1 + f 2))."),
  ("closure_in_record", "app g x = g x.\nmain = t = Token 3; print (app (fn r -> r.f 1 + r.f 2) \{ f = fn n -> consume t + n \})."),
  ("closure_copied", "dup x = (x, x).\nmain = t = Token 3; print (List.map (fn p -> (f, g) = p; f 1 + g 2) (List.map dup [fn n -> consume t + n]))."),
  ("closure_leftover", "compose g h x = g (h x).\nsame x = x.\nwrap f = fn n -> f n.\nmain = t = Token 3; g = compose same wrap; h = g (fn n -> consume t + n); print (h 1 + h 2)."),
  ("closure_paired", "pairUp f x g y = (f x, g y).\nsame x = x.\nmain = t = Token 3; (h, k) = pairUp same (fn n -> consume t + n) same (fn n -> n); print (h 1 + h 2 + k 1)."),
  ("closure_copied_by", "dupBy g h x = y = g (h x); (y, y).\nsame x = x.\nwrap f = fn n -> f n.\nmain = t = Token 3; k = dupBy same wrap; (f, g) = k (fn n -> consume t + n); print (f 1 + g 1)."),
  # a function that a record keeps or a call gives back, handed on
  ("kept_handed_on", "app g x = g x.\nops = \{ twice = fn f -> f 1 + f 2 \}.\nmain = t = Token 3; print (app ops.twice (fn n -> consume t + n))."),
  ("given_back_handed_on", "app g x = g x.\nmkOps k = \{ twice = fn f -> f k + f k \}.\nmain = t = Token 3; print (app (mkOps 1).twice (fn n -> consume t + n))."),
  ("given_back_holds", "mkOps k = \{ tag = fn f -> (f, k) \}.\nmain = t = Token 3; o = mkOps 1; (h, k) = o.tag (fn n -> consume t + n); print (h 1 + h k)."),
  # a function that makes an owner for the closure it gives back
  ("made_twice", "make k = t = Token k; fn n -> consume t + n.\nmain = e = make 1; print (e 1 + e 2)."),
  ("made_handed_on", "make k = t = Token k; fn n -> consume t + n.\nreuse f = e = f 1; e 1 + e 2.\nmain = print (reuse make)."),
  ("made_through", "app g x = g x.\nmake k = t = Token k; fn n -> consume t + n.\nmain = e = app make 1; print (e 1 + e 2)."),
  ("made_mapped", "make k = t = Token k; fn n -> consume t + n.\nmain = print (List.map (fn e -> e 1 + e 2) (List.map make [1]))."),
  ("made_in_record", "ops = \{ make = fn k -> (t = Token k; fn n -> consume t + n) \}.\nmain = e = ops.make 1; print (e 1 + e 2)."),
  ("made_by_field", "make k = t = Token k; \{ eat = fn n -> consume t + n \}.\nreuse f = r = f 1; e = r.eat; e 1 + e 2.\nmain = print (reuse make)."),
  ("made_in_data", "Maker = Type (Maker (Int -> Int -> Int)).\nmake k = t = Token k; fn n -> consume t + n.\nmain = case Maker make of Maker f -> (e = f 1; print (e 1 + e 2))."),
  # one name used for two things in a statement
  ("used_apart", "app g x = g x.\nignore x = 1.\nmain = print (app ignore 5 + app ignore (Token 3))."),
  # (==) and (!=) take both values and hand neither back
  ("compared", "main = t = Token 3; print (t == Token 3)."),
  ("compared_unequal", "main = print (Token 3 != Token 4)."),
  ("compared_within", "main = print ([(1, Token 3)] == [(1, Token 3)])."),
  ("compared_record", "main = r = \{ owner = Token 3, tag = 1 \}; print (r == \{ owner = Token 3, tag = 1 \})."),
  ("compared_data", "Kept a = Type (Kept a Int).\nmain = print (Kept (Token 3) 1 == Kept (Token 3) 1)."),
  ("compared_vectors", "main = print (Vector.Lin.fromList [1] == Vector.Lin.fromList [1])."),
  # (two closures that each hold an owner were compared here until 30 Dec 2026:
  # `==` on a function is a type error now, so no program can ask it)
  ("compared_generic", "same a b = a == b.\nmain = print (same (Token 3) (Token 3))."),
  ("compared_partial", "same a b = a == b.\nmain = f = same (Token 3); print (f (Token 3))."),
  ("compared_member", "member : a -> (xs : List a | measure xs) -> Bool .\nmember x xs = case xs of [] -> False | y :: r -> (y == x or member x r).\nmain = print (member (Token 3) [Token 3])."),
  ("compared_callback", "main = print (List.map (fn t -> t == Token 3) [Token 3])."),
  ("compared_guard", "spend t | t == Token 3 = 1.\nspend t = consume t.\nmain = print (spend (Token 3))."),
  # a vector built with a layout of its own: of floats, or of any type
  ("float_vector_lost", "main = v = Vector.Lin.fromList [1.5]; print 1."),
  ("float_vector_generic", "size : List a -> Int .\nsize xs = v = Vector.Lin.fromList xs; 1.\nmain = print (size [1.5])."),
  ("float_vector_mapped", "main = v = Vector.Lin.fromList [1, 2]; w = Vector.Lin.map F64.ofInt v; _ = Vector.Lin.free w; _ = Vector.Lin.free w; print 1."),
  # a type that is not declared linear and holds an owner in a field
  ("field_twice", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = k = Kept (Token 3) 1; print (spend k + spend k)."),
  ("field_lost", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = k = Kept (Token 3) 1; print 1."),
  ("field_wildcard", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\ntag k = case k of Kept _ n -> n.\nmain = print (tag (Kept (Token 3) 1))."),
  ("field_one_form", "Slot = Type (Full Token | Free).\ntaken s = case s of Free -> 0 | _ -> 1.\nmain = print (taken (Full (Token 3)))."),
  ("field_vector", "Buf = Type (Buf (Vector 1 Int)).\nsize b = case b of Buf v -> (n, w) = Vector.Lin.len v; _ = Vector.Lin.free w; n.\nmain = b = Buf (Vector.Lin.fromList [1]); print (size b + size b)."),
  ("field_named_record", "Row = Record \{ owner : Token, tag : Int \}.\nHeld = Type (Held Row).\nmain = h = Held \{ owner = Token 3, tag = 1 \}; print 1."),
  ("field_generic", "Both a = Type (Both a Token).\nfirst p = case p of Both a t -> a.\nmain = print (first (Both 1 (Token 3)))."),
  ("field_nested", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nOuter = Type (Outer Kept).\nunpack o = case o of Outer k -> spend k.\nmain = o = Outer (Kept (Token 3) 1); print (unpack o + unpack o)."),
  ("field_recursive", "Tree = Type (Leaf | Node Tree Token Tree).\nmain = t = Node Leaf (Token 3) Leaf; print 1."),
  ("field_alias", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nSame = Kept.\nlost : Same -> Int.\nlost k = 1.\nmain = print (lost (Kept (Token 3) 1))."),
  ("field_in_list", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = ks = [Kept (Token 3) 1]; print 1."),
  ("field_copied", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\ndup x = (x, x).\nmain = (a, b) = dup (Kept (Token 3) 1); print (spend a + spend b)."),
  ("field_captured", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = k = Kept (Token 3) 1; f = fn n -> spend k + n; print (f 1 + f 2)."),
  ("field_compared", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = print (Kept (Token 3) 1 == Kept (Token 3) 1)."),
  ("field_rendered", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = print (Kept (Token 3) 1)."),
  ("field_sent", "Kept = Type (Kept Token Int).\nspend k = case k of Kept t n -> consume t + n.\nmain = a = spawn (fn self -> k = receive self; _ = spend k; Unit); _ = send a (Kept (Token 3) 1); print 1."),
  ("field_loop_result", "Turn = Type (Live Token | Over).\nmain = _ = Sys.loop (Live (Token 3)) (fn s -> case s of Over -> (False, Over) | Live t -> _ = consume t; (False, Over)); print 1."),
  # built-ins that keep, replace or lose the elements of a collection, and a function
  # that is known by its signature alone
  ("element_get", "main = (t, v) = Vector.Lin.get 0 (Vector.Lin.fromList [Token 3]); print (consume t + List.len (List.map consume (Vector.Lin.toList v)))."),
  ("element_set", "main = v = Vector.Lin.set 0 (Token 4) (Vector.Lin.fromList [Token 3]); print (List.map consume (Vector.Lin.toList v))."),
  ("element_free", "main = _ = Vector.Lin.free (Vector.Lin.fromList [Token 3]); print 1."),
  ("element_fold", "main = (n, v) = Vector.Lin.fold (fn sum t -> sum + consume t) 0 (Vector.Lin.fromList [Token 3]); print (n, List.map consume (Vector.Lin.toList v))."),
  ("element_filter", "main = v = Vector.Lin.filter (fn t -> consume t > 1) (Vector.Lin.fromList [Token 3]); print (List.map consume (Vector.Lin.toList v))."),
  ("element_of_vector", "main = (row, rest) = Vector.Lin.get 0 (Vector.Lin.fromList [Vector.Lin.fromList [1]]); _ = Vector.Lin.free row; print (List.map Vector.Lin.free (Vector.Lin.toList rest))."),
  ("element_index", "main = print (consume ([Token 3, Token 4] ! 0))."),
  ("element_persistent_len", "main = print (Vector.len (Vector.fromList [Token 3]))."),
  ("element_persistent_get", "main = print (consume (Vector.get 0 (Vector.fromList [Token 3, Token 4])))."),
  ("element_generic", "first v = (x, w) = Vector.Lin.get 0 v; _ = Vector.Lin.free w; x.\nmain = print (consume (first (Vector.Lin.fromList [Token 3])))."),
  ("element_callback", "main = print (List.map (fn v -> Vector.Lin.free v) [Vector.Lin.fromList [Token 3]])."),
  ("element_in_map", "M = use \"std/map\".\nmain = m = M.Lin.insert 1 (Token 3) (M.Lin.ints Unit); (es, n) = M.Lin.toList m; _ = M.Lin.free n; print (List.map (fn e -> (k, t) = e; consume t) es)."),
  ("without_body", "store : a -> Int.\nmain = print (store (Token 3)).")].
# "ok" = accepted (exit 0), "refused" = rejected with a LINEARITY diagnostic,
# anything else (crash, parse error, missing tool) = "broken", which also fails.
verdict argv env = ProcessResult code out err = H.call argv env 120000;
  if code == 0 then "ACCEPTED" else if String.contains "LINEARITY" (out + err) then "refused" else "broken (exit {code}): {err}".
probe root work env (name, body) =
  path = "{work}/{name}.fpr";
  _ = H.writeFile path (unwrap (Utf8.encode (base + body + "\n")));
  native = verdict ["{root}/fpr","compile","--system=posix","--check-only",path,"/dev/null"] env;
  sol = verdict ["{root}/fpr","sol",path] env;
  _ = print "{name}: native={native}, Sol={sol}";
  if name == "keep_escape" or (native == "refused" and sol == "refused") then [] else [name].
>! work = tempDir "fpr-ownership-audit"; root = H.root Unit;
  env = [("FPR_HOME",root),("SOL_GPU","0"),("SOL_JIT","0"),("SOL_CACHE_DIR","{work}/sol-cache")];
  findings = List.concat (List.map (probe root work env) probes);
  n = List.len findings;
  _ = print "{n} invalid ownership probes accepted (or not refused for linearity) by at least one frontend; keep is recorded separately as an explicit escape";
  if findings == [] then Unit else error "ownership audit: accepted {findings}".
