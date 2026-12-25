# A script may define a name the runtime provides (`str`, `filter`): the name is
# then the script's, and only the script's. What it imports, the prelude and the
# braces of a string go on meaning the runtime's. Until 24 December 2026 they all
# got the script's, so std/json printed a number with whatever `str` it found.
J = use "std/json".
L = use "std/list".
str : Int -> String.
str n = if n == 3 then "three" else "other".
filter p xs = "mine".
shadowed str = "{str}".
> print (J.render (J.object [("n", J.Integer 3), ("s", J.Text (str 3))])).
> print "{str 3} {[1, 2]} {filter 1 2} {L.filter (fn x -> x > 1) [1, 2, 3]}".
> print (shadowed 7).
