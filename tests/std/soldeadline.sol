# Intent: The receives with a deadline (`receiveUntil`, `receiveFromUntil`) and
# std/actor's `callWithin`, on the Sol VM. Each has to wait until its deadline, answer a
# message that is there or comes in time, and say when the other actor is dead. The
# native side is tests/std/timedrecv.fpr.
AC = use "std/actor".
T = use "std/typedactor".
# answers nothing: it takes one call and the next message, and ends
waiter self = _ = receive self; _ = receive self; Unit.
later self = (to, ms, v) = receive self; _ = Sys.sleepUs (ms * 1000); _ = send to v; Unit.
main = T.withMailbox (fn self ->
  me = T.address self;
  target = spawn waiter;
  t0 = Sys.uptimeMs Unit;
  _ = print (receiveFromUntil self target (t0 + 30));
  _ = print (Sys.uptimeMs Unit - t0 >= 29);
  _ = print (receiveUntil self 0);
  _ = send me 9;
  _ = print (receiveUntil self 0);
  l = spawn later;
  _ = send l (me, 10, 7);
  _ = print (receiveFromUntil self l (Sys.uptimeMs Unit + 5000));
  _ = print (AC.callWithin 10 (T.me self) target 7);
  _ = kill target;
  print (receiveFromUntil self target (Sys.uptimeMs Unit + 5000))).
