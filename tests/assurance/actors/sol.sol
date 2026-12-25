# Intent: play.fpr in Sol, whose threads schedule themselves.
#   sol.sol FILE FIRST-RUN RUNS PATIENCE-MS
Play = use "play".
bench = Play.Bench (fn _ -> Unit) (fn _ -> 0) (fn _ -> Unit) (fn _ -> 0) (fn _ -> Unit).
main : unsafe Unit -> Unit.
main u = case Sys.args Unit of
    [file, from, times, patience] -> Play.plays bench (parseInt patience) (readPath file) (parseInt from) (parseInt times)
  | _ -> error "usage: sol.sol FILE FIRST-RUN RUNS PATIENCE-MS".
>! main Unit.
