# The view of a `std/game` app may not perform a side effect, directly or
# through a helper (v1.0 semantics §8): each program here is refused, and the
# message names what the view reaches.
H = use "helpers".
refused root work name via =
  ProcessResult code out err = H.call ["{root}/fpr","build","{root}/tests/std/{name}.fpr","-o","{work}/{name}"]
    [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")] 240000;
  want = "Game.app view cannot perform side effects (reaches impure primitive 'print' via '{via}')";
  if code != 0 and String.contains want "{out}{err}" then Unit else error "game-view: {name} exit {code}, want {want}\n{out}{err}".
>! root = H.root Unit; work = tempDir "fpr-game-view";
  _ = refused root work "game_impure_view" "view";
  _ = refused root work "game_impure_view_local" "view";
  print "game view: PASS".
