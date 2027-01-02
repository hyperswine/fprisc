# tapo-read.sol -- read one Tapo P110 energy plug and print what it measures.
#
# Intent: the piece the printer dashboard's helper runs on a timer. One line
# of JSON on stdout, for example
#
#   {"watts":92,"today_wh":58,"month_wh":58}
#
# `watts` is the draw right now; `today_wh` and `month_wh` are the plug's own
# counters, which restart at midnight and at the month's end. Energy between
# two reads is the difference of the counters, so nothing has to be sampled
# fast or interpolated.
#
#   fpr sol examples/printer-dashboard/tapo-read.sol HOST [ENV_FILE]
#
# HOST is the plug's address on the LAN. ENV_FILE (default ~/.config/tapo.env)
# holds the TP-Link account password as a line TAPO_PASSWORD=...; it is read
# here, used for the login proof and never printed or sent. Run
# tapo-check.sol first on a new machine: a plug locks after failed logins.
# The exit status is 0 on a reading, 1 when the plug could not be read, and 2
# for a missing argument or password.
T = use "tapo".

password =
  > home = case Env.get "HOME" of Ok (EnvText h) -> h | _ -> "";
    path = case args Unit of [host, file] -> file | _ -> "{home}/.config/tapo.env";
    T.passwordIn (readPathOr "" path).

>! code = case args Unit of
       [] -> (print "usage: tapo-read.sol HOST [ENV_FILE]" >> 2)
     | host :: rest -> (if password == "" then (print "no TAPO_PASSWORD line in the env file" >> 2)
         else (case T.readPlug host password of
             Ok r -> (print "\{\"watts\":{r.watts},\"today_wh\":{r.todayWh},\"month_wh\":{r.monthWh}}" >> 0)
           | Err why -> (print "tapo-read: {why}" >> 1)));
   Script.exit code.
