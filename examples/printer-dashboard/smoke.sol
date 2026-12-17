# A smoke check of a deployed printer dashboard, from outside: the public
# page is served as HTML, and the status API refuses a request that has no
# session. Run it after a deploy (README.md, "Check"):
#
#   fpr sol examples/printer-dashboard/smoke.sol [BASE_URL]
#
# BASE_URL defaults to the production site. It reads only public answers and
# sends no credentials. The exit status is 0 when every check passes.
H = use "../../sol/lib/http".

statusOf url =
  case Http.request (H.withDeadline 15000 H.defaultOptions) (H.get url) of
    Ok response -> (case response of HttpResponse status headers bytes -> (status, bytes))
  | Err e -> (0, Bytes.empty Unit).

startsDoctype bytes = case Utf8.decode bytes of
    Ok text -> String.startsWith "<!doctype html>" (String.lower (String.slice text 0 15))
  | Err e -> False.

check base (path, want, page) =
  (got, bytes) = statusOf "{base}{path}";
  ok = got == want and (not page or startsDoctype bytes);
  _ = print "{if ok then "PASS" else "FAIL"} {path}: {got} (want {want}{if page then ", an HTML page" else ""})";
  ok.

checks = [("/", 200, True), ("/api/status", 401, False)].

main = base = case args Unit of
    [b] -> b
  | _ -> "https://3dprint.cswine.cloud";
  results = List.map (check base) checks;
  if List.all (fn r -> r) results then print "dashboard smoke: all passed"
  else error "dashboard smoke: a check failed".
>! main.
