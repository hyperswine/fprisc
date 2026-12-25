# Intent: generated programs, and answers worked out apart from the compiler
# (tests/assurance). Every push runs the same ones. A nightly run has a block of
# its own, named by the run number, so what failed there can be made again
# without its logs.
H = use "helpers".
>! out = (case unwrap (Env.get "FPR_ASSURANCE_OUT") of
     EnvText path -> path
   | EnvMissing -> tempDir "fpr-assurance");
   tool = tempDir "fpr-assurance-tool";
   mode = if H.full Unit then ["--nightly", H.envOr "GITHUB_RUN_NUMBER" "1"] else ["--push"];
   # building the runner takes four seconds and saves more in each run; only
   # the threaded runtime can tell how many processors there are
   ProcessResult built _ why = H.call ["ghc","-v0","-threaded","-itests/assurance","-outputdir",tool,"-o","{tool}/run","tests/assurance/Main.hs"] [] 600000;
   _ = (if built == 0 then Unit else error "the runner does not build\n{why}");
   ProcessResult code stdout stderr = H.call (["{tool}/run",out] + mode) [] 3500000;
   if code == 0 then print stdout else error "{stdout}{stderr}".
