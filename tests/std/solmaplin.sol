# Intent: std/map's Map 1 and std/fixedmap from a Sol script: the sketch tier's engine
# (Sol.MapLin) runs the same modules as native code, with its 64-bit hashes and slot
# order, and agrees with std/sortedmap after thousands of mixed operations.
Map = use "../../std/map".
Ord = use "../../std/order".
M = use "../../std/sortedmap".
L = use "../../std/list".
S = use "../../std/string".
O = use "../../std/option".
count ws = L.fold (fn m w -> Map.Lin.insertWith (fn a b -> a + b) w 1 m) (Map.Lin.strings Unit) ws.
key i = (i * 7919) - ((i * 7919) / 97) * 97.
bump o = case o of O.Some c -> O.Some (c + 1) | O.None -> O.Some 1.
mstep p i = case p of (mm, ref) -> (case i - (i / 3) * 3 of
    0 -> (Map.Lin.insert (key i) i mm, M.insert (key i) i ref)
  | 1 -> (Map.Lin.alter (key i) bump mm, M.alter (key i) bump ref)
  | _ -> (Map.Lin.remove (key (i / 2)) mm, M.remove (key (i / 2)) ref)).
agree n = case L.fold mstep (Map.Lin.ints Unit, M.ints) (L.range 0 n) of (mm, ref) -> M.entries (Map.Lin.freeze Ord.int mm) == M.entries ref.
> print (M.entries (Map.Lin.freeze Ord.string (count (S.words "the cat and the dog and the bird")))).
> print (strHash "hello").
> print (intHash 42).
> print (case Map.Lin.toList (Map.Lin.insert 3 30 (Map.Lin.insert 1 10 (Map.Lin.insert 2 20 (Map.Lin.ints Unit)))) of (es, m) -> (case Map.Lin.free m of _ -> es)).
> print (agree 3000).
# the persistent Map from the same module (its trie nodes: nodeGet / nodeWith)
> print (Map.entries (Map.insert "b" 2 (Map.insert "a" 1 Map.strings))).
# std/fixedmap: the same table with an entry limit (Sol.MapLin's fm*); a new
# key into a full map answers Err "full" and leaves the map as it was
FM = use "../../std/fixedmap".
fins p kv = case p of (rs, fm) -> (case kv of (k, v) -> (case FM.insert k v fm of (r, fm2) -> (r :: rs, fm2))).
fixedRun u = case L.fold fins (Nil, FM.ints 3) ((1, 10) :: (2, 20) :: (3, 30) :: (4, 40) :: (2, 22) :: Nil) of
  (rs, fm) -> (case FM.remove 1 fm of fm2 -> (case FM.insert 4 40 fm2 of (r, fm3) -> (L.reverse (r :: rs), M.entries (FM.freeze Ord.int fm3)))).
fstep lim p i = case p of (bad, fm, ref) -> (case FM.insert (key i) i fm of (r, fm2) ->
    ok = M.member (key i) ref or M.size ref < lim;
    want = if ok then Ok Unit else Err "full";
    (if r == want then bad else bad + 1, (if i - (i / 5) * 5 == 0 then FM.remove (key (i / 2)) fm2 else fm2), (if ok then (if i - (i / 5) * 5 == 0 then M.remove (key (i / 2)) (M.insert (key i) i ref) else M.insert (key i) i ref) else (if i - (i / 5) * 5 == 0 then M.remove (key (i / 2)) ref else ref)))).
fagree n = case L.fold (fstep 40) (0, FM.ints 40, M.ints) (L.range 0 n) of (bad, fm, ref) ->
  left = M.entries (FM.freeze Ord.int fm); # before `and`, which may skip its right side
  bad == 0 and left == M.entries ref.
> print (fixedRun Unit).
> print (fagree 3000).
