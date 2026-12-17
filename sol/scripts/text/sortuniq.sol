# fpr sol sol/scripts/text/sortuniq.sol sort|uniq|uniqc|rev|upper FILE
L = use "std/list".
Ord = use "std/order".

sortedLines path = L.sortWith Ord.string (String.lines (readPath path)).
groups path = L.groupBy (fn word -> word) (sortedLines path).
countLine (word, members) = "{L.length members} {word}".
execute argv = case argv of
    "sort" :: path :: [] -> u = map print (sortedLines path); Unit
  | "uniq" :: path :: [] -> u = map print (L.map (fn p -> (word, _) = p; word) (groups path)); Unit
  | "uniqc" :: path :: [] -> u = map (fn p -> print (countLine p)) (groups path); Unit
  | "rev" :: path :: [] -> u = map print (L.reverse (String.lines (readPath path))); Unit
  | "upper" :: path :: [] -> u = map (fn l -> print (String.upper (String.trim l))) (String.lines (readPath path)); Unit
  | _ -> error "usage: sortuniq.sol sort|uniq|uniqc|rev|upper FILE".
> execute (args Unit).
