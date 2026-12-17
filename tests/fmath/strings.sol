# The Sol half of the string parity (see strings.fpr).
S = use "std/string".
s = "aé€😀z".
> _ = print "{String.len s} {String.at s 1} {String.at s 2} {String.at s 3} {String.at s 6}";
  _ = print "[{String.sub s 1 2}] [{String.sub s 3 3}] [{String.sub s 1 1}]";
  _ = print "{String.len (String.fromCode 233)} {String.at (String.fromCode 233) 0} {String.len (String.sub s 0 2)}";
  _ = print "{S.indexOf "z" s} {S.indexOf "😀" s} {S.indexOf "\n" "a雪b\nc"} {S.slice 1 4 "a雪b\nc"}";
  _ = print (String.fromCode 233);
  print (String.sub s 2 1).
