# Intent: actors that talk to each other, played with many schedules on every host,
# and what they saw held against a model of the contract (tests/assurance/Actors.hs).
# Every push plays the same scenarios. A nightly run has numbers of its own, by the
# run number, and puts faults into a copy of the runtime, each of which must be found.
H = use "helpers".
>! out = (case unwrap (Env.get "FPR_ASSURANCE_OUT") of
     EnvText path -> "{path}-actors"
   | EnvMissing -> tempDir "fpr-assurance-actors");
   tool = tempDir "fpr-assurance-actors-tool";
   mode = if H.full Unit then ["--nightly", H.envOr "GITHUB_RUN_NUMBER" "1"] else ["--push"];
   # the judge searches: optimised it is ten times as fast, for half a minute's compile
   ProcessResult built _ why = H.call ["ghc","-v0","-O1","-threaded","-itests/assurance","-outputdir",tool,"-o","{tool}/run","tests/assurance/Actors.hs"] [] 900000;
   _ = (if built == 0 then Unit else error "the runner does not build\n{why}");
   ProcessResult code stdout stderr = H.call (["{tool}/run",out] + mode) [] 3000000;
   if code == 0 then print stdout else error "{stdout}{stderr}".
