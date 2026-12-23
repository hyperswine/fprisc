# Intent: keep every push comparable. A nightly rerun uses the same run
# number, so its failing seed can be regenerated without downloading logs.
H = use "helpers".
>! out = (case unwrap (Env.get "FPR_ASSURANCE_OUT") of
     EnvText path -> path
   | EnvMissing -> tempDir "fpr-assurance");
   mode = if H.full Unit then ["--nightly", H.envOr "GITHUB_RUN_NUMBER" "1"] else ["--push"];
   argv = ["runghc","-itests/assurance","tests/assurance/Main.hs",out] + mode;
   ProcessResult code stdout stderr = H.call argv [] 3500000;
   if code == 0 then print stdout else error "{stdout}{stderr}".
