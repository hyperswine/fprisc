# strings.sol -- the builtin vocabulary, as an executable spec.  String.*,
# List.*, the booleans and Numeric are PRELUDE: scripts should reach for
# these before writing a helper.  Every line asserts one builtin.
#
#   ./fpr sol sol/examples/strings.sol

expect what got want = case got == want of
    True -> print "ok  {what}"
  | False -> error "FAIL {what}: got {got}, wanted {want}".

# ---- String ----
> expect "String.len"        (String.len "hello") 5.
# positions are 0-based, -1 = not found, slices are half-open [i, j)
> expect "String.at"         (String.at "abc" 0) 97.
> expect "String.slice"      (String.slice "abcdef" 1 4) "bcd".
> expect "String.sub"        (String.sub "abcdef" 2 2) "cd".
> expect "String.find"       (String.find 98 "abc") 1.
> expect "String.find miss"  (String.find 122 "abc") (0 - 1).
> expect "String.findFrom"   (String.findFrom 97 "abab" 1) 2.
> expect "String.indexOf"    (String.indexOf "cd" "abcdef") 2.
> expect "String.indexOf miss" (String.indexOf "zz" "abcdef") (0 - 1).
> expect "String.indexFrom"  (String.indexFrom "ab" "abab" 1) 2.
> expect "String.contains"   (String.contains "cd" "abcdef", String.contains "dc" "abcdef") (True, False).
> expect "String.startsWith" (String.startsWith "ab" "abc", String.startsWith "bc" "abc") (True, False).
> expect "String.endsWith"   (String.endsWith "bc" "abc", String.endsWith "ab" "abc") (True, False).
> expect "String.split"      (String.split 44 "a,b,,c") ["a", "b", "", "c"].
> expect "String.lines"      (String.lines "x\ny\n") ["x", "y"].
> expect "String.words"      (String.words "  hi   there ") ["hi", "there"].
> expect "String.join"       (String.join ", " ["a", "b", "c"]) "a, b, c".
> expect "String.join empty" (String.join ", " []) "".
> expect "String.trim"       (String.trim "  pad  ") "pad".
> expect "String.trimL/R"    (String.trimL "  x ", String.trimR " x  ") ("x ", " x").
> expect "String.replace"    (String.replace "o" "0" "foo boo") "f00 b00".
> expect "String.upper"      (String.upper "MiXed 1") "MIXED 1".
> expect "String.lower"      (String.lower "MiXed 1") "mixed 1".
> expect "String.repeat"     (String.repeat 3 "ab") "ababab".
> expect "String.parse"      (String.parse "42") 42.
> expect "String.isSpace"    (String.isSpace 32, String.isSpace 97) (True, False).
# floats compare by their text here: == does not reach a float inside a structure
> expect "Try.parseF64"    (List.map (fn r -> mapOk F64.str r) [Try.parseF64 "2.5", Try.parseF64 "-1e3"], Try.parseNum "7") ([Ok "2.5", Ok "-1000"], Ok 7).
> expect "Try.parseNum refuses" (isOk (Try.parseNum "1.2.3"), isOk (Try.parseNum "")) (False, False).

# ---- booleans (strict: both sides evaluate) ----
> expect "not" (not True, not False) (False, True).
> expect "and" (and True True, and True False) (True, False).
> expect "or"  (or False True, or False False) (True, False).
> expect "xor" (xor True True, xor True False) (False, True).

# ---- List ----
> expect "List.len"     (List.len [1, 2, 3]) 3.
> expect "List.take"    (List.take 2 [1, 2, 3]) [1, 2].
> expect "List.drop"    (List.drop 2 [1, 2, 3]) [3].
> expect "List.sum"     (List.sum [1, 2, 3]) 6.
> expect "List.has"     (List.has 2 [1, 2, 3], List.has 9 [1, 2, 3]) (True, False).
> expect "List.zip"     (List.zip [1, 2] ["a", "b"]) [(1, "a"), (2, "b")].
> expect "List.concat"  (List.concat [[1], [2, 3], []]) [1, 2, 3].
> expect "List.range"   (List.range 1 4) [1, 2, 3, 4].
> expect "List.last"    (List.last [1, 2, 3]) 3.
> expect "! (0-based)"  ([10, 20, 30] ! 0) 10.
> expect "List.map"     (List.map (fn x -> x * 2) [1, 2]) [2, 4].
> expect "List.filter"  (List.filter (fn x -> x > 1) [1, 2, 3]) [2, 3].
> expect "List.fold"    (List.fold (fn a x -> a + x) 0 [1, 2, 3]) 6.
> expect "List.find"    (List.find (fn x -> x > 1) [1, 2, 3], List.find (fn x -> x > 9) [1, 2, 3]) ([2], []).
> expect "List.groupby" (List.groupby (fn x -> x % 2) [1, 2, 3, 4]) [(1, [1, 3]), (0, [2, 4])].

# ---- Numeric ----
> expect "% (Numeric.mod)" (7 % 3) 1.
> expect "Numeric.abs" (Numeric.abs (0 - 4)) 4.
> print "strings: OK".
