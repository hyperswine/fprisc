# Intent: a cost report charges what an operation does. Every vector operation
# once cost one step and no bytes, and a comparison or a checked argument was
# free (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G7).
# tests/cases/cost_prices.fpr states each price as a bound, which the compiler
# holds from above; its run prints the bytes each operation took beside the most
# its price allows, which holds it from below. The lines read here cover the
# prices that are work, and sizes that reach a caller.
H = use "helpers".
must what ok detail = if ok then Unit else error "cost-prices: {what}\n{detail}".
squash l = String.join " " (String.words l).
number s = parseInt s.
report = ["stated work <= 4", "bits work <= 5", "blen work <= 6", "at work <= len xs + 1", "first work <= 2", "strs work <= len a + 1",
  # bounded by the shorter of what is asked for and what is there
  "part work <= min(4, len b.#0) + 22", "alloc <= min(4, len b.#0) + 80 bytes", "ssub work <= min(len s, max(0, n)) + 1",
  # a loop over a field of its argument, and one that copies a vector each step
  "crc work <= 107·(len b.#0 + 1) + 9", "fill work <= max(0, (-1)·i + n)·(len v + 6) + 3", "alloc <= max(0, (-1)·i + n)·(8·len v + 8) bytes",
  "vfrom work <= 2·len xs + 1", "vset work <= len v + 1", "vpush work <= len v + 2", "vmap work <= 2·len v + 2", "vfilter work <= 3·len v + 2",
  "vsum work <= 2·len v + 2", "vto work <= len v + 1",
  # a row of two columns is read column by column, and put back together
  "lget work <= 1", "rget work <= 3", "lset work <= 1", "lpush work <= len v + 1", "dpush work <= 2·len v + 6", "lsplit work <= 4·len v + 1"].
# fresh cells of a known size: the price is what the runtime takes, to the byte
exact = ["vfrom","vset","vpush","vto","rget","dget","dfreeze","scat","ssub","iadd","iquo","ishl","iless","imaybe","ibits","wadd","wide","fmul"].
row l = case String.words l of
  [name, n, took, most] -> if number n > 0 then [(name, number n, number took, number most)] else []
| _ -> [].
>! root = H.root Unit; work = tempDir "fpr-cost-prices"; exe = "{work}/prices";
  ProcessResult c o e = H.call ["{root}/fpr","build","--cost","{root}/tests/cases/cost_prices.fpr","-o",exe] [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")] 240000;
  _ = must "each price fits its declared bound (exit {c})" (c == 0) (o + e);
  lines = List.map squash (String.lines o);
  _ = List.map (fn want -> must "no report line: {want}" (List.has want lines) o) report;
  ProcessResult rc out err = H.call [exe] [] 60000;
  rows = List.concat (List.map row (List.filter (fn l -> not (String.startsWith "(" l)) (String.lines out)));
  _ = must "62 measurements, exit 0" (rc == 0 and List.len rows == 62) (out + err);
  _ = List.map (fn (name, n, took, most) -> must "{name} of {n} took {took} bytes, over its price of {most}" (took <= most) out) rows;
  _ = List.map (fn (name, n, took, most) -> must "{name} of {n} took {took} bytes, not the {most} its price says" (took == most or not (List.has name exact)) out) rows;
  na = List.len report; nb = List.len exact;
  print "cost-prices: {na} report lines; 62 measurements within their prices, {nb} operations to the byte: PASS".
