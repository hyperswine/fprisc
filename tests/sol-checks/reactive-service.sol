# Verify viewless reactive services (MU) and Persistent.Every N dirty tracking
# and batched flushes with delayed ack across revision 101 and write failure/retry.
H = use "helpers".
check ok why = if ok then Unit else error why.

>! root = H.root Unit;
  work = tempDir "reactive-service";
  bin = "{work}/reactive-service";
  ProcessResult built out err = H.call ["{root}/fpr","build","{root}/tests/mvu/reactive-service.fpr","-o",bin] [("FPR_HOME",root)] 120000;
  _ = check (built == 0) "{out}{err}";
  ProcessResult code stdout stderr = H.call [bin] [] 10000;
  _ = check (code == 0) "reactive-service failed ({code}): {stdout}{stderr}";
  _ = check (String.contains "5 passed" stdout) "unexpected output: {stdout}";
  print "Reactive service (MU) and Persistent.Every N checks passed".
