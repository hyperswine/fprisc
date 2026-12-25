# Check fixture: the removed twins in a Sol script (twins-old.fpr is the native
# one). Sol must give the same advice in the same words; only the modules that
# load in Sol are here.
T = use "std/typedactor".
Query = Type (Count (Reply Int)).
counter : Self Query -> Unit .
counter self = case T.take self of Count r -> _ = T.reply r 1; Unit.
adder : Self Int -> Unit .
adder self = _ = T.take self; Unit.
main =
  me = T.current Unit;
  a = T.start counter;
  n = T.callOrDie me a Count;
  b = T.start adder;
  _ = T.tellOrDie b 1;
  print n.
