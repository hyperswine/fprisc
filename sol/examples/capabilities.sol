# Capabilities: what a script may reach is granted to the run and handed down.
#
#   fpr sol --allow proc=echo --allow fs=/tmp sol/examples/capabilities.sol
#   fpr sol sol/examples/capabilities.sol            # nothing granted: says which flag is missing
#   fpr sol --requirements sol/examples/capabilities.sol
#
# A capability is a coeffect whose type is a capability type. `Echo` is
# permission to run one executable; `Scratch` is permission to write under one
# directory. Only a top-level statement can read the run's root (`Cap.root`),
# and every function that needs a capability says so in its contract.

profile sol, effects, capabilities.
Echo = Coeffect Cap.Proc.
Scratch = Coeffect Cap.Fs.

say : String -> Result String String | coeffect Echo .
say text = case Proc.runWith (get Echo) (ProcessSpec ["echo", text] "" [] "" 5000) of
    Ok (ProcessResult _ out _) -> Ok (String.trim out)
  | Err why -> Err why.

# `greet` calls `say`, so it declares the capability too: a capability is
# never inferred.
greet : String -> Result String String | coeffect Echo .
greet name = say "hello, {name}".

keep : String -> String -> Result Int FsError | coeffect Scratch .
keep from to = Fs.copyWith (get Scratch) from to 1048576.

>! case Cap.proc (Cap.root Unit) "echo" of
     Err why -> print "cannot run echo: {why}"
   | Ok echo -> with echo as Echo in {
       case greet "capabilities" of Ok line -> print line | Err why -> print "echo failed: {why}" }.

>! case Cap.fs (Cap.root Unit) "/tmp" of
     Err why -> print "cannot write under /tmp: {why}"
   | Ok tmp -> case Cap.under "sol-capabilities-example" tmp of
       Err why -> print why
     | Ok scratch -> with scratch as Scratch in {
         case keep "/etc/hosts" "/tmp/sol-capabilities-example/hosts" of
             Ok n -> print "copied {n} bytes"
           | Err _ -> print "copy failed (the directory /tmp/sol-capabilities-example must exist)" }.
