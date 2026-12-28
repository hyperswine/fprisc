# Intent: keep the reader study of compiler messages able to run
# (docs/2026-12-25-READER-STUDY.md). The study itself asks a language model and
# is never part of a push. This runs its self-test, which asks nobody: every
# case's faulty program is still refused, every reference repair is still
# accepted and marked as one, no message holds a path of the machine, and the
# marker still gives canned answers the marks written beside them. It catches a
# compiler change that makes a case stop being a case, and a marker that starts
# to praise a wrong answer.
H = use "helpers".
check u = root = H.root Unit;
  ProcessResult code out err = H.call ["{root}/fpr","sol","{root}/tests/readers/readers.sol","selftest"] [("FPR_HOME",root),("FPR_PATH",root),("PATH",H.envOr "PATH" "")] 600000;
  if code == 0 then print (String.trim out) else error "readers: the self-test failed\n{out}{err}".
>! check Unit.
